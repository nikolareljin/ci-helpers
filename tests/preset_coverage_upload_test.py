#!/usr/bin/env python3
"""coverage_upload on the language presets, and the engine behind it.

The presets (node, react, python, go, rust, java, csharp):
  - off by default: the `ci` job is the call to ci.yml it always was, with
    one `if:` term added, and takes no coverage input and no secret;
  - on: `ci-coverage` runs the same `with:` through ci-coverage.yml under
    the name `ci`, without `cache`, with no secret; `coverage` needs it and
    is the only job handed `codecov_token`, by name;
  - the token is optional at every hop, so a run without one (a pull
    request from a fork) reaches coverage-upload.yml's gate, which is run
    here as written: no token is a notice and run=false, not a failure;
  - go.yml refuses coverage_upload with modules, run here as written.

ci-coverage.yml:
  - declares no secret and reads none, holds `contents: read`, and its
    command steps are ci.yml's, in ci.yml's order;
  - every setup action has its cache off, by the value
    scripts/check_cache_trust.py asks for;
  - the reports are staged by the library script, checked by the
    publication check, and only that snapshot is uploaded, for one day.

The cache rule is driven, not asserted: scripts/check_cache_trust.py passes
this tree and fails a copy where a preset's coverage job is fed by ci.yml,
and a copy where a setup step of the engine restores a cache.
scripts/check_privileged_jobs.py fails a copy where the token is handed to
the job that runs the commands.

Usage: python3 tests/preset_coverage_upload_test.py
"""
import os
import pathlib
import re
import shutil
import subprocess
import sys
import tempfile

import yaml

ROOT = pathlib.Path(__file__).resolve().parent.parent
WF = ROOT / ".github/workflows"
PRESETS = ("node", "react", "python", "go", "rust", "java", "csharp")
COMMANDS = ("Install", "Lint", "Test", "Build", "Docker", "E2E", "Extra")
TOKEN = "${{ secrets.codecov_token }}"

failures = []


def check(ok, msg):
    if not ok:
        failures.append(msg)


def load(name):
    return yaml.safe_load((WF / name).read_text())


def call(doc):
    return (doc.get(True) or doc.get("on"))["workflow_call"]


def reads_secret(value):
    return re.search(r"\bsecrets\b|github\.token", yaml.safe_dump(value), re.I) is not None


# ------------------------------------------------------------------ presets
for name in PRESETS:
    doc = load(f"{name}.yml")
    wc = call(doc)
    inputs, jobs = wc["inputs"], doc["jobs"]
    where = f"{name}.yml"

    up = inputs.get("coverage_upload") or {}
    check(up.get("type") == "boolean" and up.get("default") is False,
          f"{where}: coverage_upload is not a boolean that defaults to false")
    files = inputs.get("coverage_files") or {}
    check(files.get("type") == "string" and files.get("default") == "" and not files.get("required"),
          f"{where}: coverage_files is not an optional string that defaults to empty")
    secrets = wc.get("secrets") or {}
    check(list(secrets) == ["codecov_token"] and secrets["codecov_token"].get("required") is False,
          f"{where}: codecov_token is not the one declared secret, or is required")

    # Off by default: `ci` is still the call to ci.yml, untouched but for the if.
    ci = jobs.get("ci") or {}
    check(ci.get("uses") == "./.github/workflows/ci.yml", f"{where}: jobs.ci no longer calls ci.yml")
    off = "inputs.modules == '' && !inputs.coverage_upload" if name == "go" else "!inputs.coverage_upload"
    check(ci.get("if") == "${{ " + off + " }}", f"{where}: jobs.ci if is {ci.get('if')!r}")
    check(set(ci) <= {"if", "permissions", "needs", "uses", "with"} and "name" not in ci,
          f"{where}: jobs.ci has keys it did not have: {sorted(ci)}")
    check(ci.get("permissions") == {"contents": "read"}, f"{where}: jobs.ci permissions changed")
    check(not any("coverage" in k for k in ci.get("with", {})) and not reads_secret(ci),
          f"{where}: jobs.ci takes a coverage input or reads a secret")
    check("cache" in ci.get("with", {}), f"{where}: jobs.ci no longer forwards cache")

    # On: the same call through the engine without caches, under the same name.
    cov = jobs.get("ci-coverage") or {}
    on = "inputs.modules == '' && inputs.coverage_upload" if name == "go" else "inputs.coverage_upload"
    check(cov.get("uses") == "./.github/workflows/ci-coverage.yml", f"{where}: jobs.ci-coverage does not call ci-coverage.yml")
    check(cov.get("name") == "ci", f"{where}: jobs.ci-coverage is not named ci, so the check name changes")
    check(cov.get("if") == "${{ " + on + " }}", f"{where}: jobs.ci-coverage if is {cov.get('if')!r}")
    check(cov.get("permissions") == {"contents": "read"}, f"{where}: jobs.ci-coverage permissions are not contents: read")
    check(cov.get("needs") == ci.get("needs"), f"{where}: jobs.ci-coverage needs differ from jobs.ci")
    check("secrets" not in cov and not reads_secret(cov),
          f"{where}: jobs.ci-coverage, which runs the caller's commands, is handed a secret")
    want = dict(ci.get("with", {}))
    want.pop("cache", None)
    want["coverage_files"] = "${{ inputs.coverage_files }}"
    check(cov.get("with") == want,
          f"{where}: jobs.ci-coverage with: is not jobs.ci's without cache plus coverage_files")

    # The one job with the token: no caller code, the artifact of ci-coverage.
    job = jobs.get("coverage") or {}
    check(job.get("uses") == "./.github/workflows/coverage-upload.yml", f"{where}: jobs.coverage does not call coverage-upload.yml")
    check(job.get("needs") == "ci-coverage", f"{where}: jobs.coverage does not need exactly ci-coverage")
    check(job.get("if") == "${{ inputs.coverage_upload }}", f"{where}: jobs.coverage if is {job.get('if')!r}")
    check(job.get("permissions") == {"contents": "read"}, f"{where}: jobs.coverage permissions are not contents: read")
    check(job.get("secrets") == {"codecov_token": TOKEN},
          f"{where}: jobs.coverage secrets are {job.get('secrets')!r}, not the one token by name")
    check(job.get("with") == {"artifact_name": "${{ needs.ci-coverage.outputs.artifact }}",
                              "files": "${{ inputs.coverage_files }}"},
          f"{where}: jobs.coverage with: is {job.get('with')!r}")

    # No other job of the preset reads a secret.
    for jid, body in jobs.items():
        if jid != "coverage":
            check(not reads_secret(body), f"{where}: jobs.{jid} reads a secret")

    out = (wc.get("outputs") or {}).get("coverage_uploaded") or {}
    check(out.get("value") == "${{ jobs.coverage.outputs.uploaded || 'false' }}",
          f"{where}: output coverage_uploaded is {out.get('value')!r}")

# ------------------------------------------------------------------- engine
engine_text = (WF / "ci-coverage.yml").read_text()
engine = yaml.safe_load(engine_text)
ewc = call(engine)
check("secrets" not in ewc, "ci-coverage.yml declares a secret")
code = "\n".join(l for l in engine_text.splitlines() if not l.lstrip().startswith("#"))
check(not re.search(r"\bsecrets\s*[.\[]|github\.token|secrets:\s*inherit", code, re.I),
      "ci-coverage.yml reads a secret or the job token")
check(list(engine["jobs"]) == ["ci"], "ci-coverage.yml has a job other than ci")
ejob = engine["jobs"]["ci"]
check(ejob.get("permissions") == {"contents": "read"} and "permissions" not in engine,
      "ci-coverage.yml: jobs.ci does not hold exactly contents: read")
check("environment" not in ejob, "ci-coverage.yml: jobs.ci names an environment")
check(ewc["inputs"]["coverage_files"].get("required") is True, "ci-coverage.yml: coverage_files is not required")
check("cache" not in ewc["inputs"], "ci-coverage.yml has a cache input")
check(ewc["outputs"]["artifact"]["value"] == "${{ jobs.ci.outputs.artifact }}"
      and ejob["outputs"]["artifact"] == "${{ steps.stage.outputs.artifact }}",
      "ci-coverage.yml: the artifact output is not the stage step's")

steps = ejob["steps"]
names = [s.get("name") for s in steps]
ci_steps = {s.get("name"): s for s in load("ci.yml")["jobs"]["ci"]["steps"]}
esteps = {s.get("name"): s for s in steps}
for n in COMMANDS + ("Validate submodules input",):
    check(esteps.get(n) == ci_steps.get(n) and n in ci_steps, f"ci-coverage.yml: step '{n}' is not ci.yml's")
order = [n for n in names if n in COMMANDS]
check(order == [n for n in ci_steps if n in COMMANDS] and len(order) == len(COMMANDS),
      "ci-coverage.yml: the command steps are not in ci.yml's order")


# The whole run of steps from Install to Extra, compared as a block: a step
# added to ci.yml between them, or one changed, is drift.
def block(seq):
    ns = [s.get("name") for s in seq]
    if "Install" not in ns or "Extra" not in ns:
        return None
    return seq[ns.index("Install"):ns.index("Extra") + 1]


ci_list = load("ci.yml")["jobs"]["ci"]["steps"]
check(block(ci_list) is not None and block(ci_list) == block(steps),
      "ci-coverage.yml: the steps from Install to Extra are not ci.yml's, step for step")
# The checkout and Setup Rust are ci.yml's too.
ci_checkout = [s for s in ci_list if str(s.get("uses", "")).startswith("actions/checkout@") and "with" in s
               and "path" not in s["with"]]
en_checkout = [s for s in steps if str(s.get("uses", "")).startswith("actions/checkout@") and "with" in s
               and "path" not in s["with"]]
check(len(ci_checkout) == 1 and ci_checkout == en_checkout, "ci-coverage.yml: the checkout step is not ci.yml's")
check(esteps.get("Setup Rust") == ci_steps.get("Setup Rust") and "Setup Rust" in ci_steps,
      "ci-coverage.yml: step 'Setup Rust' is not ci.yml's")

# Each preset forwards only inputs the engine declares, with ci.yml's defaults.
ci_inputs = call(load("ci.yml"))["inputs"]
for key, spec in ewc["inputs"].items():
    if key == "coverage_files":
        continue
    check(key in ci_inputs and ci_inputs[key].get("default") == spec.get("default")
          and ci_inputs[key].get("type") == spec.get("type"),
          f"ci-coverage.yml: input {key} is not ci.yml's, or its default differs")

SETUP_OFF = {"actions/setup-node": {"cache": "", "package-manager-cache": False},
             "actions/setup-java": {"cache": ""}, "actions/setup-python": {"cache": ""},
             "actions/setup-go": {"cache": False}, "actions/setup-dotnet": {"cache": False}}
seen = set()
for s in steps:
    act = str(s.get("uses", "")).partition("@")[0]
    check(not act.startswith("actions/cache"), f"ci-coverage.yml: step '{s.get('name')}' uses {act}")
    if act in SETUP_OFF:
        seen.add(act)
        for k, v in SETUP_OFF[act].items():
            check(s.get("with", {}).get(k, "missing") == v and type(s["with"][k]) is type(v),
                  f"ci-coverage.yml: {act} does not set {k} off")
        ci_twin = ci_steps[s["name"]]
        check(s["uses"] == ci_twin["uses"] and s.get("if") == ci_twin.get("if"),
              f"ci-coverage.yml: step '{s['name']}' is not ci.yml's action or condition")
check(seen == set(SETUP_OFF), f"ci-coverage.yml: setup actions are {sorted(seen)}")

# The order that matters: paths checked before the first command, reports
# staged after the last, the publication check on the staged directory, and
# the upload reading only its snapshot.
def at(n):
    return names.index(n) if n in names else -1


check(0 <= at("Isolate ci-helpers scripts") < at("Check the coverage settings") < at("Install"),
      "ci-coverage.yml: the coverage paths are not checked before the first command")
check(at("Extra") < at("Stage the coverage reports") < at("Check publication files") < at("Upload the coverage reports"),
      "ci-coverage.yml: stage, publication check and upload are not in that order after the commands")
for n in ("Check the coverage settings", "Stage the coverage reports"):
    s = esteps.get(n) or {}
    check("if" not in s, f"ci-coverage.yml: step '{n}' has an if:, so a failed command could still stage")
    check('/bin/bash "$run_lib/scripts/coverage_stage.sh"' in s.get("run", "")
          and '. "$run_lib/scripts/lib_path.sh" secret' in s.get("run", ""),
          f"ci-coverage.yml: step '{n}' does not run coverage_stage.sh from the verified copy on the system PATH")
    check(s.get("env", {}).get("COVERAGE_FILES") == "${{ inputs.coverage_files }}" and "${{" not in s.get("run", ""),
          f"ci-coverage.yml: step '{n}' does not take coverage_files through env")
stage = esteps.get("Stage the coverage reports") or {}
staged = stage.get("env", {}).get("OUT_DIR")
check(staged == "${{ runner.temp }}/ci-coverage-out", "ci-coverage.yml: reports are not staged under runner.temp")
pub = esteps.get("Check publication files") or {}
check(pub.get("with", {}).get("paths") == staged and pub.get("with", {}).get("mode") == "artifact",
      "ci-coverage.yml: the publication check does not read the staged directory")
upload = esteps.get("Upload the coverage reports") or {}
uw = upload.get("with", {})
check(str(upload.get("uses", "")).startswith("actions/upload-artifact@")
      and uw.get("path") == "${{ steps.ci_publication_check_1.outputs.paths }}"
      and uw.get("name") == "${{ steps.stage.outputs.artifact }}"
      and uw.get("retention-days") == 1 and uw.get("if-no-files-found") == "error",
      "ci-coverage.yml: the upload is not the checked snapshot under the staged name, for one day")
check(sum(1 for s in steps if "upload-artifact" in str(s.get("uses", ""))) == 1,
      "ci-coverage.yml uploads more than one artifact")

# ------------------------------------------------- the steps, run as written
def run_step(script, env):
    with tempfile.TemporaryDirectory() as tmp:
        out = pathlib.Path(tmp, "out")
        out.write_text("")
        full = {"PATH": os.environ["PATH"], "HOME": tmp, "GITHUB_OUTPUT": str(out), **env}
        p = subprocess.run(["bash", "-c", script], env=full, capture_output=True, text=True)
        return p.returncode, p.stdout + p.stderr, out.read_text()


# No token: the upload workflow's gate, which every preset reaches.
upl = load("coverage-upload.yml")
check(call(upl)["secrets"]["codecov_token"].get("required") is False,
      "coverage-upload.yml: codecov_token is required, so a fork's run fails to start")
gate = upl["jobs"]["gate"]
gstep = [s for s in gate["steps"] if s.get("id") == "gate"][0]
check(gstep["env"].get("HAVE_TOKEN") == "${{ secrets.codecov_token != '' }}", "coverage-upload.yml: the gate does not read the token as != ''")
check(upl["jobs"]["upload"].get("if") == "${{ needs.gate.outputs.run == 'true' }}", "coverage-upload.yml: the upload job does not wait for the gate")
base = {"ARTIFACT_NAME": "coverage-1-1-0123456789abcdef", "DRY_RUN": "false"}
rc, log, out = run_step(gstep["run"], {**base, "HAVE_TOKEN": "false"})
check(rc == 0 and "run=false" in out and "::notice::" in log and "::error::" not in log,
      f"no token: the gate did not pass with a notice and run=false (rc={rc}, out={out!r})")
rc, log, out = run_step(gstep["run"], {**base, "HAVE_TOKEN": "true"})
check(rc == 0 and "run=true" in out, f"a token: the gate did not set run=true (rc={rc})")

# go.yml: modules and coverage_upload together stop before any leg.
go = load("go.yml")
rstep = [s for s in go["jobs"]["resolve-modules"]["steps"] if s.get("id") == "resolve"][0]
check(rstep["env"].get("COVERAGE_UPLOAD") == "${{ inputs.coverage_upload }}", "go.yml: resolve-modules does not read coverage_upload")
env = {"MODULES": '["api", "worker"]', "WORKDIR": "."}
rc, log, out = run_step(rstep["run"], {**env, "COVERAGE_UPLOAD": "true"})
check(rc == 1 and "coverage_upload does not work with modules" in log and "modules=" not in out,
      f"go.yml: modules with coverage_upload was not refused (rc={rc})")
rc, log, out = run_step(rstep["run"], {**env, "COVERAGE_UPLOAD": "false"})
check(rc == 0 and 'modules=["api","worker"]' in out, f"go.yml: modules without coverage_upload no longer resolves (rc={rc}, {log!r})")
for jid in ("ci-coverage", "coverage"):
    check("resolve-modules" not in str(go["jobs"][jid].get("needs")), f"go.yml: jobs.{jid} joined the modules path")

# ------------------------------------------------------- the gates, driven
def gate_run(script, tree):
    p = subprocess.run(["python3", str(ROOT / "scripts" / script), "--root", str(tree)],
                       capture_output=True, text=True)
    return p.returncode, p.stdout + p.stderr


def mutant(tmp, name, edit):
    tree = pathlib.Path(tmp, name)
    shutil.copytree(ROOT / ".github", tree / ".github")
    for rel, (old, new) in edit.items():
        path = tree / ".github/workflows" / rel
        text = path.read_text()
        if text.count(old) < 1:
            failures.append(f"premise: {rel} does not hold {old!r}; the mutant changed nothing")
        path.write_text(text.replace(old, new))
    return tree


with tempfile.TemporaryDirectory() as tmp:
    rc, log = gate_run("check_cache_trust.py", ROOT)
    check(rc == 0, f"check_cache_trust.py fails this tree:\n{log}")
    rc, log = gate_run("check_privileged_jobs.py", ROOT)
    check(rc == 0, f"check_privileged_jobs.py fails this tree:\n{log}")

    # The coverage job fed by ci.yml, with its caches: what the engine exists to avoid.
    tree = mutant(tmp, "fed-by-ci", {"java.yml": (
        "    uses: ./.github/workflows/ci-coverage.yml\n", "    uses: ./.github/workflows/ci.yml\n")})
    rc, log = gate_run("check_cache_trust.py", tree)
    check(rc == 1 and "ci.yml: jobs.ci" in log and "java.yml: jobs.ci-coverage" in log,
          f"check_cache_trust.py passes a preset whose coverage job is fed by ci.yml (rc={rc})")

    tree = mutant(tmp, "engine-caches", {"ci-coverage.yml": ('          cache: ""\n          package-manager-cache: false\n',
                                                             "          cache: npm\n")})
    rc, log = gate_run("check_cache_trust.py", tree)
    check(rc == 1 and "ci-coverage.yml: jobs.ci" in log and "setup-node" in log,
          f"check_cache_trust.py passes an engine whose setup-node restores a cache (rc={rc})")

    # The token handed to the job that runs the caller's commands.
    tree = mutant(tmp, "token-in-ci", {"ci-coverage.yml": (
        "      - name: Test\n        if: ${{ inputs.test_command != '' }}\n",
        "      - name: Test\n        if: ${{ inputs.test_command != '' }}\n        env:\n          CODECOV_TOKEN: ${{ secrets.codecov_token }}\n")})
    rc, log = gate_run("check_privileged_jobs.py", tree)
    check(rc == 1 and "ci-coverage.yml" in log,
          f"check_privileged_jobs.py passes an engine whose Test step holds the token (rc={rc})")

if failures:
    for f in failures:
        print(f"FAIL {f}")
    sys.exit(1)
print(f"coverage_upload: {len(PRESETS)} presets off by default, the token in one job with no caller code, "
      "no token is a notice, and the engine restores no cache")
