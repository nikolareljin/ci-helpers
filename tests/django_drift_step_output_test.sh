#!/usr/bin/env bash
# Runs the drift step of self-test-web.yml against the vendored ci_django.sh,
# with a stub `python` whose drift check prints `::error::` and `##[error]`
# lines. The step captures the script's output and prints it again, so every
# tool line it prints must sit behind the step prefix and inside a closed
# `::stop-commands::` block: an open block would switch off the step's own
# `::error::` lines, and a bare tool line would run as a workflow command.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

python3 -I - "$ROOT_DIR" "$work" <<'PY'
import os, re, subprocess, sys, yaml
root, work = sys.argv[1], sys.argv[2]
bin_dir = os.path.join(work, "bin")
app = os.path.join(work, "app")
os.makedirs(bin_dir)
os.makedirs(app)
open(os.path.join(app, "manage.py"), "w").write("# stub project\n")

# $2 is the manage.py subcommand. `test` leaves a marker, so the test below
# knows whether the tests ran.
stub = os.path.join(bin_dir, "python")
open(stub, "w").write("""#!/bin/sh
case "$2" in
  migrate) echo "Applying app.0001_initial... OK" ;;
  makemigrations)
    echo "::error::tool line on stdout"
    echo "##[error]tool line on stderr" >&2
    echo "Tests (not a step line)"
    exit "${STUB_CHECK_RC:-1}" ;;
  test) : > "$MARKER"; echo "ran the tests" ;;
esac
""")
os.chmod(stub, 0o755)

doc = yaml.safe_load(open(os.path.join(root, ".github/workflows/self-test-web.yml")))
steps = doc["jobs"]["django-drift-fails-at-the-migrations-step"]["steps"]
found = [s for s in steps if "HELPER" in (s.get("env") or {})]
assert len(found) == 1, len(found)
script = found[0]["run"]
helper = os.path.join(root, "vendor/script-helpers/scripts/ci_django.sh")
assert found[0]["env"]["HELPER"].endswith("/vendor/script-helpers/scripts/ci_django.sh")

def run(check_rc, helper=helper):
    marker = os.path.join(work, "tests-ran-%s" % check_rc)
    env = {
        "PATH": bin_dir + os.pathsep + os.environ["PATH"],
        "HOME": work, "HELPER": helper, "FIXTURE_DRIFT": "1",
        "GITHUB_ACTIONS": "true", "MARKER": marker, "STUB_CHECK_RC": str(check_rc),
    }
    p = subprocess.run(["bash", "-c", script], cwd=app, env=env,
                       stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    return p.returncode, p.stdout, os.path.exists(marker)

fail = 0
def check(ok, message, out=""):
    global fail
    if not ok:
        fail = 1
        print("FAIL: " + message)
        if out:
            print(out)

# Drift: the step passes, and the tests did not run.
rc, out, ran = run(1)
check(rc == 0, "the step exits %d on drift, expected 0" % rc, out)
check("drift stopped the run at Migrations" in out, "the step does not report the drift", out)
check(not ran, "the tests ran after drift")

# What the step printed, read as the runner reads it: a line that starts with
# `::` or holds `##[` is a command unless a stop-commands block is open.
token = None
commands = []
for line in out.splitlines():
    if token is not None:
        if line == "::%s::" % token:
            token = None
        else:
            check(line.startswith("Schema: ") or line.startswith("Migrations: "),
                  "a line in a stop-commands block has no step prefix: " + line)
        continue
    m = re.fullmatch(r"::stop-commands::([0-9a-f]+)", line)
    if m:
        token = m.group(1)
    elif line.lstrip().startswith("::") or "##[" in line:
        commands.append(line)
check(token is None, "a stop-commands block is left open", out)
check(not commands, "tool output reaches the runner as a command: %r" % commands, out)
check("Migrations: ::error::tool line on stdout" in out, "the stdout tool line is not printed with its prefix", out)
check("Migrations: ##?error]tool line on stderr" in out, "the stderr tool line is not printed with its prefix", out)

# No drift: the script goes on to the tests and exits 0, which the step must
# report as a blind gate (exit 1) with an `::error::` line that is a command.
rc, out, ran = run(0)
check(rc == 1, "the step exits %d when the drift check passes, expected 1" % rc, out)
check(ran, "the tests did not run after a clean drift check")
last = out.splitlines()[-1] if out.strip() else ""
check(last == "::error::drift did not fail the run; the gate is blind", "the step's own ::error:: line is missing: " + last, out)
token = None
for line in out.splitlines():
    if token is None:
        m = re.fullmatch(r"::stop-commands::([0-9a-f]+)", line)
        token = m.group(1) if m else None
    elif line == "::%s::" % token:
        token = None
check(token is None, "a stop-commands block is open when the step reports", out)

# The step must still see the tests run after a failed drift check. The real
# script cannot do that, so a stand-in prints the script's own `Tests (` line,
# taken from the run above, after a failed Migrations step.
step_lines = [l for l in out.splitlines() if "Tests (host)" in l]
check(len(step_lines) == 1, "expected one `Tests (host)` step line, got %d" % len(step_lines), out)
if step_lines:
    lines_file = os.path.join(work, "lines")
    open(lines_file, "w").write("[ERROR] Migrations failed (exit 1): x\n" + step_lines[0] + "\n")
    standin = os.path.join(bin_dir, "standin")
    open(standin, "w").write("#!/bin/sh\ncat '%s' >&2\nexit 1\n" % lines_file)
    os.chmod(standin, 0o755)
    rc, out, _ = run(1, standin)
    check(rc == 1, "the step exits %d when the tests ran after drift, expected 1" % rc, out)
    check("::error::the tests ran after drift was found" in out, "the step does not report tests that ran after drift", out)

sys.exit(fail)
PY
echo "django drift step output: ok"
