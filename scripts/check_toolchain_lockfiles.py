#!/usr/bin/env python3
"""Check that the fastlane, wrangler and vsce/ovsx lockfiles match toolchain-pins.env.

    python3 scripts/check_toolchain_lockfiles.py              # this repository
    python3 scripts/check_toolchain_lockfiles.py --root DIR   # a tree elsewhere

scripts/install_fastlane.sh, scripts/setup_wrangler.sh and
scripts/setup_vscode_publish.sh refuse a mismatch,
but only inside a release or deploy job of a caller. This runs on every pull
request, so a bump that moves the pin and not the lockfile (or the reverse)
fails here first.

Checked:
  fastlane  scripts/fastlane/Gemfile pins FASTLANE_VERSION; Gemfile.lock
            resolves it, depends on it exactly, carries a sha256 for it in
            CHECKSUMS, is BUNDLED WITH BUNDLER_VERSION, and its CHECKSUMS
            line for bundler is BUNDLER_VERSION with BUNDLER_GEM_SHA256.
  wrangler  scripts/wrangler/package.json and package-lock.json (root
            dependency and node_modules/wrangler) pin WRANGLER_VERSION from
            the registry tarball of that version.
  vsce      scripts/vscode-publish/package.json and package-lock.json pin
  ovsx      @vscode/vsce at VSCE_VERSION and ovsx at OVSX_VERSION from the
            registry tarballs of those versions, and every entry of the
            lockfile is a registry.npmjs.org tarball with a sha512 integrity.

EXIT_CODES:
  0  everything matches
  1  at least one mismatch
  2  a file is missing or cannot be read
"""
from __future__ import annotations

import argparse
import json
import re
import sys
from pathlib import Path


def read_pins(path: Path) -> dict[str, str]:
    pins: dict[str, str] = {}
    for line in path.read_text(encoding="utf-8").splitlines():
        m = re.match(r"^([A-Z0-9_a-z]+)=(.*)$", line)
        if m:
            pins[m.group(1)] = m.group(2).strip()
    return pins


def check_fastlane(root: Path, pins: dict[str, str]) -> list[str]:
    out: list[str] = []
    version = pins.get("FASTLANE_VERSION", "")
    bundler = pins.get("BUNDLER_VERSION", "")
    if not version:
        return ["toolchain-pins.env has no FASTLANE_VERSION"]
    gemfile = (root / "scripts/fastlane/Gemfile").read_text(encoding="utf-8")
    lock = (root / "scripts/fastlane/Gemfile.lock").read_text(encoding="utf-8")
    if not re.search(rf'^gem "fastlane", "{re.escape(version)}"$', gemfile, re.M):
        out.append(f"scripts/fastlane/Gemfile does not pin fastlane {version}")
    if not re.search(rf"^    fastlane \({re.escape(version)}\)$", lock, re.M):
        out.append(f"Gemfile.lock does not resolve fastlane {version}")
    if not re.search(rf"^  fastlane \(= {re.escape(version)}\)$", lock, re.M):
        out.append(f"Gemfile.lock DEPENDENCIES does not pin fastlane (= {version})")
    if not re.search(rf"^  fastlane \({re.escape(version)}\) sha256=[0-9a-f]{{64}}$", lock, re.M):
        out.append(f"Gemfile.lock CHECKSUMS has no sha256 for fastlane {version}")
    m = re.search(r"^BUNDLED WITH\n\s+(\S+)$", lock, re.M)
    if not bundler or not m or m.group(1) != bundler:
        got = m.group(1) if m else "nothing"
        out.append(f"Gemfile.lock is BUNDLED WITH {got}, toolchain-pins.env pins BUNDLER_VERSION={bundler or 'nothing'}")
    # Bundler 4 writes its own version and sha256 into CHECKSUMS.
    want = f"bundler ({bundler}) sha256={pins.get('BUNDLER_GEM_SHA256', '')}"
    got_sums = re.findall(r"^  (bundler \(.*)$", lock, re.M)
    if got_sums != [want]:
        out.append(f"Gemfile.lock CHECKSUMS has {got_sums or 'no bundler line'}, toolchain-pins.env pins '{want}'")
    return out


def check_wrangler(root: Path, pins: dict[str, str]) -> list[str]:
    out: list[str] = []
    version = pins.get("WRANGLER_VERSION", "")
    if not version:
        return ["toolchain-pins.env has no WRANGLER_VERSION"]
    url = f"https://registry.npmjs.org/wrangler/-/wrangler-{version}.tgz"
    pkg = json.loads((root / "scripts/wrangler/package.json").read_text(encoding="utf-8"))
    lock = json.loads((root / "scripts/wrangler/package-lock.json").read_text(encoding="utf-8"))
    if (pkg.get("dependencies") or {}).get("wrangler") != version:
        out.append(f"scripts/wrangler/package.json does not pin wrangler {version}")
    pkgs = lock.get("packages") or {}
    if ((pkgs.get("") or {}).get("dependencies") or {}).get("wrangler") != version:
        out.append(f"package-lock.json root does not pin wrangler {version}")
    entry = pkgs.get("node_modules/wrangler") or {}
    if entry.get("version") != version or entry.get("resolved") != url:
        out.append(f"package-lock.json does not lock wrangler {version} from {url}")
    return out


def check_vscode_publish(root: Path, pins: dict[str, str]) -> list[str]:
    out: list[str] = []
    d = root / "scripts/vscode-publish"
    pkg = json.loads((d / "package.json").read_text(encoding="utf-8"))
    lock = json.loads((d / "package-lock.json").read_text(encoding="utf-8"))
    pkgs = lock.get("packages") or {}
    for name, key, tarball in (("@vscode/vsce", "VSCE_VERSION", "@vscode/vsce/-/vsce"), ("ovsx", "OVSX_VERSION", "ovsx/-/ovsx")):
        version = pins.get(key, "")
        if not version:
            out.append(f"toolchain-pins.env has no {key}")
            continue
        url = f"https://registry.npmjs.org/{tarball}-{version}.tgz"
        if (pkg.get("dependencies") or {}).get(name) != version:
            out.append(f"scripts/vscode-publish/package.json does not pin {name} {version}")
        if ((pkgs.get("") or {}).get("dependencies") or {}).get(name) != version:
            out.append(f"scripts/vscode-publish/package-lock.json root does not pin {name} {version}")
        entry = pkgs.get(f"node_modules/{name}") or {}
        if entry.get("version") != version or entry.get("resolved") != url:
            out.append(f"scripts/vscode-publish/package-lock.json does not lock {name} {version} from {url}")
    for k, p in pkgs.items():
        if k and (p.get("link") or not str(p.get("resolved", "")).startswith("https://registry.npmjs.org/")
                  or not str(p.get("integrity", "")).startswith("sha512-")):
            out.append(f"scripts/vscode-publish/package-lock.json entry {k} is not a registry tarball with a sha512 integrity")
    return out


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--root", default=str(Path(__file__).resolve().parent.parent))
    root = Path(ap.parse_args().root)
    try:
        pins = read_pins(root / "toolchain-pins.env")
        findings = check_fastlane(root, pins) + check_wrangler(root, pins) + check_vscode_publish(root, pins)
    except (OSError, ValueError) as exc:
        print(f"check_toolchain_lockfiles: {exc}", file=sys.stderr)
        return 2
    for f in findings:
        print(f"::error::{f}")
    return 1 if findings else 0


if __name__ == "__main__":
    sys.exit(main())
