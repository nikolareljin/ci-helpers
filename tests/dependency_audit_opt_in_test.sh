#!/usr/bin/env bash
# SCRIPT: dependency_audit_opt_in_test.sh
# DESCRIPTION: The `run_audit` input of node.yml, react.yml, python.yml,
#              rust.yml and php.yml. Each defaults to false, gates one
#              `audit` job that calls the matching *-scan.yml with
#              `contents: read` and nothing more (a nested job's permissions
#              are checked when a caller loads the preset, skipped or not),
#              passes only inputs both sides declare, and turns off every
#              stage but the audit. The auditors are pinned: cargo-audit by
#              CARGO_AUDIT_VERSION and pip-audit by PIP_AUDIT_VERSION in
#              toolchain-pins.env, in every copy of the pip-audit command.
# USAGE: bash tests/dependency_audit_opt_in_test.sh
# ----------------------------------------------------
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"

python3 - "$root" <<'PY'
import re, sys, yaml

root = sys.argv[1]
wf = f"{root}/.github/workflows"
fail = []


def load(name):
    with open(f"{wf}/{name}") as f:
        d = yaml.safe_load(f)
    on = d.get("on", d.get(True))
    return d, on["workflow_call"]["inputs"]


pins = dict(
    line.split("=", 1)
    for line in open(f"{root}/toolchain-pins.env").read().splitlines()
    if re.match(r"^[A-Z0-9_]+=", line)
)

# Every stage of the scan workflow that is not the audit, and the value that
# turns it off.
presets = {
    "node.yml": ("node-scan.yml", {"install_command": "", "lint_command": "", "test_command": "", "build_command": ""}),
    "react.yml": ("node-scan.yml", {"install_command": "", "lint_command": "", "test_command": "", "build_command": ""}),
    "python.yml": ("python-scan.yml", {"install_command": "", "lint_command": "", "unit_command": "", "django_command": ""}),
    "rust.yml": ("rust-scan.yml", {"lint_command": "", "test_command": ""}),
    "php.yml": ("php-scan.yml", {"unit_command": "", "lint_wp_command": "",
                                 "lint_drupal_command": "", "lint_laravel_command": "",
                                 "lint_pimcore_command": "", "wp_cli_scan": False}),
}

for preset, (scan, off) in presets.items():
    d, inputs = load(preset)
    ri = inputs.get("run_audit")
    if ri != {"type": "boolean", "default": False}:
        fail.append(f"{preset}: run_audit must be a boolean defaulting to false, got {ri!r}")
    job = d["jobs"].get("audit")
    if not job:
        fail.append(f"{preset}: no audit job")
        continue
    if job.get("if") != "${{ inputs.run_audit }}":
        fail.append(f"{preset}: audit job if is {job.get('if')!r}")
    if job.get("permissions") != {"contents": "read"}:
        fail.append(f"{preset}: audit job permissions are {job.get('permissions')!r}, not contents: read")
    if job.get("uses") != f"./.github/workflows/{scan}":
        fail.append(f"{preset}: audit job calls {job.get('uses')!r}, not {scan}")
    sd, sinputs = load(scan)
    for jn, sj in sd["jobs"].items():
        if sj.get("permissions") != {"contents": "read"}:
            fail.append(f"{scan}: job {jn} asks for {sj.get('permissions')!r}; the preset grants contents: read only")
    if sd.get("permissions") not in (None, {"contents": "read"}):
        fail.append(f"{scan}: workflow permissions {sd.get('permissions')!r}")
    w = job.get("with") or {}
    for k, v in w.items():
        if k not in sinputs:
            fail.append(f"{preset}: passes {k}, which {scan} does not declare")
        for ref in re.findall(r"inputs\.(\w+)", str(v)):
            if ref not in inputs:
                fail.append(f"{preset}: {k} reads inputs.{ref}, which {preset} does not declare")
    for k, v in off.items():
        if w.get(k, object()) != v:
            fail.append(f"{preset}: audit job must set {k}: {v!r}, got {w.get(k)!r}")
    # `composer audit` reads vendor/, so with composer_command off it exits 1
    # on every project: "No installed packages found".
    if scan == "php-scan.yml" and "composer_command" in w:
        fail.append(f"{preset}: audit job sets composer_command, but composer audit needs the install")
    if "audit_command" in w and not w["audit_command"]:
        fail.append(f"{preset}: audit job turns the audit itself off")
    if scan == "python-scan.yml":
        cmd = w.get("audit_command", "")
        runs = re.findall(r"pipx run (?:--spec (\S+) )?pip-audit", cmd)
        want = f"pip-audit=={pins.get('PIP_AUDIT_VERSION')}"
        if not runs or any(r != want for r in runs):
            fail.append(f"{preset}: every pip-audit run must be `pipx run --spec {want} pip-audit`, got {runs!r}")

# node.yml and react.yml call the same scan workflow and must stay identical.
nd, ni = load("node.yml")
rd_, ri_ = load("react.yml")
if nd["jobs"].get("audit") != rd_["jobs"].get("audit") or ni.get("run_audit") != ri_.get("run_audit"):
    fail.append("node.yml and react.yml: run_audit or the audit job differ")

# Every other copy of the pip-audit command: python-scan.yml's recommended
# value, the self-test leg that runs it, and docs/workflows.md.
want = f"pip-audit=={pins.get('PIP_AUDIT_VERSION')}"
for rel in (".github/workflows/python-scan.yml", ".github/workflows/self-test-web.yml", "docs/workflows.md"):
    text = open(f"{root}/{rel}").read()
    runs = re.findall(r"pipx run (?:--spec (\S+) )?pip-audit\b", text)
    if not runs or any(r != want for r in runs):
        fail.append(f"{rel}: every `pipx run pip-audit` must be `pipx run --spec {want} pip-audit`, got {runs!r}")

# cargo-audit is installed at the pinned version only.
if not re.fullmatch(r"\d+\.\d+\.\d+", pins.get("CARGO_AUDIT_VERSION", "")):
    fail.append("toolchain-pins.env: CARGO_AUDIT_VERSION is missing or not X.Y.Z")
rd, _ = load("rust-scan.yml")
steps = {s.get("name"): s for s in rd["jobs"]["scan"]["steps"]}
inst = steps.get("Install cargo-audit", {})
installs = re.findall(r"cargo install cargo-audit[^\n]*", inst.get("run", ""))
if installs != ['cargo install cargo-audit --version "=$CARGO_AUDIT_VERSION" --locked']:
    fail.append(f"rust-scan.yml: cargo-audit install is {installs!r}")
if (inst.get("env") or {}).get("CARGO_AUDIT_VERSION") != "${{ steps.rust.outputs.cargo_audit_version }}":
    fail.append("rust-scan.yml: Install cargo-audit does not read the pinned version from the Setup Rust step")
setup = steps.get("Setup Rust", {})
if setup.get("id") != "rust" or "CARGO_AUDIT_VERSION" not in setup.get("run", ""):
    fail.append("rust-scan.yml: Setup Rust does not read CARGO_AUDIT_VERSION")

for f in fail:
    print(f"FAIL {f}")
if fail:
    sys.exit(1)
print(f"ok: run_audit on {len(presets)} presets, cargo-audit and pip-audit pinned")
PY
