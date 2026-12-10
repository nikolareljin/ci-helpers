"""Drive dependabot-automerge's decision step against a table of commits.

The step is read out of the workflow and run as shipped, so the table cannot
drift from the logic the way a copy would. No network: the commits the step
would fetch are written to a file here.
"""
import json
import os
import subprocess
import sys
import tempfile

import yaml

WORKFLOW = os.environ.get("WORKFLOW", ".github/workflows/dependabot-automerge.yml")
STEP = "Decide whether to auto-merge"
HEAD = "a" * 40
BOT = "dependabot[bot]"


def message(*updates, extra=""):
    lines = ["Bump things", "", "Bumps things.", "", "---", "updated-dependencies:"]
    for name, kind in updates:
        lines.append(f"- dependency-name: {name}")
        lines.append("  dependency-version: 1.2.4")
        lines.append("  dependency-type: direct:production")
        if kind is not None:
            lines.append(f"  update-type: version-update:semver-{kind}")
    lines.append("...")
    return "\n".join(lines) + extra


def commit(msg, sha=HEAD, login=BOT, verified=True, committer="web-flow"):
    return {"sha": sha, "author": {"login": login}, "committer": {"login": committer},
            "commit": {"message": msg, "verification": {"verified": verified}}}


def raw(*block):
    """A message whose metadata block is exactly these lines."""
    return "\n".join(["Bump lodash", "", "---", *block])


PATCH_ENTRY = ["- dependency-name: lodash", "  dependency-type: direct:production",
               "  update-type: version-update:semver-patch"]
MAJOR_ENTRY = ["- dependency-name: evil", "  dependency-type: direct:production",
               "  update-type: version-update:semver-major"]


ONE_PATCH = commit(message(("lodash", "patch")))
CASES = [
    # commits, allow_minor, merge_method, expected merge (None = step fails), why
    ([ONE_PATCH], "false", "squash", "true", "one patch update"),
    ([commit(message(("a", "patch"), ("b", "patch")))], "false", "squash", "true",
     "a grouped update, every entry a patch"),
    ([commit(message(("lodash", "minor")))], "false", "squash", "false", "minor without opt-in"),
    ([commit(message(("lodash", "minor")))], "true", "squash", "true", "minor with opt-in"),
    ([commit(message(("lodash", "major")))], "true", "squash", "false", "major, even with opt-in"),
    ([commit(message(("a", "patch"), ("b", "minor")))], "true", "squash", "false",
     "a grouped update with a minor entry, even with opt-in"),
    ([commit(message(("a", "patch"), ("b", "major")))], "false", "squash", "false",
     "a grouped update with a major entry"),
    ([commit(message(("lodash", None)))], "false", "squash", "false", "no update-type"),
    ([commit("Bump lodash from 1.2.3 to 1.2.4")], "false", "squash", "false",
     "no updated-dependencies block"),
    ([ONE_PATCH, commit(message(("x", "patch")), sha="b" * 40)], "false", "squash", "false",
     "a second commit on the branch"),
    ([], "false", "squash", "false", "no commits"),
    ([commit(message(("lodash", "patch")), sha="c" * 40)], "false", "squash", "false",
     "the commit is not the head"),
    ([commit(message(("lodash", "patch")), login="someone")], "false", "squash", "false",
     "the commit is not Dependabot's"),
    ([commit(message(("lodash", "patch")), verified=False)], "false", "squash", "false",
     "an unverified commit"),
    ([commit(message(("lodash", "patch"), extra="\nupdate-type: version-update:semver-patch"))],
     "false", "squash", "true", "a line after the block is not read as an entry"),
    ([commit("updated-dependencies:\nupdate-type: version-update:semver-major\n- dependency-name: x\n"
             "  update-type: version-update:semver-patch")], "false", "squash", "false",
     "a key before the first entry ends the block"),
    ([commit(message(("a", "minor"), ("b", "minor")))], "true", "squash", "false",
     "a grouped update of minors, even with opt-in"),
    ([ONE_PATCH], "false", "squash", "false", "a run someone else triggered", "someone"),
    ([ONE_PATCH], "false", "rebase", "true", "rebase is a merge method"),
    ([ONE_PATCH], "false", "squash; rm -rf /", None, "an unknown merge method fails the step"),
    ([ONE_PATCH], "yes", "squash", None, "allow_minor that is not true or false fails the step"),
    ([commit(raw("updated-dependencies:", *PATCH_ENTRY, "..."))], "false", "squash", "true",
     "a minimal block"),
    ([commit(raw("updated-dependencies:", *PATCH_ENTRY, "...", "---", "updated-dependencies:",
                 *MAJOR_ENTRY, "..."))], "false", "squash", "false", "a second metadata block"),
    ([commit(raw("updated-dependencies:", *PATCH_ENTRY, "", *MAJOR_ENTRY, "..."))], "false", "squash",
     "false", "a blank line inside the block"),
    ([commit(raw("updated-dependencies:", *PATCH_ENTRY))], "false", "squash", "false",
     "a block with no ... terminator"),
    ([commit(raw("updated-dependencies:", "- dependency-name: lodash",
                 "  dependency-type: direct:production", "  update-type: version-update:semver-major",
                 "  update-type: version-update:semver-patch", "..."))], "false", "squash", "false",
     "a duplicate update-type key"),
    ([commit(raw("updated-dependencies:", "- dependency-name: lodash",
                 "  update-type: version-update:semver-patch", "..."))], "false", "squash", "false",
     "an entry without dependency-type"),
    ([commit(raw("updated-dependencies:", "- dependency-name: lodash", "  dependency-type: direct:production",
                 "  update-type: &p version-update:semver-patch", "..."))], "false", "squash", "false",
     "a YAML anchor in a value"),
    ([commit(raw("updated-dependencies:", "- dependency-name: lodash", "  dependency-type: direct:production",
                 "  update-type: Version-Update:Semver-Patch", "..."))], "false", "squash", "false",
     "an update-type in another case"),
    ([commit(raw("updated-dependencies:", "- dependency-name: lodash", "  dependency-type: direct:production",
                 "  update-type: version-update:semver-patch", "  extra-key: x", "..."))], "false", "squash",
     "false", "an unknown key"),
    ([commit(raw("updated-dependencies:", *PATCH_ENTRY, "...") + "\n" + "x" * (1 << 20))], "false",
     "squash", "false", "a message over the size limit"),
    ([commit(message(("lodash", "patch")), committer="someone")], "false", "squash", "false",
     "a commit someone else committed"),
]


def step_script():
    doc = yaml.safe_load(open(WORKFLOW, encoding="utf-8"))
    for job in doc["jobs"].values():
        for step in job.get("steps", []):
            if step.get("name") == STEP:
                return step["run"]
    raise SystemExit(f"step {STEP!r} not found in {WORKFLOW}")


def check_shape():
    """The guards that do not live in the decision step."""
    doc = yaml.safe_load(open(WORKFLOW, encoding="utf-8"))
    problems = []
    if set(doc[True]) != {"workflow_call"}:  # PyYAML reads `on:` as True
        problems.append("triggers other than workflow_call")
    if doc.get("permissions") != {}:
        problems.append("workflow-level permissions are not {}")
    job = doc["jobs"]["automerge"]
    if job.get("permissions") != {"contents": "write", "pull-requests": "write"}:
        problems.append(f"job permissions are {job.get('permissions')}")
    cond = " ".join(job.get("if", "").split())
    for need in ("github.event_name == 'pull_request'",
                 "github.event.pull_request.user.login == 'dependabot[bot]'",
                 "github.event.pull_request.head.repo.full_name == github.repository"):
        if need not in cond:
            problems.append(f"job if: lacks {need}")
    if " || " in cond:
        problems.append("job if: has an ||")
    approve = next((s.get("run", "") for s in job["steps"] if s.get("name") == "Approve and enable auto-merge"), "")
    for need in ('[[ "$live" != "$HEAD_SHA" ]]', '-f commit_id="$HEAD_SHA" -f event=APPROVE',
                 '--match-head-commit "$HEAD_SHA"'):
        if need not in approve:
            problems.append(f"approve step lacks {need}; the approval or merge is not bound to the checked head")
    if "gh pr review" in approve:
        problems.append("approve step uses gh pr review, which approves whatever the head is")
    for step in job["steps"]:
        uses = step.get("uses")
        if uses is None or uses == "./.ci-helpers-security/.github/actions/publication-guard":
            continue
        w = step.get("with") or {}
        if not (uses.startswith("actions/checkout@") and w.get("repository") == "${{ job.workflow_repository }}"
                and w.get("ref") == "${{ job.workflow_sha }}" and w.get("path") == ".ci-helpers-security"):
            problems.append(f"step {step.get('name')!r} uses {uses}; only the library's guard is checked out")
    return problems


def run(script, commits, allow_minor, method, actor=BOT):
    with tempfile.TemporaryDirectory() as tmp:
        commits_file = os.path.join(tmp, "commits.json")
        out = os.path.join(tmp, "out")
        with open(commits_file, "w", encoding="utf-8") as fh:
            json.dump(commits, fh)
        open(out, "w").close()
        env = {"PATH": os.environ["PATH"], "COMMITS_FILE": commits_file, "HEAD_SHA": HEAD, "ACTOR": actor,
               "ALLOW_MINOR": allow_minor, "MERGE_METHOD": method, "GITHUB_OUTPUT": out}
        proc = subprocess.run(["bash", "-c", script], env=env, capture_output=True, text=True)
        if proc.returncode != 0:
            return None, proc.stdout + proc.stderr
        got = dict(l.split("=", 1) for l in open(out, encoding="utf-8").read().split())
        return got.get("merge"), proc.stdout


def main():
    script = step_script()
    failed = 0
    for problem in check_shape():
        print(f"FAIL {problem}")
        failed += 1
    for case in CASES:
        commits, allow_minor, method, want, why = case[:5]
        got, log = run(script, commits, allow_minor, method, *case[5:])
        ok = got == want
        failed += not ok
        print(f"{'ok  ' if ok else 'FAIL'} {why}: merge={got} (want {want})")
        if not ok:
            print("     | " + log.replace("\n", "\n     | "))
    if failed:
        print(f"{failed} case(s) failed")
        return 1
    print(f"all {len(CASES)} cases pass")
    return 0


if __name__ == "__main__":
    sys.exit(main())
