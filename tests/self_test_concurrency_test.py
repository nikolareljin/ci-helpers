#!/usr/bin/env python3
"""Own pull request workflows cancel a superseded pull request run, and only that.

Covers the self-test workflows and the repository's own pull request checks.

Fails when one of these workflows has no concurrency block, keys its group on
something shared by two pull requests or by a push run, or cancels outside
pull_request.
"""
import sys
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parent.parent
FILES = [
    "self-test.yml",
    "self-test-compiled.yml",
    "self-test-matrix.yml",
    "self-test-web.yml",
    "docs-site-pr.yml",
    "gitleaks-check.yml",
    "vendor-check.yml",
    "workflow-yaml-check.yml",
]
GROUP = (
    "${{ github.workflow }}-${{ github.event_name == 'pull_request' "
    "&& github.event.pull_request.number || github.run_id }}"
)
CANCEL = "${{ github.event_name == 'pull_request' }}"


def check(path: Path) -> list[str]:
    doc = yaml.safe_load(path.read_text())
    errors = []
    conc = doc.get("concurrency")
    if not isinstance(conc, dict):
        return [f"{path.name}: no workflow-level concurrency block"]
    if conc.get("group") != GROUP:
        errors.append(f"{path.name}: group is {conc.get('group')!r}, want {GROUP!r}")
    if conc.get("cancel-in-progress") != CANCEL:
        errors.append(f"{path.name}: cancel-in-progress is {conc.get('cancel-in-progress')!r}, want {CANCEL!r}")
    # A reusable workflow's github.workflow is the caller's name, so a
    # workflow-level group here would share and cancel the caller's runs.
    if "workflow_call" in (doc.get("on", doc.get(True)) or {}):
        errors.append(f"{path.name}: is a reusable workflow; use job-level concurrency")
    # PyYAML reads the bare key `on` as True.
    triggers = doc.get("on", doc.get(True)) or {}
    push = triggers.get("push") or {}
    if push and push.get("branches") != ["main"]:
        errors.append(f"{path.name}: push runs on {push.get('branches')!r}; only main is expected")
    return errors


def main() -> int:
    errors = []
    for name in FILES:
        errors += check(ROOT / ".github" / "workflows" / name)
    for e in errors:
        print(f"FAIL: {e}")
    if not errors:
        print(f"ok: {len(FILES)} workflows cancel only superseded pull request runs")
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main())
