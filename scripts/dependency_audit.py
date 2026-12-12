#!/usr/bin/env python3
"""Run the dependency auditors a project's lockfiles call for, apply one
severity threshold to all of them, and write one SARIF report.

Each auditor runs on copies of the lockfiles in a directory under --work,
never in the project, so nothing the project ships (setup.py, Composer
plugins and scripts, .cargo/config.toml, .npmrc, packageManager) runs or
steers the tool.

    python3 scripts/dependency_audit.py --dir . --severity high \\
        --auditors auto --pins toolchain-pins.env --work "$RUNNER_TEMP/x" \\
        --sarif dependency-audit.sarif

Auditors and the files that select them (`--auditors auto`):

  npm       package-lock.json or npm-shrinkwrap.json  npm audit --package-lock-only
  pnpm      pnpm-lock.yaml                            pnpm (PNPM_VERSION, PNPM_SHA512) via corepack
  pip       requirements.txt                          pip-audit --no-deps (PIP_AUDIT_VERSION)
  cargo     Cargo.lock                                cargo-audit (CARGO_AUDIT_VERSION)
  composer  composer.lock                             composer audit --locked
  bundler   Gemfile.lock                              bundle-audit (BUNDLER_AUDIT_VERSION)

Each auditor's JSON is read for a severity: npm, pnpm and composer report
one; bundle-audit reports a criticality or a CVSS score; cargo-audit reports
a CVSS vector, scored here when it is v3. pip-audit reports none, and neither
does an advisory without a score or with a v4 vector, or a requirement
pip-audit skips: those are `unknown`,
which fails the run unless --fail-on-unknown false. A finding at or above
--severity fails the run. The SARIF report holds the findings that fail the
run, one result each, located at the lockfile.

EXIT_CODES:
  0  no finding at or above the threshold
  1  at least one finding at or above the threshold
  2  bad arguments, no lockfile, or an auditor that did not run or whose
     output could not be read, or a report that could not be written
"""
from __future__ import annotations

import argparse
import hashlib
import http.client
import json
import math
import os
import re
import shutil
import ssl
import subprocess
import sys
from dataclasses import dataclass
from pathlib import Path

RANKS = {"low": 1, "moderate": 2, "high": 3, "critical": 4}
ALIASES = {"medium": "moderate", "info": "low", "informational": "low", "none": "low"}
# SARIF `security-severity`, which code scanning maps back to its own
# low/medium/high/critical bands.
SECURITY_SEVERITY = {"low": "2.0", "moderate": "5.5", "high": "8.0", "critical": "9.5", "unknown": "8.0"}
LEVEL = {"low": "note", "moderate": "warning", "high": "error", "critical": "error", "unknown": "error"}

AUDITORS = ("npm", "pnpm", "pip", "cargo", "composer", "bundler")
LOCKFILES = {
    "npm": ("package-lock.json", "npm-shrinkwrap.json"),
    "pnpm": ("pnpm-lock.yaml",),
    # A requirements file only: auditing pyproject.toml means building the
    # project, which runs its code.
    "pip": ("requirements.txt",),
    "cargo": ("Cargo.lock",),
    "composer": ("composer.lock",),
    "bundler": ("Gemfile.lock",),
}


class AuditError(Exception):
    """An auditor did not run, or said something this cannot read."""


@dataclass(frozen=True)
class Finding:
    tool: str
    package: str
    version: str
    advisory: str
    title: str
    url: str
    severity: str  # a key of RANKS, or "unknown"


def normalise(value) -> str:
    """An auditor's severity word as one of RANKS, or "unknown"."""
    if not isinstance(value, str):
        return "unknown"
    word = value.strip().lower()
    word = ALIASES.get(word, word)
    return word if word in RANKS else "unknown"


def from_score(score) -> str:
    """A CVSS base score as a severity band."""
    if isinstance(score, bool) or not isinstance(score, (int, float)):
        return "unknown"
    if score >= 9.0:
        return "critical"
    if score >= 7.0:
        return "high"
    if score >= 4.0:
        return "moderate"
    if score > 0:
        return "low"
    return "unknown"


def _roundup(value: float) -> float:
    """CVSS v3.1 Roundup: the smallest one-decimal number >= value."""
    i = round(value * 100000)
    if i % 10000 == 0:
        return i / 100000.0
    return (math.floor(i / 10000) + 1) / 10.0


_V3 = {
    "AV": {"N": 0.85, "A": 0.62, "L": 0.55, "P": 0.2},
    "AC": {"L": 0.77, "H": 0.44},
    "UI": {"N": 0.85, "R": 0.62},
    "C": {"H": 0.56, "L": 0.22, "N": 0.0},
    "I": {"H": 0.56, "L": 0.22, "N": 0.0},
    "A": {"H": 0.56, "L": 0.22, "N": 0.0},
}


def cvss3_score(vector) -> float | None:
    """The base score of a CVSS:3.0 or CVSS:3.1 vector, else None."""
    if not isinstance(vector, str) or not re.match(r"^CVSS:3\.[01]/", vector):
        return None
    try:
        m = dict(part.split(":", 1) for part in vector.split("/")[1:])
        scope = m["S"]
        if scope not in ("U", "C"):
            return None
        pr = {"N": 0.85, "L": 0.68 if scope == "C" else 0.62, "H": 0.5 if scope == "C" else 0.27}[m["PR"]]
        av, ac, ui = _V3["AV"][m["AV"]], _V3["AC"][m["AC"]], _V3["UI"][m["UI"]]
        c, i, a = _V3["C"][m["C"]], _V3["I"][m["I"]], _V3["A"][m["A"]]
    except (KeyError, ValueError):
        return None
    iss = 1 - (1 - c) * (1 - i) * (1 - a)
    if scope == "U":
        impact = 6.42 * iss
    else:
        impact = 7.52 * (iss - 0.029) - 3.25 * (iss - 0.02) ** 15
    exploit = 8.22 * av * ac * pr * ui
    if impact <= 0:
        return 0.0
    if scope == "U":
        return _roundup(min(impact + exploit, 10))
    return _roundup(min(1.08 * (impact + exploit), 10))


def _load(raw: str, tool: str):
    try:
        return json.loads(raw)
    except (TypeError, ValueError) as exc:
        raise AuditError(f"{tool}: the output is not JSON ({exc})") from None


def parse_npm(raw: str) -> list[Finding]:
    data = _load(raw, "npm")
    if not isinstance(data, dict) or "error" in data or not isinstance(data.get("vulnerabilities"), dict):
        raise AuditError(f"npm: no audit report in the output: {raw[:300]!r}")
    out = []
    for name, vuln in data["vulnerabilities"].items():
        # A package listed only because it depends on a vulnerable one names
        # that package in `via`; the advisory is reported under that package.
        for via in vuln.get("via") or []:
            if isinstance(via, dict):
                url = via.get("url") or ""
                ident = url.rsplit("/", 1)[-1] if "/advisories/GHSA-" in url else str(via.get("source") or name)
                out.append(Finding("npm", via.get("name") or name, str(via.get("range") or vuln.get("range") or ""),
                                   ident, via.get("title") or "",
                                   via.get("url") or "", normalise(via.get("severity"))))
    return out


def parse_pnpm(raw: str) -> list[Finding]:
    data = _load(raw, "pnpm")
    if not isinstance(data, dict) or "error" in data or "advisories" not in data:
        raise AuditError(f"pnpm: no audit report in the output: {raw[:300]!r}")
    out = []
    for adv in (data["advisories"] or {}).values():
        versions = sorted({f.get("version", "") for f in adv.get("findings") or [] if isinstance(f, dict)})
        out.append(Finding("pnpm", adv.get("module_name") or "", ", ".join(versions),
                           adv.get("github_advisory_id") or str(adv.get("id") or ""), adv.get("title") or "",
                           adv.get("url") or "", normalise(adv.get("severity"))))
    return out


def parse_pip(raw: str) -> list[Finding]:
    data = _load(raw, "pip")
    deps = data.get("dependencies") if isinstance(data, dict) else data
    if not isinstance(deps, list):
        raise AuditError(f"pip: no audit report in the output: {raw[:300]!r}")
    out = []
    for dep in deps:
        if dep.get("skip_reason"):
            # Not audited (a URL or -e line, or not on PyPI): unknown, not clean.
            out.append(Finding("pip", dep.get("name") or "", dep.get("version") or "", "not-audited",
                               str(dep["skip_reason"])[:200], "", "unknown"))
            continue
        for vuln in dep.get("vulns") or []:
            aliases = [a for a in vuln.get("aliases") or [] if a.startswith("GHSA-")]
            url = f"https://github.com/advisories/{aliases[0]}" if aliases else f"https://osv.dev/vulnerability/{vuln.get('id', '')}"
            # pip-audit reports no severity.
            out.append(Finding("pip", dep.get("name") or "", dep.get("version") or "", vuln.get("id") or "",
                               (vuln.get("description") or "").split("\n", 1)[0][:200], url, "unknown"))
    return out


def parse_cargo(raw: str) -> list[Finding]:
    data = _load(raw, "cargo")
    vulns = data.get("vulnerabilities") if isinstance(data, dict) else None
    if not isinstance(vulns, dict) or not isinstance(vulns.get("list"), list):
        raise AuditError(f"cargo: no audit report in the output: {raw[:300]!r}")
    out = []
    for item in vulns["list"]:
        adv = item.get("advisory") or {}
        pkg = item.get("package") or {}
        severity = from_score(cvss3_score(adv.get("cvss")))
        out.append(Finding("cargo", pkg.get("name") or adv.get("package") or "", pkg.get("version") or "",
                           adv.get("id") or "", adv.get("title") or "",
                           adv.get("url") or f"https://rustsec.org/advisories/{adv.get('id', '')}", severity))
    return out


def parse_composer(raw: str) -> list[Finding]:
    data = _load(raw, "composer")
    if not isinstance(data, dict) or "advisories" not in data:
        raise AuditError(f"composer: no audit report in the output: {raw[:300]!r}")
    advisories = data["advisories"]
    # PHP encodes an empty map as [].
    if isinstance(advisories, list):
        if advisories:
            raise AuditError("composer: advisories is a non-empty list, not a map of packages")
        advisories = {}
    out = []
    for name, items in advisories.items():
        # A package with one advisory can arrive as a map keyed by index.
        for adv in items.values() if isinstance(items, dict) else items:
            out.append(Finding("composer", adv.get("packageName") or name, "", adv.get("advisoryId") or adv.get("cve") or "",
                               adv.get("title") or "", adv.get("link") or "", normalise(adv.get("severity"))))
    return out


def parse_bundler(raw: str) -> list[Finding]:
    data = _load(raw, "bundler")
    if not isinstance(data, dict) or not isinstance(data.get("results"), list):
        raise AuditError(f"bundler: no audit report in the output: {raw[:300]!r}")
    out = []
    for res in data["results"]:
        gem = res.get("gem") or {}
        if res.get("type") == "insecure_source":
            src = res.get("source") or ""
            out.append(Finding("bundler", src, "", "insecure-source", f"Gem source over plain HTTP or git: {src}", "", "high"))
            continue
        adv = res.get("advisory") or {}
        severity = normalise(adv.get("criticality"))
        if severity == "unknown":
            severity = from_score(adv.get("cvss_v3"))
        if severity == "unknown":
            severity = from_score(adv.get("cvss_v2"))
        ident = adv.get("ghsa") and f"GHSA-{adv['ghsa']}" or adv.get("cve") and f"CVE-{adv['cve']}" or adv.get("id") or ""
        out.append(Finding("bundler", gem.get("name") or "", gem.get("version") or "", ident,
                           adv.get("title") or "", adv.get("url") or "", severity))
    return out


PARSERS = {
    "npm": parse_npm, "pnpm": parse_pnpm, "pip": parse_pip,
    "cargo": parse_cargo, "composer": parse_composer, "bundler": parse_bundler,
}


def lockfile(tool: str, directory: Path) -> str | None:
    for name in LOCKFILES[tool]:
        if (directory / name).is_file():
            return name
    return None


def select(auditors: str, directory: Path) -> list[str]:
    """The auditors to run. `auto` is every one with a lockfile; a named one
    without its lockfile is an error, not a skip."""
    spec = auditors.strip().lower()
    if spec in ("", "auto"):
        chosen = [t for t in AUDITORS if lockfile(t, directory)]
        if not chosen:
            raise AuditError(f"auditors is auto and {directory} has none of the lockfiles the auditors read, so nothing was audited")
        return chosen
    chosen = []
    for name in (n.strip() for n in spec.split(",")):
        if name not in AUDITORS:
            raise AuditError(f"unknown auditor '{name}'; one of {', '.join(AUDITORS)} or auto")
        if not lockfile(name, directory):
            raise AuditError(f"auditor {name} needs one of {', '.join(LOCKFILES[name])} in {directory}")
        if name not in chosen:
            chosen.append(name)
    return chosen


def counts(finding: Finding, threshold: str, fail_on_unknown: bool) -> bool:
    if finding.severity == "unknown":
        return fail_on_unknown
    return RANKS[finding.severity] >= RANKS[threshold]


def sarif(findings: list[Finding], locations: dict[str, str]) -> dict:
    rules, results = {}, []
    for f in findings:
        rule_id = f"{f.tool}/{f.advisory or f.package}"
        if rule_id not in rules:
            rule = {
                "id": rule_id,
                "shortDescription": {"text": (f.title or f.advisory or f.package)[:200]},
                "properties": {"security-severity": SECURITY_SEVERITY[f.severity],
                               "tags": ["security", "dependency", f.tool]},
            }
            if f.url:
                rule["helpUri"] = f.url
            rules[rule_id] = rule
        text = f"{f.package} {f.version}".strip() + f": {f.advisory} ({f.severity})"
        if f.title:
            text += f". {f.title}"
        results.append({
            "ruleId": rule_id,
            "level": LEVEL[f.severity],
            "message": {"text": text},
            "locations": [{"physicalLocation": {"artifactLocation": {"uri": locations[f.tool]}}}],
        })
    return {
        "$schema": "https://json.schemastore.org/sarif-2.1.0.json",
        "version": "2.1.0",
        "runs": [{
            "tool": {"driver": {"name": "ci-helpers dependency-audit",
                                "informationUri": "https://github.com/nikolareljin/ci-helpers",
                                "rules": list(rules.values())}},
            "results": results,
        }],
    }


def read_pins(path: Path) -> dict[str, str]:
    pins = {}
    for line in path.read_text().splitlines():
        m = re.match(r"^([A-Z0-9_]+)=(.*)$", line)
        if m:
            pins[m.group(1)] = m.group(2).strip()
    return pins


def pin(pins: dict[str, str], key: str, pattern: str = r"^[0-9]+\.[0-9]+\.[0-9]+$") -> str:
    value = pins.get(key, "")
    if not re.match(pattern, value):
        raise AuditError(f"{key} in toolchain-pins.env is '{value}', not the expected form")
    return value


# The programs this script starts, each a fixed argv[0] and never a shell:
# the runner's package managers, and the two auditors installed under --work
# (found through the PATH of the env they are given).
_SPAWN = {
    "npm": lambda args, **kw: subprocess.run(["npm", *args], **kw),
    "corepack": lambda args, **kw: subprocess.run(["corepack", *args], **kw),
    "pipx": lambda args, **kw: subprocess.run(["pipx", *args], **kw),
    "cargo": lambda args, **kw: subprocess.run(["cargo", *args], **kw),
    "cargo-audit": lambda args, **kw: subprocess.run(["cargo-audit", *args], **kw),
    "composer": lambda args, **kw: subprocess.run(["composer", *args], **kw),
    "gem": lambda args, **kw: subprocess.run(["gem", *args], **kw),
    "bundle-audit": lambda args, **kw: subprocess.run(["bundle-audit", *args], **kw),
}


# What an auditor may see of this step's environment. Nothing named GITHUB_*,
# ACTIONS_* or RUNNER_*, and no token: an auditor gets no way to write the
# step's outputs, environment or summary, and no credential.
ENV_ALLOW = ("PATH", "HOME", "LANG", "LC_ALL", "TMPDIR", "TMP", "TEMP", "USER",
             "RUSTUP_HOME", "HTTPS_PROXY", "HTTP_PROXY", "NO_PROXY", "https_proxy", "http_proxy", "no_proxy",
             "SSL_CERT_FILE", "SSL_CERT_DIR")


def tool_env(**extra: str) -> dict[str, str]:
    env = {k: os.environ[k] for k in ENV_ALLOW if k in os.environ}
    env.setdefault("PATH", os.defpath)
    env.update(extra)
    return env


def _exec(cmd: list[str], cwd: Path, env: dict | None = None, ok=(0,)) -> str:
    """Run a command; return stdout. A program outside _SPAWN, a missing
    one, or an exit code outside `ok` is an AuditError, with the tail of
    stderr."""
    program, args = cmd[0], [str(a) for a in cmd[1:]]
    if program not in _SPAWN:
        raise AuditError(f"{program} is not a program this script runs")
    if env is None:
        env = tool_env()
    if shutil.which(program, path=env.get("PATH")) is None:
        raise AuditError(f"{program} is not on PATH")
    proc = _SPAWN[program](args, cwd=cwd, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                           text=True, shell=False, check=False)
    if proc.returncode not in ok:
        raise AuditError(f"{' '.join(cmd[:3])} exited {proc.returncode}: {proc.stderr.strip()[-600:]}")
    return proc.stdout


def _fetch_gem(name: str, version: str, sha256: str, dest: Path) -> Path:
    """One .gem from rubygems.org, checked against its pinned sha256. The
    host is fixed and a redirect is refused."""
    if not re.match(r"^[a-z][a-z0-9_-]*$", name) or not re.match(r"^[0-9]+\.[0-9]+\.[0-9]+$", version):
        raise AuditError(f"refusing gem name '{name}' or version '{version}'")
    conn = http.client.HTTPSConnection("rubygems.org", 443, timeout=60, context=ssl.create_default_context())
    try:
        conn.request("GET", f"/downloads/{name}-{version}.gem", headers={"User-Agent": "ci-helpers-dependency-audit"})
        resp = conn.getresponse()
        if resp.status != 200:
            raise AuditError(f"rubygems.org answered {resp.status} for {name}-{version}.gem")
        data = resp.read(50 * 1024 * 1024 + 1)
    finally:
        conn.close()
    if len(data) > 50 * 1024 * 1024:
        raise AuditError(f"{name}-{version}.gem is over 50 MB")
    got = hashlib.sha256(data).hexdigest()
    if got != sha256:
        raise AuditError(f"{name}-{version}.gem has sha256 {got}, not the pinned {sha256}")
    path = dest / f"{name}-{version}.gem"
    path.write_bytes(data)
    return path


# A requirements line this accepts, after pip's line joining and comment
# stripping: a name, extras, one or more version specifiers, environment
# markers, and `--hash=algo:hex` tokens. Anything else (an option, a URL, a
# path, a quote outside a marker value, a backslash) fails the run: pip
# splits a line shell-style, so a quoted "-r" is an option to pip.
_REQ_SPEC = r"(===|==|~=|!=|<=|>=|<|>)\s*[A-Za-z0-9.*+!_]+"
_REQ_NAME = r"[A-Za-z0-9]([A-Za-z0-9._-]*[A-Za-z0-9])?"
# No two adjacent whitespace runs: each `\s` run is followed by a fixed
# token, so a long run of spaces fails in linear time, not quadratic.
_REQ_MARKER_ATOM = (r"(\(\s*)*[a-z_.]+\s*(===|==|!=|<=|>=|~=|<|>|not\s+in|in)\s*"
                    r"(\"[A-Za-z0-9._+*]*\"|'[A-Za-z0-9._+*]*')(\s*\))*")
REQUIREMENT_LINE = re.compile(
    rf"^{_REQ_NAME}"
    rf"(\s*\[\s*{_REQ_NAME}(\s*,\s*{_REQ_NAME})*\s*\])?"
    rf"\s*{_REQ_SPEC}(\s*,\s*{_REQ_SPEC})*"
    rf"(\s*;\s*{_REQ_MARKER_ATOM}(\s+(and|or)\s+{_REQ_MARKER_ATOM})*)?"
    r"(\s+--hash=[a-z0-9]+:[0-9a-f]+)*$", re.ASCII)
# pip's COMMENT_RE is `(^|\s+)#.*$`. Searched with re.sub, its `\s+` retries
# every suffix of a space run, which is quadratic; a lookbehind finds the
# same `#`, and the whitespace before it goes with the final strip().
_PIP_COMMENT = re.compile(r"\s*#")
_PIP_COMMENT_TAIL = re.compile(r"(?<!\S)#.*$")


def requirement_lines(text: str) -> list[str]:
    """requirements.txt as pip reads it: a line ending in a backslash joins
    the next, unless it is a comment line, and comments are then stripped
    (pip's req_file.join_lines and ignore_comments)."""
    out, pending = [], []
    for line in text.splitlines():
        comment = _PIP_COMMENT.match(line) is not None
        if not line.endswith("\\") or comment:
            if comment:
                line = " " + line
            if pending:
                pending.append(line)
                out.append("".join(pending))
                pending = []
            else:
                out.append(line)
        else:
            pending.append(line[:-1])
    if pending:
        out.append("".join(pending))
    return [_PIP_COMMENT_TAIL.sub("", line).strip() for line in out]


def check_requirements(text: str) -> None:
    """Refuse a requirements.txt with any line but a pinned requirement.
    The copy holds this file alone, so a nested `-r` would read as empty and
    pass, and an option could point pip-audit elsewhere."""
    for line in requirement_lines(text):
        if line and not REQUIREMENT_LINE.match(line):
            raise AuditError(f"pip: requirements.txt has a line that is not a pinned requirement ({line[:80]}); "
                             "only a versioned requirement, markers and --hash are read, so list the pins in "
                             "requirements.txt itself")


def stage(tool: str, directory: Path, work: Path) -> Path:
    """Copy the files `tool` reads into a fresh directory under `work` and
    return it. Every auditor runs there, never in the project: a setup.py,
    a Composer plugin or script, a .cargo/config.toml, a .npmrc or a
    packageManager field in the project then has nothing to act on."""
    dest = work / f"stage-{tool}"
    if dest.exists():
        shutil.rmtree(dest)
    dest.mkdir(parents=True)
    names = {"npm": ("package.json", "package-lock.json", "npm-shrinkwrap.json"),
             # Not pnpm-workspace.yaml: it can carry settings (hooks, registry).
             "pnpm": ("package.json", "pnpm-lock.yaml"),
             "pip": ("requirements.txt",),
             "cargo": ("Cargo.lock",),
             "composer": ("composer.json", "composer.lock"),
             "bundler": ("Gemfile.lock",)}[tool]
    for name in names:
        src = directory / name
        if src.is_file() and not src.is_symlink():
            shutil.copyfile(src, dest / name)
    if tool == "pip" and (dest / "requirements.txt").is_file():
        try:
            # pip drops a UTF-8 byte order mark before parsing.
            text = (dest / "requirements.txt").read_bytes().decode("utf-8-sig")
        except UnicodeDecodeError as exc:
            raise AuditError(f"pip: requirements.txt is not UTF-8 ({exc})") from None
        check_requirements(text)
    if tool in ("npm", "pnpm") and (dest / "package.json").is_file():
        # Only what an audit needs: no packageManager, scripts or config.
        try:
            pkg = json.loads((dest / "package.json").read_text())
        except ValueError as exc:
            raise AuditError(f"{tool}: package.json is not JSON ({exc})") from None
        keep = {k: pkg[k] for k in ("name", "version", "private", "dependencies", "devDependencies",
                                     "optionalDependencies", "peerDependencies", "workspaces") if k in pkg}
        (dest / "package.json").write_text(json.dumps(keep, indent=2) + "\n")
    if tool == "composer" and (dest / "composer.json").is_file():
        # No repositories, config, scripts or plugins: advisories come from
        # packagist.org, and nothing in the file reaches the tool.
        try:
            spec = json.loads((dest / "composer.json").read_text())
        except ValueError as exc:
            raise AuditError(f"composer: composer.json is not JSON ({exc})") from None
        keep = {k: spec[k] for k in ("name", "require", "require-dev") if k in spec}
        (dest / "composer.json").write_text(json.dumps(keep, indent=2) + "\n")
    return dest


def run_auditor(tool: str, directory: Path, pins: dict[str, str], work: Path) -> str:
    """Run one auditor on copies of the project's lockfiles, from a directory
    under `work`, and return its JSON output. Every auditor exits non-zero
    when it finds something, so the exit code is not the verdict; the JSON
    is."""
    lock = lockfile(tool, directory)
    cwd = stage(tool, directory, work)
    if tool == "npm":
        env = tool_env(NPM_CONFIG_USERCONFIG=str(work / "npmrc"), NPM_CONFIG_IGNORE_SCRIPTS="true")
        return _exec(["npm", "audit", "--json", "--package-lock-only"], cwd, env=env, ok=(0, 1))
    if tool == "pnpm":
        version = pin(pins, "PNPM_VERSION")
        sha512 = pin(pins, "PNPM_SHA512", r"^[0-9a-f]{128}$")
        # A fresh COREPACK_HOME, so the download is checked against the
        # pinned sha512 rather than taken from a cache.
        env = tool_env(COREPACK_HOME=str(work / "corepack"), COREPACK_ENABLE_DOWNLOAD_PROMPT="0",
                   COREPACK_ENABLE_AUTO_PIN="0", COREPACK_ENABLE_STRICT="0",
                   NPM_CONFIG_USERCONFIG=str(work / "npmrc"), NPM_CONFIG_IGNORE_PNPMFILE="true",
                   NPM_CONFIG_REGISTRY="https://registry.npmjs.org/")
        return _exec(["corepack", f"pnpm@{version}+sha512.{sha512}", "audit", "--json",
                      # `pnpm audit` refuses --ignore-pnpmfile; this is the same setting.
                      "--config.ignore-pnpmfile=true"],
                     cwd, env=env, ok=(0, 1))
    if tool == "pip":
        version = pin(pins, "PIP_AUDIT_VERSION")
        # The requirements file only, every line pinned, nothing installed or
        # built: --no-deps with --disable-pip reads the pins as written.
        return _exec(["pipx", "run", "--spec", f"pip-audit=={version}", "pip-audit", "--progress-spinner", "off",
                      "--no-deps", "--disable-pip", "-f", "json", "-r", "requirements.txt"], cwd, env=tool_env(),
                     ok=(0, 1))
    if tool == "cargo":
        version = pin(pins, "CARGO_AUDIT_VERSION")
        root = work / "cargo-audit"
        binary = root / "bin" / "cargo-audit"
        env = tool_env(CARGO_HOME=str(work / "cargo-home"), CARGO_TARGET_DIR=str(work / "cargo-target"))
        if not binary.exists():
            _exec(["cargo", "install", "cargo-audit", "--version", f"={version}", "--locked", "--root", str(root)],
                  cwd, env=env)
        env["PATH"] = f"{binary.parent}{os.pathsep}{os.environ.get('PATH', os.defpath)}"
        return _exec(["cargo-audit", "audit", "--json", "--file", "Cargo.lock"], cwd, env=env, ok=(0, 1))
    if tool == "composer":
        # With no locked package composer prints a sentence, not JSON.
        try:
            locked = json.loads((cwd / "composer.lock").read_text())
        except ValueError as exc:
            raise AuditError(f"composer: composer.lock is not JSON ({exc})") from None
        if not (locked.get("packages") or locked.get("packages-dev")):
            return '{"advisories": []}'
        env = tool_env(COMPOSER_HOME=str(work / "composer-home"), COMPOSER_ALLOW_SUPERUSER="0")
        # Exit 1: advisories; 2: abandoned packages; 3: both.
        return _exec(["composer", "audit", "--locked", "--no-plugins", "--no-scripts", "--format=json",
                      "--no-interaction"], cwd, env=env, ok=(0, 1, 2, 3))
    if tool == "bundler":
        version = pin(pins, "BUNDLER_AUDIT_VERSION")
        gems = work / "gems"
        env = tool_env(GEM_HOME=str(gems), GEM_PATH=str(gems),
                   PATH=f"{gems / 'bin'}{os.pathsep}{os.environ.get('PATH', os.defpath)}")
        if not (gems / "bin" / "bundle-audit").exists():
            dl = work / "gem-downloads"
            dl.mkdir(parents=True, exist_ok=True)
            thor = _fetch_gem("thor", pin(pins, "THOR_VERSION"), pin(pins, "THOR_GEM_SHA256", r"^[0-9a-f]{64}$"), dl)
            audit = _fetch_gem("bundler-audit", version, pin(pins, "BUNDLER_AUDIT_GEM_SHA256", r"^[0-9a-f]{64}$"), dl)
            _exec(["gem", "install", "--local", "--ignore-dependencies", "--no-document",
                   "--install-dir", str(gems), "--bindir", str(gems / "bin"), str(thor), str(audit)], work, env=env)
        # --update clones the advisory database into --database when it is
        # missing; its progress goes to stdout, so the report goes to a file.
        report = work / "bundle-audit.json"
        report.unlink(missing_ok=True)
        _exec(["bundle-audit", "check", "--update", "--database", str(work / "ruby-advisory-db"),
               "--format", "json", "--output", str(report), "."], cwd, env=env, ok=(0, 1))
        return report.read_text()
    raise AuditError(f"unknown auditor {tool}")


def summary(findings: list[Finding], failing: list[Finding], ran: list[str], threshold: str) -> str:
    lines = [f"### Dependency audit (threshold: {threshold})", "",
             f"Auditors: {', '.join(ran)}. Findings: {len(findings)}, at or above the threshold: {len(failing)}.", ""]
    if failing:
        lines += ["| Auditor | Package | Advisory | Severity |", "|---|---|---|---|"]
        for f in failing[:100]:
            cell = lambda s: str(s).replace("|", "\\|").replace("\n", " ")  # noqa: E731
            lines.append(f"| {f.tool} | {cell(f.package)} {cell(f.version)} | {cell(f.advisory)} | {f.severity} |")
    return "\n".join(lines) + "\n"


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n", 1)[0])
    ap.add_argument("--dir", default=".")
    ap.add_argument("--severity", default="high")
    ap.add_argument("--auditors", default="auto")
    ap.add_argument("--fail-on-unknown", default="true", choices=("true", "false"))
    ap.add_argument("--pins", required=True)
    ap.add_argument("--work", required=True)
    ap.add_argument("--sarif", default="")
    ap.add_argument("--sarif-prefix", default=None,
                    help="path of --dir relative to the repository root, for SARIF locations (default: --dir)")
    args = ap.parse_args(argv)

    threshold = args.severity.strip().lower()
    # `medium` only: `none` or `info` as a threshold must not read as `low`.
    threshold = "moderate" if threshold == "medium" else threshold
    if threshold not in RANKS:
        print(f"::error::severity '{args.severity}' is not one of {', '.join(RANKS)}", file=sys.stderr)
        return 2
    directory = Path(args.dir)
    if not directory.is_dir():
        print(f"::error::{directory} is not a directory", file=sys.stderr)
        return 2
    work = Path(args.work)
    work.mkdir(parents=True, exist_ok=True)
    prefix = args.sarif_prefix if args.sarif_prefix is not None else args.dir

    # A report left from an earlier step must not stand in for this run's.
    if args.sarif:
        try:
            Path(args.sarif).unlink(missing_ok=True)
        except OSError as exc:
            print(f"::error::cannot remove {args.sarif} before the audit ({exc})", file=sys.stderr)
            return 2

    findings: list[Finding] = []
    locations: dict[str, str] = {}
    try:
        pins = read_pins(Path(args.pins))
        ran = select(args.auditors, directory)
        for tool in ran:
            print(f"== {tool}: {lockfile(tool, directory)}", flush=True)
            findings += PARSERS[tool](run_auditor(tool, directory, pins, work))
            locations[tool] = os.path.normpath(os.path.join(prefix, lockfile(tool, directory))).replace(os.sep, "/")
    except (AuditError, OSError) as exc:
        print(f"::error::{exc}", file=sys.stderr)
        return 2

    failing = [f for f in findings if counts(f, threshold, args.fail_on_unknown == "true")]
    for f in failing:
        print(f"::error::{f.tool}: {f.package} {f.version} {f.advisory} ({f.severity}) {f.title}".replace("\n", " "))
    text = summary(findings, failing, ran, threshold)
    print(text)
    # A report that cannot be written is exit 2, not a traceback that reads
    # as exit 1 (a finding) or, on a clean audit, hides the failure.
    try:
        step_summary = os.environ.get("GITHUB_STEP_SUMMARY")
        if step_summary:
            with Path(step_summary).open("a", encoding="utf-8") as fh:
                fh.write(text)
        if args.sarif:
            Path(args.sarif).write_text(json.dumps(sarif(failing, locations), indent=2) + "\n")
            # The workflow publishes the report only on this line, never
            # because a file of that name exists.
            output = os.environ.get("GITHUB_OUTPUT")
            if output:
                with Path(output).open("a", encoding="utf-8") as fh:
                    fh.write("sarif_written=true\n")
    except OSError as exc:
        print(f"::error::cannot write the report ({exc})", file=sys.stderr)
        return 2
    return 1 if failing else 0


if __name__ == "__main__":
    sys.exit(main())
