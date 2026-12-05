#!/usr/bin/env python3
"""The self-test workflows cancel a superseded pull request run, and only that.

Fails when a self-test workflow has no concurrency block, keys its group on
something shared by two pull requests or by a push run, or cancels outside
pull_request.
"""
import sys
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parent.parent
FILES = ["self-test.yml", "self-test-compiled.yml", "self-test-web.yml"]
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
        print(f"ok: {len(FILES)} self-test workflows cancel only superseded pull request runs")
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main())
