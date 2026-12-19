"""Reject unsafe scanner publication settings before workflows run."""

import importlib.util
from pathlib import Path
import unittest

import yaml


spec = importlib.util.spec_from_file_location("policy", Path(__file__).resolve().parents[1] / "scripts/check_scan_publication.py")
policy = importlib.util.module_from_spec(spec)
spec.loader.exec_module(policy)


class PolicyTests(unittest.TestCase):
    # A job that declares no permissions has the repository's default token,
    # so every fixture states them.
    def check(self, steps):
        return policy.violations({"permissions": {"contents": "read"}, "jobs": {"scan": {"steps": steps}}})

    def test_scanner_upload_opt_in_refused(self):
        for tool, option in (("gitleaks", "upload_artifact"), ("foxguard", "upload-sarif")):
            self.assertTrue(self.check([{"uses": "fixture/" + tool, "with": {option: True}}]))

    def test_external_uploader_after_scan_refused(self):
        self.assertTrue(self.check([{"uses": "fixture/gitleaks"}, {"uses": "actions/upload-artifact"}]))

    def test_advisory_scanner_refused(self):
        for tool in ("gitleaks", "foxguard"):
            self.assertTrue(self.check([{"uses": "fixture/" + tool, "with": {"fail_on_findings": False}}]))
            self.assertTrue(self.check([{"uses": "fixture/" + tool, "with": {"fail_on_findings": "false"}}]))

    def test_silent_enforced_scan_allowed(self):
        self.assertFalse(self.check([{"uses": "fixture/gitleaks", "with": {"upload_artifact": False}}]))

    def test_writer_without_guard_refused(self):
        self.assertTrue(policy.violations({"jobs": {"write": {"permissions": {"contents": "write"}, "steps": [{"run": "git push origin HEAD"}]}}}))

    GUARD = {"run": 'set +xv\n/bin/bash "$run_lib/scripts/publication_guard.sh"\n'}
    WRITER = "outbound writer lacks guard"

    def job(self, permissions, steps, workflow=None):
        doc = {"jobs": {"write": {"steps": steps}}}
        if permissions is not None:
            doc["jobs"]["write"]["permissions"] = permissions
        if workflow is not None:
            doc["permissions"] = workflow
        return policy.violations(doc)

    def test_pull_requests_write_without_guard_refused(self):
        step = {"uses": "actions/github-script@fixture", "with": {"script": "github.rest.pulls.create({})"}}
        self.assertIn(self.WRITER, self.job({"pull-requests": "write"}, [step]))
        self.assertIn(self.WRITER, self.job(None, [step], workflow={"contents": "read", "pull-requests": "write"}))
        self.assertFalse(self.job({"pull-requests": "write"}, [self.GUARD, step]))

    def test_issues_write_without_guard_refused(self):
        step = {"run": 'gh issue create --title t --body "$body"'}
        self.assertIn(self.WRITER, self.job({"issues": "write"}, [step]))
        self.assertFalse(self.job({"issues": "write"}, [self.GUARD, step]))
        self.assertIn("writer publishes before its guard", self.job({"issues": "write"}, [step, self.GUARD]))

    def test_every_write_permission_is_a_writer(self):
        step = {"run": "echo ok"}
        for scope in ("actions", "attestations", "checks", "contents", "deployments", "discussions", "issues",
                      "pages", "pull-requests", "repository-projects", "security-events", "statuses",
                      "a-scope-added-later"):
            self.assertIn(self.WRITER, self.job({"contents": "read", scope: "write"}, [step]), scope)
            self.assertFalse(self.job({"contents": "read", scope: "write"}, [self.GUARD, step]), scope)
            self.assertFalse(self.job({scope: "read"}, [step]), scope)

    def test_inherited_and_whole_token_permissions(self):
        step = {"run": "echo ok"}
        # The workflow's block reaches a job with none of its own.
        self.assertIn(self.WRITER, self.job(None, [step], workflow={"issues": "write"}))
        self.assertIn(self.WRITER, self.job(None, [step], workflow="write-all"))
        self.assertIn(self.WRITER, self.job("write-all", [step], workflow={"contents": "read"}))
        # A job's own block replaces the workflow's whole.
        self.assertFalse(self.job({"contents": "read"}, [step], workflow={"issues": "write"}))
        self.assertFalse(self.job({}, [step], workflow="write-all"))
        self.assertFalse(self.job("read-all", [step], workflow="write-all"))
        self.assertFalse(self.job(None, [step], workflow="read-all"))
        self.assertFalse(self.job(None, [step], workflow={}))
        # No block at either level is the repository's default token; a
        # value that is no block at all is not read as "none".
        self.assertIn(self.WRITER, self.job(None, [step]))
        self.assertIn(self.WRITER, policy.violations({"permissions": None, "jobs": {"write": {"steps": [step]}}}))
        self.assertIn(self.WRITER, self.job(["issues"], [step]))
        # A job that calls a reusable workflow has no steps to guard.
        self.assertFalse(policy.violations({"jobs": {"call": {"permissions": {"issues": "write"}, "uses": "./x.yml"}}}))

    def test_exclusions_are_exactly_these(self):
        self.assertEqual(sorted(policy.NOT_PUBLISHING), ["id-token"])
        for scope, reason in policy.NOT_PUBLISHING.items():
            self.assertTrue(reason.strip() and "\n" not in reason, scope)
        step = {"run": "echo ok"}
        self.assertFalse(self.job({"contents": "read", "id-token": "write"}, [step]))
        # With another write beside it the job is a writer again.
        self.assertIn(self.WRITER, self.job({"id-token": "write", "issues": "write"}, [step]))
        # A push makes a writer whatever the permissions say.
        self.assertIn(self.WRITER, self.job({"id-token": "write"}, [{"run": "git push origin HEAD"}]))

    def test_packages_write_is_a_writer(self):
        # An image or a package can carry scanner output like any other file.
        step = {"run": 'docker buildx imagetools create --tag "$IMAGE" "$SOURCE"'}
        self.assertIn(self.WRITER, self.job({"packages": "write"}, [step]))
        self.assertIn(self.WRITER, self.job({"contents": "read", "packages": "write", "id-token": "write"}, [step]))
        self.assertFalse(self.job({"packages": "write"}, [self.GUARD, step]))
        self.assertFalse(self.job({"packages": "read"}, [step]))

    READ = {"contents": "read"}

    def test_token_from_a_secret_is_a_writer(self):
        run = {"run": 'gh api "repos/$REPO/environments/$NAME"'}
        for value in ("${{ secrets.GH_PAT }}", "${{ secrets.GH_PAT || github.token }}", "${{ secrets['GH_PAT'] }}",
                      "${{ secrets.read_token || secrets.GITHUB_TOKEN }}", "${{ SECRETS.GITHUB_TOKEN_2 }}",
                      "${{ fromJSON(toJSON(secrets)).GH_PAT }}", "${{ secrets [ 'GH_PAT' ] }}"):
            for name in ("GH_TOKEN", "GITHUB_TOKEN", "GH_ENTERPRISE_TOKEN", "gh_token"):
                step = {**run, "env": {name: value}}
                self.assertIn(self.WRITER, self.job(self.READ, [step]), (name, value))
                self.assertFalse(self.job(self.READ, [self.GUARD, step]), (name, value))
            for name in ("token", "github-token", "github_token", "repo-token"):
                step = {"uses": "actions/checkout@fixture", "with": {name: value}}
                self.assertIn(self.WRITER, self.job(self.READ, [step]), (name, value))
        # In the job's env: or the workflow's.
        doc = {"permissions": self.READ, "jobs": {"j": {"env": {"GH_TOKEN": "${{ secrets.GH_PAT }}"}, "steps": [run]}}}
        self.assertIn(self.WRITER, policy.violations(doc))
        doc = {"permissions": self.READ, "env": {"GH_TOKEN": "${{ secrets.GH_PAT }}"}, "jobs": {"j": {"steps": [run]}}}
        self.assertIn(self.WRITER, policy.violations(doc))
        # The job's own token is what `permissions` bounds; another secret
        # under another name is not a GitHub token by its name.
        for env in ({"GH_TOKEN": "${{ github.token }}"}, {"GH_TOKEN": "${{ secrets.GITHUB_TOKEN }}"},
                    {"GH_TOKEN": "${{ secrets.github_token }}"},
                    {"NPM_TOKEN": "${{ secrets.npm_token }}"}, {"HAVE_TOKEN": "${{ secrets.x != '' }}"}):
            self.assertFalse(self.job(self.READ, [{**run, "env": env}]), env)
        step = {"uses": "actions/checkout@fixture", "with": {"token": "${{ github.token }}"}}
        self.assertFalse(self.job(self.READ, [step]))

    def test_token_that_is_not_the_jobs_is_a_writer(self):
        # An app token from another action, a token handed in by an input or
        # another job: none is a secret by name, none is bounded by `permissions`.
        run = {"run": "gh workflow run release.yml"}
        for value in ("${{ steps.app.outputs.token }}", "${{ inputs.token }}", "${{ needs.mint.outputs.token }}",
                      "${{ github.token || inputs.token }}", "${{ vars.TOKEN }}", "ghp_literal"):
            self.assertIn(self.WRITER, self.job(self.READ, [{**run, "env": {"GH_TOKEN": value}}]), value)
            self.assertFalse(self.job(self.READ, [self.GUARD, {**run, "env": {"GH_TOKEN": value}}]), value)
            step = {"uses": "actions/github-script@fixture", "with": {"github-token": value}}
            self.assertIn(self.WRITER, self.job(self.READ, [step]), value)
        for name in ("gh_token", "gh-token", "repo_token", "access-token", "access_token", "personal-access-token",
                     "personal_access_token", "PAT", "ssh-key", "ssh_key", "deploy-key", "deploy_key"):
            step = {"uses": "actions/checkout@fixture", "with": {name: "${{ secrets.DEPLOY }}"}}
            self.assertIn(self.WRITER, self.job(self.READ, [step]), name)
            self.assertFalse(self.job(self.READ, [self.GUARD, step]), name)
        for value in ("${{ github.token }}", "${{secrets.GITHUB_TOKEN}}", "${{ secrets.GITHUB_TOKEN || github.token }}", "", None):
            self.assertFalse(self.job(self.READ, [{**run, "env": {"GH_TOKEN": value}}]), value)
            self.assertFalse(self.job(self.READ, [{"uses": "actions/checkout@fixture", "with": {"token": value}}]), value)

    def test_secret_under_another_name_handed_to_github_is_a_writer(self):
        secret = {"env": {"PAT": "${{ secrets.GH_PAT }}"}}
        for run in ('GH_TOKEN="$PAT" gh workflow run release.yml', 'export GITHUB_TOKEN="$PAT"\ngh repo edit --description d',
                    '$env:GH_TOKEN = $env:PAT\ngh workflow run release.yml', 'echo "$PAT" | gh auth login --with-token',
                    'curl -H "Authorization: Bearer $PAT" https://api.github.com/repos/o/r/dispatches -d @b.json',
                    'curl -H "Authorization: Bearer $PAT" "$GITHUB_API_URL/repos/o/r/dispatches" -d @b.json',
                    'curl -T asset.zip "https://uploads.github.com/repos/o/r/releases/1/assets?name=a"'):
            self.assertIn(self.WRITER, self.job(self.READ, [{"run": run, **secret}]), run)
            self.assertFalse(self.job(self.READ, [self.GUARD, {"run": run, **secret}]), run)
            # With no secret in the job the token is the job's own.
            self.assertFalse(self.job(self.READ, [{"run": run}]), run)
        # The secret in another step's env, the job's, or written into the run: text.
        run = {"run": 'GH_TOKEN="$PAT" gh workflow run release.yml'}
        self.assertIn(self.WRITER, self.job(self.READ, [{"run": "echo ok", **secret}, run]))
        doc = {"permissions": self.READ, "jobs": {"j": {**secret, "steps": [run]}}}
        self.assertIn(self.WRITER, policy.violations(doc))
        self.assertIn(self.WRITER, self.job(self.READ, [{"run": "GH_TOKEN=${{ secrets.GH_PAT }} gh workflow run x.yml"}]))
        # The word in a comment or a string is no secret; the job's own token in an expression is none either.
        for text in ('# the secrets stay in the store\nGH_TOKEN="$T" gh workflow run x.yml', 'tool --token "$(cat secrets)"',
                     "GH_TOKEN=${{ secrets.GITHUB_TOKEN }} gh workflow run x.yml"):
            self.assertFalse(self.job(self.READ, [{"run": text}]), text)
        # A secret beside gh is not a token for gh by being there.
        for text in ('gh api "repos/$REPO/pulls/1" --jq .merged_at', "gh pr list", "npm publish", "ghcr_login.sh", "gh-pages"):
            self.assertFalse(self.job(self.READ, [{"run": text, **secret}]), text)

    def test_permission_level_that_is_not_read_or_none_is_a_writer(self):
        step = {"run": "echo ok"}
        for level in ("write", "WRITE", "${{ matrix.level }}", "admin", True, None):
            self.assertIn(self.WRITER, self.job({"contents": "read", "issues": level}, [step]), level)
            self.assertFalse(self.job({"contents": "read", "issues": level}, [self.GUARD, step]), level)
        self.assertFalse(self.job({"contents": "read", "issues": "none", "actions": "read"}, [step]))
        self.assertFalse(self.job({"contents": "read", "id-token": "${{ matrix.level }}"}, [step]))

    def test_gh_command_forms(self):
        for run in ('gh pr -R o/r create --title t --body b', 'gh issue --repo o/r comment 1 --body b',
                    'gh release --repo=o/r upload 1.0.0 a.zip', 'gh api "repos/o/r/issues?q=a|b" -X POST',
                    "gh api repos/o/r/issues --jq '.a; .b' -f title=t", 'gh api repos/o/r/issues -ftitle=t',
                    'gh api repos/o/r/issues -Fbody=@b.md', 'gh api --method "$METHOD" repos/o/r/issues',
                    'gh api -X $METHOD repos/o/r/issues', 'gh api -X ${METHOD} repos/o/r/issues',
                    'args=(-X POST)\ngh api repos/o/r/issues "${args[@]}"', 'gh api repos/o/r/issues "$@"',
                    'gh api "repos/$(echo o | tr o p)/issues" -X POST', '$a = @("-X", "POST")\ngh api repos/o/r/issues @a'):
            self.assertIn(self.WRITER, self.job(self.READ, [{"run": run}]), run)
            self.assertFalse(self.job(self.READ, [self.GUARD, {"run": run}]), run)
        for run in ('gh pr list --repo o/r --json number', 'gh pr view 1 --json title --jq .title; echo create',
                    'gh api repos/o/r/pulls --jq ".[] | @text"', "gh api repos/o/r/pulls --jq '.[] | @csv'",
                    'gh api -X "GET" repos/o/r/pulls -F per_page=5', "gh api --method='get' search/issues -f q=x",
                    'gh api repos/o/r | jq -r "$@"', 'gh-pages api -X POST', 'x.gh api -X POST'):
            self.assertFalse(self.job(self.READ, [{"run": run}]), run)

    def test_app_token_is_a_writer(self):
        for uses in ("actions/create-github-app-token@fixture", "Actions/Create-GitHub-App-Token@fixture"):
            self.assertIn(self.WRITER, self.job(self.READ, [{"uses": uses}]), uses)
            self.assertFalse(self.job(self.READ, [self.GUARD, {"uses": uses}]), uses)
        self.assertFalse(self.job(self.READ, [{"uses": "actions/checkout@fixture"}]))

    def test_publishing_command_is_a_writer(self):
        for run in ('gh api -X POST "repos/$REPO/issues" -f title=t',
                    'gh api --method PATCH "repos/$REPO/issues/1"',
                    'gh api --method=PUT "repos/$REPO/contents/x"', 'gh api -XDELETE "repos/$REPO/git/refs/x"',
                    'gh api --method post "repos/$REPO/issues"', 'gh api graphql -F query=@q.graphql',
                    'gh api "repos/$REPO/issues" \\\n  -X POST',
                    'gh api "repos/$REPO/issues" -f title=t',
                    'gh api "repos/$REPO/git/refs" --input ref.json',
                    'gh pr create --title t --body b', '# open it\ngh pr create --title t --body b', 'gh issue comment 1 --body b', 'gh release edit 1.0.0 --notes n',
                    'gh issue create \\\n  --title t --body b', 'gh release create 1.0.0', 'gh pr merge 1',
                    'wingetcreate submit manifests/', 'wingetcreate update Pkg.Id --version 1 --submit',
                    '$a = @("update", $env:PKG_ID,\n  "--submit")\nwingetcreate @a'):
            self.assertIn(self.WRITER, self.job(self.READ, [{"run": run}]), run)
            self.assertFalse(self.job(self.READ, [self.GUARD, {"run": run}]), run)
        for run in ('gh api "repos/$REPO/pulls/1" --jq .merged_at', 'gh pr list --state open', 'gh issue view 1',
                    'gh release download 1.0.0', 'gh workflow run x.yml', 'wingetcreate update Pkg.Id --version 1',
                    'echo "gh pr createx"', 'x=1 # no -X POST here; gh api "repos/$REPO"',
                    'gh api -X GET "search/issues" -f q=x', 'gh api --method get "repos/$REPO/issues" -F per_page=5',
                    'gh api "repos/$REPO" | jq -f filter.jq', 'gh api "repos/$REPO/files" --jq .[0].filename'):
            self.assertFalse(self.job(self.READ, [{"run": run}]), run)
        # A line that starts with `#` is not always a comment: it runs in a
        # heredoc fed to a shell, in a quoted string, and after a PowerShell
        # block comment. A comment line inside a continued command hides it
        # from a match on the text as written. Each is a writer.
        for run in ("sed 's/^# //' <<EOF | sh\n# gh release create 1.0.0 --notes n\nEOF",
                    'bash <<EOF\n#!/bin/sh\n# x\nEOF\nsh -c "\n# gh pr create --title t --body b\n"',
                    'python3 - <<PY | sh\nprint("""\n# gh issue comment 1 --body b\n""".replace("# ", ""))\nPY',
                    '<# notes\n#> gh release create 1.0.0 --notes n',
                    '<#\n  header\n#> wingetcreate update Pkg.Id --version 1 --submit',
                    '<#\n#> gh api -X POST "repos/$REPO/issues"',
                    'gh pr \\\n# the title\n  create --title t --body b',
                    '# gh pr create runs in the next job\necho ok'):
            self.assertIn(self.WRITER, self.job(self.READ, [{"run": run}]), run)
            self.assertFalse(self.job(self.READ, [self.GUARD, {"run": run}]), run)
        secret = {"env": {"T": "${{ secrets.pat }}"}}
        self.assertIn(self.WRITER, self.job(self.READ, [{"run": '<# x\n#> tool publish --token "$T"', **secret}]))
        # --token names a token only where the step can hold a secret.
        token = {"run": 'tool publish --token "$T"'}
        self.assertFalse(self.job(self.READ, [token]))
        self.assertIn(self.WRITER, self.job(self.READ, [{**token, "env": {"T": "${{ secrets.pat }}"}}]))
        self.assertFalse(self.job(self.READ, [{"run": "tool --tokenize", "env": {"T": "${{ secrets.pat }}"}}]))

    def test_workflows_here_pass(self):
        root = Path(__file__).resolve().parents[1]
        files = sorted((root / ".github/workflows").glob("*.yml"))
        self.assertTrue(files)
        for path in files:
            doc = yaml.safe_load(path.read_text())
            self.assertEqual(policy.violations(doc), [], path.name)
        # Jobs that wrote with no guard: through the API, to a registry, with a secret token.
        for name, job in (("release-rc-pr.yml", "open_pr"), ("security-weekly.yml", "issue-on-failure"),
                          ("docker-multiarch.yml", "push"), ("approval-gate.yml", "check"),
                          ("winget-submit.yml", "submit")):
            doc = yaml.safe_load((root / ".github/workflows" / name).read_text())
            steps = doc["jobs"][job]["steps"]
            grants = policy.write_grants(doc["jobs"][job], doc) + policy.token_writer(doc["jobs"][job], doc)
            self.assertTrue(grants, name)
            self.assertEqual([policy.is_guard(s) for s in steps[:3]], [False, False, True], name)

    def test_guard_after_transport_refused(self):
        self.assertTrue(policy.violations({"jobs": {"write": {"permissions": {"contents": "write"}, "steps": [
            {"run": "git push origin HEAD"}, {"uses": "./publication-guard"},
        ]}}}))

    def test_library_step_guard_counts(self):
        guard = {"run": 'set +xv\n/bin/bash "$run_lib/scripts/publication_guard.sh"\n'}
        push = {"run": "git push origin HEAD"}
        job = {"permissions": {"contents": "write"}}
        self.assertFalse(policy.violations({"jobs": {"write": {**job, "steps": [guard, push]}}}))
        self.assertTrue(policy.violations({"jobs": {"write": {**job, "steps": [push, guard]}}}))
        for run in ('# /bin/bash "$run_lib/scripts/publication_guard.sh"', "echo publication_guard.sh",
                    'bash "$run_lib/scripts/publication_guard.sh"'):
            self.assertTrue(policy.violations({"jobs": {"write": {**job, "steps": [{"run": run}, push]}}}), run)
        # A guard that can be skipped, or whose failure the job ignores.
        for extra in ({"if": "${{ inputs.guard }}"}, {"continue-on-error": True}):
            self.assertTrue(policy.violations({"jobs": {"write": {**job, "steps": [{**guard, **extra}, push]}}}), extra)
            action = {"uses": "./.github/actions/publication-guard", **extra}
            self.assertTrue(policy.violations({"jobs": {"write": {**job, "steps": [action, push]}}}), extra)

    def test_artifact_action_without_payload_check_refused(self):
        self.assertTrue(self.check([{"uses": "actions/upload-artifact@fixture", "with": {"path": "dist/*"}}]))

    def test_always_cannot_bypass_a_failed_payload_check(self):
        guard = {"id": "checked", "uses": "./trusted/.github/actions/publication-check", "with": {"mode": "artifact"}}
        upload = {"uses": "actions/upload-artifact@fixture", "with": {"path": "${{ steps.checked.outputs.paths }}"}}
        for condition in ("always()", "${{ steps.checked.outcome == 'success' || always() }}", "${{ !(steps.checked.outcome == 'success') }}"):
            upload["if"] = condition
            self.assertTrue(self.check([guard, upload]))
        upload["if"] = "${{ always() && steps.checked.outcome == 'success' }}"
        self.assertFalse(self.check([guard, upload]))

    def test_original_payload_path_cannot_bypass_snapshot(self):
        self.assertTrue(self.check([
            {"id": "checked", "uses": "./trusted/.github/actions/publication-check", "with": {"mode": "artifact"}},
            {"uses": "actions/upload-artifact@fixture", "if": "${{ always() && steps.checked.outcome == 'success' }}", "with": {"path": "dist/*"}},
        ]))

    # scripts/github_release.sh replaced the release action; its inputs are env.
    def release_step(self, env, condition="${{ (success()) && steps.checked.outcome == 'success' }}"):
        return {"if": condition, "env": env, "run": "bash .ci-helpers-publication/scripts/github_release.sh"}

    def test_release_script_behind_check_allowed(self):
        guard = {"id": "checked", "uses": "./trusted/.github/actions/publication-check", "with": {"mode": "release"}}
        env = {"GH_TOKEN": "${{ github.token }}", "TAG_NAME": "1.0.0",
               "FILES": "${{ steps.checked.outputs.paths }}", "BODY_PATH": "${{ steps.checked.outputs.body_path }}"}
        self.assertFalse(self.check([guard, self.release_step(env)]))
        env.pop("FILES")
        self.assertFalse(self.check([guard, self.release_step(env)]), "a release with notes only is fine")

    def test_release_script_without_check_refused(self):
        self.assertTrue(self.check([self.release_step({"TAG_NAME": "1.0.0"}, condition="")]))

    def test_release_script_bypassing_snapshot_refused(self):
        guard = {"id": "checked", "uses": "./trusted/.github/actions/publication-check", "with": {"mode": "release"}}
        for env in ({"TAG_NAME": "1.0.0", "FILES": "dist/*"},
                    {"TAG_NAME": "1.0.0", "BODY_PATH": "notes.md"},
                    {"TAG_NAME": "1.0.0", "BODY": "text"},
                    {"TAG_NAME": "1.0.0", "GENERATE_RELEASE_NOTES": "true"}):
            self.assertTrue(self.check([guard, self.release_step(env)]), env)

    def test_release_script_with_artifact_check_refused(self):
        guard = {"id": "checked", "uses": "./trusted/.github/actions/publication-check", "with": {"mode": "artifact"}}
        self.assertTrue(self.check([guard, self.release_step({"TAG_NAME": "1.0.0", "FILES": "${{ steps.checked.outputs.paths }}"})]))

    def test_release_script_before_guard_refused(self):
        self.assertTrue(policy.violations({"jobs": {"write": {"permissions": {"contents": "write"}, "steps": [
            self.release_step({"TAG_NAME": "1.0.0"}), {"uses": "./publication-guard"},
        ]}}}))


if __name__ == "__main__":
    unittest.main()
