"""Reject unsafe scanner publication settings before workflows run."""

import importlib.util
from pathlib import Path
import unittest


spec = importlib.util.spec_from_file_location("policy", Path(__file__).resolve().parents[1] / "scripts/check_scan_publication.py")
policy = importlib.util.module_from_spec(spec)
spec.loader.exec_module(policy)


class PolicyTests(unittest.TestCase):
    def check(self, steps):
        return policy.violations({"jobs": {"scan": {"steps": steps}}})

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
