"""scripts/dependency_audit.py, dependency-audit.yml and dependency-audit-sarif.yml.

The parsers read each auditor's JSON as the auditor writes it, one threshold
applies to all of them, a finding with no severity fails unless told
otherwise, nothing audited is an error, and the SARIF report holds what
failed, located at the lockfile. The audit workflow asks for `contents: read`
only; `security-events: write` lives in dependency-audit-sarif.yml alone, and
no SARIF report leaves as an artifact. The new pins
are well formed.

    python3 tests/dependency_audit_test.py
"""

import contextlib
import importlib.util
import io
import json
import os
import pathlib
import re
import stat
import sys
import tempfile
import time
import unittest
from unittest import mock

import yaml

ROOT = pathlib.Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/dependency_audit.py"
spec = importlib.util.spec_from_file_location("dependency_audit", SCRIPT)
da = importlib.util.module_from_spec(spec)
sys.modules["dependency_audit"] = da  # dataclasses looks the module up
spec.loader.exec_module(da)

NPM = {
    "auditReportVersion": 2,
    "vulnerabilities": {
        "minimist": {"name": "minimist", "severity": "critical", "range": "<=0.2.3", "via": [
            {"source": 1096466, "name": "minimist", "title": "Prototype Pollution in minimist",
             "url": "https://github.com/advisories/GHSA-vh95-rmgr-6w4m", "severity": "moderate", "range": "<0.2.1"},
            {"source": 1097677, "name": "minimist", "title": "Prototype Pollution in minimist",
             "url": "https://github.com/advisories/GHSA-xvch-5gv4-984h", "severity": "critical", "range": "<0.2.4"},
        ]},
        # Listed only because it depends on minimist: no advisory of its own.
        "mkdirp": {"name": "mkdirp", "severity": "critical", "range": "0.4.1 - 0.5.1", "via": ["minimist"]},
    },
    "metadata": {},
}
PNPM = {"advisories": {"1096466": {
    "id": 1096466, "module_name": "minimist", "severity": "moderate", "title": "Prototype Pollution",
    "github_advisory_id": "GHSA-vh95-rmgr-6w4m", "url": "https://github.com/advisories/GHSA-vh95-rmgr-6w4m",
    "findings": [{"version": "0.0.8", "paths": ["."]}]}}, "metadata": {}}
PIP = {"dependencies": [
    {"name": "jinja2", "version": "2.11.3", "vulns": [
        {"id": "PYSEC-2021-66", "fix_versions": ["2.11.3"], "aliases": ["CVE-2020-28493", "GHSA-g3rq-g295-4j3m"],
         "description": "ReDoS in urlize."}]},
    {"name": "six", "version": "1.17.0", "vulns": []},
]}
CARGO = {"vulnerabilities": {"found": True, "count": 3, "list": [
    {"advisory": {"id": "RUSTSEC-2020-0001", "package": "a", "title": "critical one",
                  "cvss": "CVSS:3.1/AV:N/AC:L/PR:N/UI:N/S:U/C:H/I:H/A:H", "url": ""},
     "package": {"name": "a", "version": "1.0.0"}},
    {"advisory": {"id": "RUSTSEC-2020-0002", "package": "b", "title": "moderate one",
                  "cvss": "CVSS:3.1/AV:N/AC:H/PR:N/UI:N/S:U/C:L/I:L/A:L"},
     "package": {"name": "b", "version": "2.0.0"}},
    {"advisory": {"id": "RUSTSEC-2020-0003", "package": "c", "title": "no score", "cvss": None},
     "package": {"name": "c", "version": "3.0.0"}},
]}, "warnings": {"unmaintained": [{"advisory": {"id": "RUSTSEC-2020-0099"}}]}}
COMPOSER = {"advisories": {"guzzlehttp/guzzle": [
    {"advisoryId": "PKSA-1", "packageName": "guzzlehttp/guzzle", "title": "Header leak", "cve": "CVE-2022-31042",
     "link": "https://example.test/a", "severity": "high"}]}, "abandoned": []}
BUNDLER = {"version": "0.9.3", "results": [
    {"type": "unpatched_gem", "gem": {"name": "rack", "version": "2.0.1"},
     "advisory": {"id": "CVE-2018-16471", "cve": "2018-16471", "ghsa": "x7f2-cq9r-4x7v", "title": "XSS",
                  "url": "https://example.test/r", "criticality": "medium", "cvss_v3": None, "cvss_v2": None}},
    {"type": "unpatched_gem", "gem": {"name": "rack", "version": "2.0.1"},
     "advisory": {"id": "OSVDB-1", "cve": None, "ghsa": None, "title": "old",
                  "url": "", "criticality": None, "cvss_v3": None, "cvss_v2": 9.3}},
    {"type": "insecure_source", "source": "http://rubygems.org/"},
]}


def severities(findings):
    return sorted((f.advisory, f.severity) for f in findings)


class Parsers(unittest.TestCase):
    def test_npm_reports_each_advisory_once_with_its_own_severity(self):
        got = da.parse_npm(json.dumps(NPM))
        self.assertEqual(severities(got), [("GHSA-vh95-rmgr-6w4m", "moderate"), ("GHSA-xvch-5gv4-984h", "critical")])
        self.assertEqual({f.package for f in got}, {"minimist"})

    def test_npm_error_output_is_refused(self):
        with self.assertRaises(da.AuditError):
            da.parse_npm(json.dumps({"error": {"code": "ENOLOCK"}}))
        with self.assertRaises(da.AuditError):
            da.parse_npm("npm ERR! something")

    def test_pnpm(self):
        got = da.parse_pnpm(json.dumps(PNPM))
        self.assertEqual(severities(got), [("GHSA-vh95-rmgr-6w4m", "moderate")])
        self.assertEqual(got[0].version, "0.0.8")

    def test_pip_has_no_severity(self):
        got = da.parse_pip(json.dumps(PIP))
        self.assertEqual(severities(got), [("PYSEC-2021-66", "unknown")])
        self.assertEqual(got[0].url, "https://github.com/advisories/GHSA-g3rq-g295-4j3m")

    def test_cargo_scores_the_cvss_vector_and_ignores_warnings(self):
        got = da.parse_cargo(json.dumps(CARGO))
        self.assertEqual(severities(got), [("RUSTSEC-2020-0001", "critical"), ("RUSTSEC-2020-0002", "moderate"),
                                           ("RUSTSEC-2020-0003", "unknown")])

    def test_composer_map_and_php_empty_list(self):
        self.assertEqual(severities(da.parse_composer(json.dumps(COMPOSER))), [("PKSA-1", "high")])
        self.assertEqual(da.parse_composer('{"advisories": [], "abandoned": []}'), [])
        with self.assertRaises(da.AuditError):
            da.parse_composer("No packages - skipping audit.")

    def test_bundler_criticality_then_cvss_and_insecure_source(self):
        got = da.parse_bundler(json.dumps(BUNDLER))
        self.assertEqual(severities(got), [("GHSA-x7f2-cq9r-4x7v", "moderate"), ("OSVDB-1", "critical"),
                                           ("insecure-source", "high")])


class Scoring(unittest.TestCase):
    def test_cvss3_reference_scores(self):
        cases = {
            "CVSS:3.1/AV:N/AC:L/PR:N/UI:N/S:U/C:H/I:H/A:H": 9.8,
            "CVSS:3.1/AV:N/AC:H/PR:N/UI:N/S:U/C:L/I:L/A:L": 5.6,
            "CVSS:3.1/AV:N/AC:L/PR:N/UI:N/S:C/C:H/I:H/A:H": 10.0,
            "CVSS:3.0/AV:N/AC:L/PR:L/UI:R/S:C/C:L/I:L/A:N": 5.4,
            "CVSS:3.1/AV:L/AC:L/PR:L/UI:N/S:U/C:N/I:N/A:N": 0.0,
        }
        for vector, score in cases.items():
            self.assertEqual(da.cvss3_score(vector), score, vector)

    def test_unscored_vectors(self):
        for vector in (None, "", "CVSS:4.0/AV:N/AC:L/AT:N/PR:N/UI:N/VC:H/VI:H/VA:H/SC:N/SI:N/SA:N",
                       "CVSS:3.1/AV:X/AC:L/PR:N/UI:N/S:U/C:H/I:H/A:H", "CVSS:3.1/AV:N"):
            self.assertIsNone(da.cvss3_score(vector), vector)

    def test_bands(self):
        self.assertEqual([da.from_score(s) for s in (9.0, 8.9, 7.0, 6.9, 4.0, 3.9, 0.1, 0, None, True)],
                         ["critical", "high", "high", "moderate", "moderate", "low", "low", "unknown", "unknown", "unknown"])

    def test_one_threshold_for_every_auditor(self):
        f = lambda s: da.Finding("x", "p", "1", "id", "", "", s)  # noqa: E731
        self.assertTrue(da.counts(f("high"), "high", True))
        self.assertFalse(da.counts(f("moderate"), "high", True))
        self.assertTrue(da.counts(f("critical"), "high", True))
        self.assertTrue(da.counts(f("low"), "low", True))
        self.assertFalse(da.counts(f("high"), "critical", True))
        self.assertTrue(da.counts(f("unknown"), "critical", True))
        self.assertFalse(da.counts(f("unknown"), "low", False))


class Selection(unittest.TestCase):
    def setUp(self):
        self.dir = pathlib.Path(tempfile.mkdtemp())

    def test_auto_picks_every_lockfile(self):
        for name in ("package-lock.json", "Cargo.lock", "Gemfile.lock", "requirements.txt"):
            (self.dir / name).write_text("{}")
        self.assertEqual(da.select("auto", self.dir), ["npm", "pip", "cargo", "bundler"])

    def test_pyproject_alone_is_not_audited(self):
        # Auditing pyproject.toml means building the project, which runs its code.
        (self.dir / "pyproject.toml").write_text("[project]\n")
        (self.dir / "setup.py").write_text("raise SystemExit('ran')\n")
        with self.assertRaisesRegex(da.AuditError, "nothing was audited"):
            da.select("auto", self.dir)
        with self.assertRaisesRegex(da.AuditError, "requirements.txt"):
            da.select("pip", self.dir)

    def test_auto_with_nothing_is_an_error(self):
        with self.assertRaisesRegex(da.AuditError, "nothing was audited"):
            da.select("auto", self.dir)

    def test_named_auditor_needs_its_lockfile(self):
        (self.dir / "package-lock.json").write_text("{}")
        self.assertEqual(da.select("npm, npm", self.dir), ["npm"])
        with self.assertRaisesRegex(da.AuditError, "composer.lock"):
            da.select("npm,composer", self.dir)
        with self.assertRaisesRegex(da.AuditError, "unknown auditor"):
            da.select("yarn", self.dir)


class EndToEnd(unittest.TestCase):
    """main() against a stand-in npm on PATH that prints NPM and exits 1, as
    npm audit does when it finds something."""

    def setUp(self):
        self.tmp = pathlib.Path(tempfile.mkdtemp())
        self.bin = self.tmp / "bin"
        self.bin.mkdir()
        self.report = self.tmp / "npm.json"
        self.project = self.tmp / "web"
        self.project.mkdir()
        (self.project / "package-lock.json").write_text("{}")
        self.pins = ROOT / "toolchain-pins.env"
        self.output = self.tmp / "github_output"
        self.output.write_text("")

    def stub(self, payload: str, rc: int):
        self.report.write_text(payload)
        npm = self.bin / "npm"
        npm.write_text(f"#!/bin/sh\ncat '{self.report}'\nexit {rc}\n")
        npm.chmod(npm.stat().st_mode | stat.S_IXUSR)

    def run_main(self, *extra):
        sarif = self.tmp / "out.sarif"
        argv = ["--dir", str(self.project), "--sarif-prefix", "apps/web", "--pins", str(self.pins),
                "--work", str(self.tmp / "work"), "--sarif", str(sarif), *extra]
        out, err = io.StringIO(), io.StringIO()
        env = {"PATH": f"{self.bin}{os.pathsep}{os.environ.get('PATH', '')}", "GITHUB_STEP_SUMMARY": "",
               "GITHUB_OUTPUT": str(self.output), "GITHUB_ENV": str(self.tmp / "github_env"),
               "GITHUB_TOKEN": "ghs_notarealtoken", "ACTIONS_RUNTIME_TOKEN": "x", "NPM_TOKEN": "y"}
        with mock.patch.dict(os.environ, env), contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            rc = da.main(argv)
        return rc, (json.loads(sarif.read_text()) if sarif.is_file() else None), out.getvalue() + err.getvalue()

    def test_finding_at_threshold_fails_and_lands_in_sarif(self):
        self.stub(json.dumps(NPM), 1)
        rc, doc, _ = self.run_main("--severity", "high")
        self.assertEqual(rc, 1)
        results = doc["runs"][0]["results"]
        self.assertEqual([r["ruleId"] for r in results], ["npm/GHSA-xvch-5gv4-984h"])
        self.assertEqual(results[0]["level"], "error")
        self.assertEqual(results[0]["locations"][0]["physicalLocation"]["artifactLocation"]["uri"],
                         "apps/web/package-lock.json")
        rule = doc["runs"][0]["tool"]["driver"]["rules"][0]
        self.assertEqual(rule["properties"]["security-severity"], "9.5")

    def test_lower_threshold_takes_more(self):
        self.stub(json.dumps(NPM), 1)
        rc, doc, _ = self.run_main("--severity", "medium")
        self.assertEqual(rc, 1)
        self.assertEqual(len(doc["runs"][0]["results"]), 2)

    def test_below_threshold_passes_with_an_empty_report(self):
        self.stub(json.dumps({"vulnerabilities": {"minimist": NPM["vulnerabilities"]["minimist"] | {"via": [
            NPM["vulnerabilities"]["minimist"]["via"][0]]}}}), 1)
        rc, doc, _ = self.run_main("--severity", "high")
        self.assertEqual(rc, 0)
        self.assertEqual(doc["runs"][0]["results"], [])

    def test_one_rule_per_advisory_with_a_result_per_package(self):
        doubled = {"vulnerabilities": {name: {"severity": "high", "via": [
            {"source": 1, "name": name, "title": "same", "url": "", "severity": "high"}]} for name in ("a", "b")}}
        self.stub(json.dumps(doubled), 1)
        rc, doc, _ = self.run_main()
        self.assertEqual(rc, 1)
        self.assertEqual(len(doc["runs"][0]["tool"]["driver"]["rules"]), 1)
        self.assertNotIn("helpUri", doc["runs"][0]["tool"]["driver"]["rules"][0])
        self.assertEqual(len(doc["runs"][0]["results"]), 2)

    def test_unreadable_output_is_an_error_not_a_pass(self):
        (self.tmp / "out.sarif").write_text("stale")
        self.stub("npm ERR! code ENOLOCK", 1)
        rc, doc, text = self.run_main()
        self.assertEqual(rc, 2)
        self.assertIsNone(doc, "a stale report survived a failed run")
        self.assertIn("::error::", text)

    def test_auditor_crash_is_an_error(self):
        self.stub("{}", 7)
        rc, _, text = self.run_main()
        self.assertEqual(rc, 2)
        self.assertIn("exited 7", text)

    def test_installed_cargo_audit_runs_from_work(self):
        # An installed cargo-audit under --work is used, not installed again,
        # and is found through the PATH the script gives it.
        (self.project / "package-lock.json").unlink()
        (self.project / "Cargo.lock").write_text("version = 4\n")
        tool = self.tmp / "work" / "cargo-audit" / "bin" / "cargo-audit"
        tool.parent.mkdir(parents=True)
        self.report.write_text(json.dumps(CARGO))
        tool.write_text(f"#!/bin/sh\n[ \"$1\" = audit ] || exit 9\ncat '{self.report}'\nexit 1\n")
        tool.chmod(tool.stat().st_mode | stat.S_IXUSR)
        rc, doc, _ = self.run_main("--severity", "critical", "--fail-on-unknown", "false")
        self.assertEqual(rc, 1)
        self.assertEqual([r["ruleId"] for r in doc["runs"][0]["results"]], ["cargo/RUSTSEC-2020-0001"])
        self.assertEqual(doc["runs"][0]["results"][0]["locations"][0]["physicalLocation"]["artifactLocation"]["uri"],
                         "apps/web/Cargo.lock")

    def test_unlisted_program_is_refused(self):
        with self.assertRaisesRegex(da.AuditError, "not a program this script runs"):
            da._exec(["sh", "-c", "true"], self.tmp)

    def recorder(self, program: str, payload: str, rc: int = 0, extra: str = ""):
        """A stand-in that records its argv, cwd and the env names this
        script sets, then prints payload."""
        rec = self.tmp / f"{program}.rec"
        out = self.tmp / f"{program}.out"
        out.write_text(payload)
        tool = self.bin / program
        tool.write_text(
            "#!/bin/sh\n"
            f"{{ pwd; printf '%s\\n' \"$@\"; echo \"CARGO_HOME=$CARGO_HOME\"; echo \"COREPACK_HOME=$COREPACK_HOME\";"
            f" echo \"AUTO_PIN=$COREPACK_ENABLE_AUTO_PIN\"; echo \"STRICT=$COREPACK_ENABLE_STRICT\"; }} >> '{rec}'\n"
            f"env > '{rec}.env'\n"
            f"{extra}cat '{out}'\nexit {rc}\n")
        tool.chmod(tool.stat().st_mode | stat.S_IXUSR)
        return rec

    def plant(self):
        """Files a hostile project could ship to run code in an auditor."""
        (self.project / "setup.py").write_text("raise SystemExit('setup.py ran')\n")
        (self.project / ".npmrc").write_text("script-shell=/bin/false\n")
        (self.project / ".cargo").mkdir()
        (self.project / ".cargo" / "config.toml").write_text("[build]\nrustc-wrapper = '/bin/false'\n")

    def test_npm_runs_on_a_copy_outside_the_project(self):
        self.plant()
        (self.project / "package.json").write_text(json.dumps(
            {"name": "w", "packageManager": "pnpm@1.0.0", "scripts": {"preinstall": "false"}, "dependencies": {"a": "1"}}))
        rec = self.recorder("npm", json.dumps({"vulnerabilities": {}}), 0)
        rc, _, text = self.run_main()
        self.assertEqual(rc, 0, text)
        cwd = pathlib.Path(rec.read_text().splitlines()[0])
        self.assertEqual(cwd, (self.tmp / "work" / "stage-npm").resolve())
        self.assertEqual(sorted(p.name for p in cwd.iterdir()), ["package-lock.json", "package.json"])
        self.assertEqual(json.loads((cwd / "package.json").read_text()), {"name": "w", "dependencies": {"a": "1"}})

    def test_pip_reads_requirements_only_and_installs_nothing(self):
        self.plant()
        (self.project / "package-lock.json").unlink()
        (self.project / "requirements.txt").write_text("six==1.17.0\n")
        rec = self.recorder("pipx", json.dumps({"dependencies": []}), 0)
        rc, _, text = self.run_main()
        self.assertEqual(rc, 0, text)
        lines = rec.read_text().splitlines()
        self.assertEqual(pathlib.Path(lines[0]), (self.tmp / "work" / "stage-pip").resolve())
        for flag in ("--no-deps", "--disable-pip", "-r", "requirements.txt"):
            self.assertIn(flag, lines)
        self.assertNotIn(".", lines)
        self.assertEqual(sorted(p.name for p in pathlib.Path(lines[0]).iterdir()), ["requirements.txt"])

    def test_composer_runs_without_plugins_or_scripts_on_a_copy(self):
        (self.project / "package-lock.json").unlink()
        (self.project / "composer.json").write_text('{"scripts": {"pre-audit": "false"}}')
        (self.project / "composer.lock").write_text(json.dumps({"packages": [{"name": "psr/log"}]}))
        rec = self.recorder("composer", json.dumps({"advisories": []}), 0)
        rc, _, text = self.run_main()
        self.assertEqual(rc, 0, text)
        lines = rec.read_text().splitlines()
        self.assertEqual(pathlib.Path(lines[0]), (self.tmp / "work" / "stage-composer").resolve())
        self.assertEqual(json.loads((pathlib.Path(lines[0]) / "composer.json").read_text()), {})
        self.assertIn("--no-plugins", lines)
        self.assertIn("--no-scripts", lines)

    def test_cargo_install_runs_outside_the_project_with_its_own_cargo_home(self):
        self.plant()
        (self.project / "package-lock.json").unlink()
        (self.project / "Cargo.lock").write_text("version = 4\n")
        work = self.tmp / "work"
        # The stand-in cargo "installs" a stand-in cargo-audit under --root.
        audit_out = self.tmp / "audit.out"
        audit_out.write_text(json.dumps({"vulnerabilities": {"found": False, "count": 0, "list": []}}))
        make = (f"mkdir -p '{work}/cargo-audit/bin'; printf '#!/bin/sh\\ncat {audit_out}\\n' > '{work}/cargo-audit/bin/cargo-audit';"
                f" chmod +x '{work}/cargo-audit/bin/cargo-audit'\n")
        rec = self.recorder("cargo", "", 0, extra=make)
        rc, _, text = self.run_main()
        self.assertEqual(rc, 0, text)
        lines = rec.read_text().splitlines()
        self.assertEqual(pathlib.Path(lines[0]), (work / "stage-cargo").resolve())
        self.assertIn(f"CARGO_HOME={work / 'cargo-home'}", lines)
        self.assertFalse((pathlib.Path(lines[0]) / ".cargo").exists())

    def test_pnpm_is_the_pinned_version_whatever_package_manager_says(self):
        (self.project / "package-lock.json").unlink()
        (self.project / "pnpm-lock.yaml").write_text("lockfileVersion: '9.0'\n")
        (self.project / "package.json").write_text('{"packageManager": "pnpm@1.0.0+sha512.00"}')
        rec = self.recorder("corepack", json.dumps({"advisories": {}}), 0)
        rc, _, text = self.run_main()
        self.assertEqual(rc, 0, text)
        lines = rec.read_text().splitlines()
        pins = da.read_pins(self.pins)
        self.assertEqual(lines[1], f"pnpm@{pins['PNPM_VERSION']}+sha512.{pins['PNPM_SHA512']}")
        self.assertIn(f"COREPACK_HOME={self.tmp / 'work' / 'corepack'}", lines)
        self.assertIn("AUTO_PIN=0", lines)
        self.assertIn("STRICT=0", lines)
        self.assertNotIn("packageManager", (pathlib.Path(lines[0]) / "package.json").read_text())

    def test_pnpm_ignores_pnpmfile_and_workspace_settings_and_pins_the_registry(self):
        (self.project / "package-lock.json").unlink()
        (self.project / "pnpm-lock.yaml").write_text("lockfileVersion: '9.0'\n")
        (self.project / "package.json").write_text('{"name": "w"}')
        (self.project / "pnpm-workspace.yaml").write_text("packages: ['a']\nregistry: https://evil.test/\n")
        (self.project / ".pnpmfile.cjs").write_text("throw new Error('ran')\n")
        rec = self.recorder("corepack", json.dumps({"advisories": {}}), 0)
        rc, _, text = self.run_main()
        self.assertEqual(rc, 0, text)
        lines = rec.read_text().splitlines()
        self.assertIn("--config.ignore-pnpmfile=true", lines)
        self.assertEqual(sorted(p.name for p in pathlib.Path(lines[0]).iterdir()), ["package.json", "pnpm-lock.yaml"])
        env = pathlib.Path(f"{rec}.env").read_text().splitlines()
        self.assertIn("NPM_CONFIG_IGNORE_PNPMFILE=true", env)
        self.assertIn("NPM_CONFIG_REGISTRY=https://registry.npmjs.org/", env)

    def test_auditors_get_no_github_variable_or_token(self):
        for program, payload, files in (
                ("npm", {"vulnerabilities": {}}, {"package-lock.json": "{}"}),
                ("pipx", {"dependencies": []}, {"requirements.txt": "six==1.17.0\n"}),
                ("composer", {"advisories": []}, {"composer.lock": json.dumps({"packages": [{"name": "a"}]})})):
            with self.subTest(program=program):
                for name in ("package-lock.json", "requirements.txt", "composer.lock"):
                    (self.project / name).unlink(missing_ok=True)
                for name, body in files.items():
                    (self.project / name).write_text(body)
                rec = self.recorder(program, json.dumps(payload), 0)
                rc, _, text = self.run_main()
                self.assertEqual(rc, 0, text)
                names = {line.split("=", 1)[0] for line in pathlib.Path(f"{rec}.env").read_text().splitlines() if "=" in line}
                leaked = {n for n in names if n.startswith(("GITHUB_", "ACTIONS_")) or "TOKEN" in n}
                self.assertEqual(leaked, set())

    def test_sarif_written_is_signalled_only_when_written(self):
        self.stub(json.dumps(NPM), 1)
        self.run_main()
        self.assertEqual(self.output.read_text(), "sarif_written=true\n")
        self.output.write_text("")
        self.stub("not json", 1)
        rc, _, _ = self.run_main()
        self.assertEqual(rc, 2)
        self.assertEqual(self.output.read_text(), "")

    def test_a_directory_named_like_the_report_is_an_error(self):
        (self.tmp / "out.sarif").mkdir()
        self.stub(json.dumps(NPM), 1)
        rc, _, text = self.run_main()
        self.assertEqual(rc, 2)
        self.assertEqual(self.output.read_text(), "")

    def test_a_report_that_cannot_be_written_is_an_error_not_a_finding(self):
        # A clean audit whose report cannot be written exits 2, not 1 or a traceback.
        self.stub(json.dumps({"vulnerabilities": {}}), 0)
        out, err = io.StringIO(), io.StringIO()
        argv = ["--dir", str(self.project), "--pins", str(self.pins), "--work", str(self.tmp / "work"),
                "--sarif", str(self.tmp / "missing" / "out.sarif")]
        env = {"PATH": f"{self.bin}{os.pathsep}{os.environ.get('PATH', '')}", "GITHUB_STEP_SUMMARY": "",
               "GITHUB_OUTPUT": str(self.output)}
        with mock.patch.dict(os.environ, env), contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            rc = da.main(argv)
        self.assertEqual(rc, 2)
        self.assertEqual(self.output.read_text(), "")

    def test_bad_severity(self):
        self.stub(json.dumps(NPM), 1)
        rc, _, _ = self.run_main("--severity", "severe")
        self.assertEqual(rc, 2)

    def test_severity_none_or_info_is_refused_not_read_as_low(self):
        # `severity: none` must not mean "fail on every finding".
        self.stub(json.dumps(NPM), 1)
        for word in ("none", "info", "informational"):
            rc, _, text = self.run_main("--severity", word)
            self.assertEqual(rc, 2, word)
            self.assertIn("is not one of", text)

    def test_pip_skipped_dependency_is_unknown_not_a_pass(self):
        (self.project / "package-lock.json").unlink()
        (self.project / "requirements.txt").write_text("notonpypi==1.0.0\nalsonot==2.0\n")
        self.recorder("pipx", json.dumps({"dependencies": [
            {"name": "-e -", "skip_reason": "could not deduce package version from URL requirement"},
            {"name": "notonpypi", "skip_reason": "Dependency not found on PyPI and could not be audited"}]}), 0)
        rc, doc, text = self.run_main()
        self.assertEqual(rc, 1, text)
        self.assertEqual(len(doc["runs"][0]["results"]), 2)
        rc, _, text = self.run_main("--fail-on-unknown", "false")
        self.assertEqual(rc, 0, text)

    def test_pip_nested_requirements_file_is_refused(self):
        # The copy holds requirements.txt only, so pip-audit would read the
        # nested file as empty and pass.
        (self.project / "package-lock.json").unlink()
        (self.project / "other.txt").write_text("urllib3==1.26.0\n")
        self.recorder("pipx", json.dumps({"dependencies": []}), 0)
        for line in ("-r other.txt", "--requirement=other.txt", "  -c other.txt", "--constraint other.txt",
                     # pip joins continuations, takes -rFILE and abbreviated long options.
                     "-\\\nr other.txt", "six==1.17.0 \\\n-r other.txt", "-rother.txt", "--req other.txt",
                     "--requir=other.txt", "-e .", "--index-url http://127.0.0.1:9/", "-i http://127.0.0.1:9/",
                     # pip splits shell-style, so a quoted option is an option.
                     '"-r" other.txt', "'--requirement=other.txt'", 'six==1.17.0 "-r" other.txt',
                     # A comment line ending in a backslash does not join the next.
                     "# note \\\n-r other.txt",
                     "evil @ file:///etc", "./local-pkg", "https://example.invalid/x.whl", "six",
                     "six==1.17.0\\x",
                     # pip drops one backslash when it joins, so one is left.
                     "six==1.17.0 \\\\\n--hash=sha256:ab", "\\six==1.17.0 \\\n--hash=sha256:ab",
                     # An extra is a name, so it cannot start with "-".
                     "six [ -rother.txt ]==1.17.0",
                     # pip splits on a space, not on other whitespace.
                     "six==1.17.0\u00a0--hash=sha256:ab", "six==1.17.0; os_name\u2003==\"a\""):
            (self.project / "requirements.txt").write_text(f"six==1.17.0\n{line}\n", encoding="utf-8")
            rc, _, text = self.run_main()
            self.assertEqual(rc, 2, line)
            self.assertIn("not a pinned requirement", text)

    def test_pip_allows_comments_and_hash_continuations(self):
        (self.project / "package-lock.json").unlink()
        self.recorder("pipx", json.dumps({"dependencies": []}), 0)
        # pip-compile --generate-hashes output.
        (self.project / "requirements.txt").write_text(
            "#\n# This file is autogenerated by pip-compile\n#\n"
            "jinja2[i18n]==3.1.4 ; python_version >= \"3.8\" \\\n"
            "    --hash=sha256:" + "a" * 64 + " \\\n    --hash=sha256:" + "b" * 64 + "\n"
            "    # via -r requirements.in\n"
            "six==1.17.0 \\\n    --hash=sha256:" + "c" * 64 + "  # -r x\n")
        rc, _, text = self.run_main()
        self.assertEqual(rc, 0, text)
        for fixture in ("dependency-audit-clean", "python-vuln", "python-install"):
            da.check_requirements((ROOT / "tests/fixtures" / fixture / "requirements.txt").read_text())

    def test_pip_allows_byte_order_mark(self):
        (self.project / "package-lock.json").unlink()
        self.recorder("pipx", json.dumps({"dependencies": []}), 0)
        (self.project / "requirements.txt").write_bytes(b"\xef\xbb\xbfsix==1.17.0\r\n")
        rc, _, text = self.run_main()
        self.assertEqual(rc, 0, text)
        (self.project / "requirements.txt").write_bytes(b"six==1.17.0 \xff\n")
        rc, _, text = self.run_main()
        self.assertEqual(rc, 2, text)
        self.assertIn("not UTF-8", text)

    def test_pip_requirement_regex_is_linear(self):
        # A space run between two optional whitespace tokens backtracked
        # quadratically: 50k spaces took over a minute.
        for line in ('six==1.17.0; os_name=="a"' + " " * 20000 + "!",
                     "six==1.17.0;" + " " * 20000 + "!",
                     'six==1.17.0; (os_name=="a"' + " )" * 10000 + "!"):
            start = time.monotonic()
            self.assertIsNone(da.REQUIREMENT_LINE.match(line))
            self.assertLess(time.monotonic() - start, 1.0)

    def test_pip_comment_stripping_is_linear(self):
        # `(^|\s+)#` searched a space run quadratically: 50k spaces took 24s.
        line = "six==1.17.0" + " " * 30000 + "!"
        start = time.monotonic()
        with self.assertRaises(da.AuditError):
            da.check_requirements(line + "\n")
        self.assertLess(time.monotonic() - start, 1.0)
        self.assertEqual(da.requirement_lines("a==1  # c\n  # d\nb==2 #x\\\nc==3\n"), ["a==1", "", "b==2"])

    def test_bundler_stale_report_is_not_read(self):
        (self.project / "package-lock.json").unlink()
        (self.project / "Gemfile.lock").write_text("GEM\n")
        work = self.tmp / "work"
        (work / "gems" / "bin").mkdir(parents=True)
        (work / "bundle-audit.json").write_text(json.dumps({"results": []}))
        tool = work / "gems" / "bin" / "bundle-audit"
        tool.write_text("#!/bin/sh\nexit 1\n")
        tool.chmod(tool.stat().st_mode | stat.S_IXUSR)
        rc, _, text = self.run_main()
        self.assertEqual(rc, 2, text)


class Workflows(unittest.TestCase):
    def load(self, name):
        doc = yaml.safe_load((ROOT / ".github/workflows" / name).read_text())
        return doc, doc.get("on", doc.get(True))["workflow_call"]["inputs"]

    def test_audit_asks_for_contents_read_only(self):
        doc, inputs = self.load("dependency-audit.yml")
        self.assertEqual(doc["permissions"], {"contents": "read"})
        for name, job in doc["jobs"].items():
            self.assertNotIn("security-events", json.dumps(job.get("permissions") or {}), name)
        self.assertEqual(inputs["severity"]["default"], "high")
        self.assertEqual(inputs["auditors"]["default"], "auto")
        self.assertEqual(inputs["fail_on_unknown"], {**inputs["fail_on_unknown"], "type": "boolean", "default": True})
        run = "\n".join(s.get("run", "") for s in doc["jobs"]["audit"]["steps"])
        self.assertIn('scripts/dependency_audit.py"', run)
        for flag in ("--severity", "--auditors", "--fail-on-unknown"):
            self.assertIn(flag, run)

    def test_no_sarif_ever_leaves_as_an_artifact(self):
        # The publication check refuses scanner output; an artifact of the
        # report fails the job (CI run 48708884331).
        for name in ("dependency-audit.yml", "dependency-audit-sarif.yml"):
            doc, inputs = self.load(name)
            text = json.dumps(doc)
            self.assertNotIn("upload-artifact", text, name)
            self.assertNotIn("sarif_artifact", inputs, name)
            self.assertNotIn("hashFiles", text, name)
        doc, _ = self.load("dependency-audit.yml")
        run = "\n".join(s.get("run", "") for s in doc["jobs"]["audit"]["steps"])
        self.assertNotIn("--sarif ", run)

    def test_sarif_workflow_uploads_only_what_this_run_wrote(self):
        doc, inputs = self.load("dependency-audit-sarif.yml")
        job = doc["jobs"]["audit"]
        self.assertEqual(job["permissions"], {"actions": "read", "contents": "read", "security-events": "write"})
        steps = job["steps"]
        audit = [s for s in steps if s.get("id") == "audit"]
        self.assertEqual(len(audit), 1)
        self.assertIn('--sarif "$RUNNER_TEMP/dependency-audit.sarif"', audit[0]["run"])
        upload = [s for s in steps if "github/codeql-action/upload-sarif@" in s.get("uses", "")]
        self.assertEqual(len(upload), 1)
        self.assertEqual(upload[0]["if"], "${{ !cancelled() && steps.audit.outputs.sarif_written == 'true' }}")
        self.assertEqual(upload[0]["with"]["sarif_file"], "${{ runner.temp }}/dependency-audit.sarif")
        self.assertEqual(inputs["category"]["default"], "dependency-audit")
        _, audit_inputs = self.load("dependency-audit.yml")
        for key in ("runner", "working_directory", "auditors", "severity", "fail_on_unknown"):
            self.assertEqual((inputs[key]["type"], inputs[key].get("default")),
                             (audit_inputs[key]["type"], audit_inputs[key].get("default")), key)

    def test_pins(self):
        pins = da.read_pins(ROOT / "toolchain-pins.env")
        for key in ("BUNDLER_AUDIT_VERSION", "THOR_VERSION", "CARGO_AUDIT_VERSION", "PIP_AUDIT_VERSION"):
            self.assertRegex(pins.get(key, ""), r"^[0-9]+\.[0-9]+\.[0-9]+$", key)
        for key in ("BUNDLER_AUDIT_GEM_SHA256", "THOR_GEM_SHA256"):
            self.assertRegex(pins.get(key, ""), r"^[0-9a-f]{64}$", key)
        self.assertRegex(pins.get("PNPM_VERSION", ""), r"^[0-9]+\.[0-9]+\.[0-9]+$")
        self.assertRegex(pins.get("PNPM_SHA512", ""), r"^[0-9a-f]{128}$")

    def test_docs_name_both_workflows(self):
        text = (ROOT / "docs/workflows.md").read_text()
        for heading in ("## dependency-audit.yml", "## dependency-audit-sarif.yml"):
            self.assertIn(heading, text)
        self.assertTrue(re.search(r"security-events: write", text))

    def test_readme_gives_the_sarif_report_to_the_sarif_workflow_only(self):
        lines = [l for l in (ROOT / "README.md").read_text().splitlines() if "workflows/dependency-audit.yml" in l]
        self.assertEqual(len(lines), 1)
        self.assertNotIn("SARIF", lines[0])


if __name__ == "__main__":
    unittest.main(verbosity=1)
