#!/usr/bin/env python3
"""Check that the toolchain lockfiles match toolchain-pins.env and advisory floors.

    python3 scripts/check_toolchain_lockfiles.py              # this repository
    python3 scripts/check_toolchain_lockfiles.py --root DIR   # a tree elsewhere

scripts/install_fastlane.sh and scripts/setup_wrangler.sh refuse a mismatch,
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
  publication-check
            .github/actions/publication-check/package-lock.json locks no
            glob below 14.0.6 and no minimatch from 7.4.0 below 11.0.8
            (GHSA advisories fixed in those releases), by real package name
            so an npm alias counts; a prerelease sorts below its release. An
            entry with no version (a linked package) exits 2, as does a
            malformed lockfile: "packages" or an entry not an object, a
            non-string name or version, nesting too deep to parse. The action runs
            `npm ci` on this lockfile in every caller job.

EXIT_CODES:
  0  everything matches
  1  at least one mismatch
  2  a file is missing, cannot be read or is malformed, or a checked
     entry has no readable version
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


# Advisory range per package: (first affected, first fixed). A locked version
# in [affected, fixed) is refused. GHSA-qxr8-q827-836c, GHSA-c6wh-w8c3-cv3g
# (glob); GHSA-c859-jr93-m5j4, GHSA-hqmv-qgp3-jx75, GHSA-cf2h-pxjq-68xw
# (minimatch).
PUBLICATION_CHECK_ADVISORIES = {
    "glob": ("0.0.0", "14.0.6"),
    "minimatch": ("7.4.0", "11.0.8"),
}


def _ver(v: str) -> tuple[int, int, int, int]:
    """Semver key; a prerelease sorts below its release (11.0.8-rc.1 < 11.0.8)."""
    m = re.match(r"^(\d+)\.(\d+)\.(\d+)(-[0-9A-Za-z.-]+)?(\+[0-9A-Za-z.-]+)?$", v)
    if not m:
        raise ValueError(f"unreadable version {v!r}")
    return (int(m[1]), int(m[2]), int(m[3]), 0 if m[4] else 1)


def check_publication_check(root: Path) -> list[str]:
    out: list[str] = []
    rel = ".github/actions/publication-check/package-lock.json"
    lock = json.loads((root / rel).read_text(encoding="utf-8"))
    packages = lock.get("packages") if isinstance(lock, dict) else None
    if not isinstance(packages, dict):
        raise ValueError(f"{rel}: no \"packages\" object")
    for key, entry in sorted(packages.items()):
        if not isinstance(entry, dict):
            raise ValueError(f"{rel}: {key} is not an object")
        # An npm alias ("x": "npm:minimatch@...") keeps the real name in "name".
        name = entry.get("name") or key.rsplit("node_modules/", 1)[-1]
        if not isinstance(name, str):
            raise ValueError(f"{rel}: {key} has a non-string name {name!r}")
        if name not in PUBLICATION_CHECK_ADVISORIES:
            continue
        version = entry.get("version")
        if version is not None and not isinstance(version, str):
            raise ValueError(f"{rel}: {key} has a non-string version {version!r}")
        if not version:
            raise ValueError(f"{rel}: {key} has no version (a link or local path?);"
                             f" lock {name} from the registry")
        affected, fixed = PUBLICATION_CHECK_ADVISORIES[name]
        try:
            locked = _ver(version)
        except ValueError:
            raise ValueError(f"{rel}: {key} has unreadable version {version!r}") from None
        if _ver(affected) <= locked < _ver(fixed):
            out.append(f"{rel} locks {key} {version}, below {fixed}")
    return out


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--root", default=str(Path(__file__).resolve().parent.parent))
    root = Path(ap.parse_args().root)
    try:
        pins = read_pins(root / "toolchain-pins.env")
        findings = (check_fastlane(root, pins) + check_wrangler(root, pins)
                    + check_publication_check(root))
    except (OSError, ValueError, RecursionError) as exc:
        print(f"check_toolchain_lockfiles: {exc}", file=sys.stderr)
        return 2
    for f in findings:
        print(f"::error::{f}")
    return 1 if findings else 0


if __name__ == "__main__":
    sys.exit(main())
