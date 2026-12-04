"""Split foxguard findings of a pushed tip into new and already present.

USAGE: foxguard_push_compare.py --level <critical|high|medium|low>
       --tip <tip.json> [--base <base.json> ...] [--base-unscanned <list> ...]
       [--base-absent <list> ...] [--allow-unscanned] [--base-incomplete]
       foxguard_push_compare.py --names <list>
       foxguard_push_compare.py --config-baseline <config>
       foxguard_push_compare.py --config-rules <config> [--config-key <key>]

Reads foxguard JSON reports (`foxguard --format json`), each a file or a
directory of them. A tip finding is new
when its rule, file and whitespace-normalized snippet occur more often at the
tip than in every base report, so a finding that only moved lines is not new.
--base-unscanned names the files the --base before it skipped, as foxguard
printed them ("warning: skipping <file> (<reason>)"). --base-absent names
the files the --base before it does not have, one path per line. No base can
say what was already in a file that every base having it skipped (at least
one must have it), so a tip finding there at or above --level blocks and
names the reason; with --allow-unscanned (the operator reviewed the file) it
is a warning instead. A base that scanned the file still judges it, a file
no base has is new, and once the push lands it is compared as usual.
--base-incomplete says a base is not among the --base reports (its scan
failed, or it was left out): it skipped nothing, so --allow-unscanned turns
no finding into a warning.
Prints one tab-separated line per tip finding:
    BLOCK|WARN <severity> <file>:<line> <rule> <why> <description>
A file name is printed with each character that is not printable as \\xNN
or \\uNNNN, and a finding with no rule has "-" for <rule>.
--names reads the changed paths instead, one per line, and compares nothing:
foxguard takes no argument that is not UTF-8. Each path that is not UTF-8 is
printed, its other bytes as \\xNN.
--config-baseline prints scan.baseline of a foxguard config, a path relative
to the config's directory, or nothing: none set, one that leaves that
directory, or a config it cannot read. Without PyYAML only block-style YAML
is read; anything else exits 2.
--config-rules prints scan.rules the same way, except that an absolute path
is printed as it is, one that leaves the directory exits 5, and the
directory itself is ".". --config-key reads scan.sca_db or scan.sca_cache
instead. A value that is not a string exits 2: foxguard reads a number,
a boolean or a date as a path; so does a config, or a scan:, that is
not a mapping.

Exit codes: 0 nothing blocks; 3 a new finding at or above --level; 2 a report
    could not be read, or anything else went wrong (never read as a pass).
    With --names: 0 every path is UTF-8; 4 one is not; 2 the list could not
    be read. With --config-baseline: 0, or 2 the file could not be read.
    With --config-rules: as --config-baseline, or 5 the path leaves the
    config's directory.
"""

import argparse
import json
import os
import re
import sys
from collections import Counter
from pathlib import Path

RANK = {"low": 1, "medium": 2, "high": 3, "critical": 4}
ALLOW = "SCRIPT_HELPERS_FOXGUARD_ALLOW_UNSCANNED_BASE"
SKIPPED = re.compile(r"^warning: skipping (.+) \(([^()]*)\)$")


def load(path):
    # The reports the hook itself wrote into its own temporary directory: one
    # JSON file, or a directory of them (one per scanned file).
    path = Path(path)
    if path.is_dir():
        found = []
        for part in sorted(path.glob("*.json")):
            findings = load(part)
            # <n>.path: the real name of a file scanned from its own directory.
            real = part.with_suffix(".path")
            if real.exists():
                # newline="\n": a carriage return in a file name stays one.
                with real.open(encoding="utf-8", newline="\n") as handle:
                    name = handle.read().rstrip("\n")
                for finding in findings:
                    finding["file"] = name
            found.extend(findings)
        return found
    with path.open(encoding="utf-8") as handle:
        data = json.load(handle)
    findings = data.get("findings") if isinstance(data, dict) else None
    if not isinstance(findings, list):
        raise ValueError("no findings list")
    if not all(isinstance(f, dict) for f in findings):
        raise ValueError("a finding is not an object")
    return findings


def load_unscanned(path):
    # The <out>.skipped list sec_foxguard_scan wrote for a base: file -> reason.
    unscanned = {}
    # newline="\n": a carriage return in a file name must not start a line.
    with Path(path).open(encoding="utf-8", newline="\n") as handle:
        for line in handle:
            line = line.rstrip("\n")
            if not line:
                continue
            match = SKIPPED.match(line)
            if not match:
                raise ValueError(f"unexpected skip line: {line}")
            unscanned.setdefault(norm_file(match.group(1)), clean(match.group(2)))
    return unscanned


def load_absent(path):
    # The paths a base does not have, one per line, as the hook wrote them.
    # newline="\n": a carriage return in a file name must not start a line.
    with Path(path).open(encoding="utf-8", newline="\n") as handle:
        return {norm_file(line.rstrip("\n")) for line in handle if line.rstrip("\n")}


def norm_file(name):
    name = str(name or "")
    # Only where a backslash separates directories: elsewhere a\b.py and
    # a/b.py are two files, and one must not stand in for the other. Python
    # under MSYS or Cygwin has os.sep "/", and a Windows foxguard beside it
    # still prints backslashes.
    if os.sep == "\\" or sys.platform in ("win32", "cygwin", "msys"):
        name = name.replace("\\", "/")
    while name.startswith("./"):
        name = name[2:]
    return name


def key(finding):
    snippet = " ".join(str(finding.get("snippet") or "").split())
    return (str(finding.get("rule_id") or ""), norm_file(finding.get("file")), snippet)


def shown(name):
    # For the terminal: a control character in a file name must not move the
    # cursor over the verdict printed in front of it. The same for the C1
    # controls (U+009B starts an escape sequence on some terminals) and the
    # characters that reorder or hide text: all are not printable.
    return "".join(
        ch if ch == " " or ch.isprintable() else (f"\\x{ord(ch):02x}" if ord(ch) < 256 else f"\\u{ord(ch):04x}")
        for ch in name
    )


def check_names(path):
    # The list of changed paths, as the hook wrote it.
    bad = []
    with Path(path).open("rb") as handle:
        for line in handle.read().split(b"\n"):
            try:
                line.decode("utf-8")
            except UnicodeDecodeError:
                bad.append(shown(line.decode("utf-8", "backslashreplace")))
    for name in bad:
        print(name)
    return 4 if bad else 0


def scan_value(text, key):
    # scan.<key> as foxguard reads it, or None.
    try:
        import yaml
    except ImportError:
        yaml = None
    if yaml is not None:
        try:
            data = yaml.safe_load(text)
        except yaml.YAMLError as exc:
            raise Unreadable(exc) from exc
        # foxguard fails on these; say why here rather than after the scan.
        if data is not None and not isinstance(data, dict):
            raise Unreadable("the config is not a mapping")
        scan = data.get("scan") if data else None
        if scan is not None and not isinstance(scan, dict):
            raise Unreadable(f"scan is not a mapping: {scan!r}")
        value = scan.get(key) if scan else None
        if value is None or isinstance(value, str):
            return value
        # foxguard reads a number, a boolean or a date as a path ("123",
        # "2024-01-01"), and PyYAML does not spell them as foxguard does.
        raise Unreadable(f"scan.{key} is not a string: {value!r}")
    # Without PyYAML: block style only ("scan:" then "  <key>: <path>").
    # Anything else raises: a scan.rules read as unset would leave foxguard
    # to read the rules from the pushed files.
    # seen: "<key>:" was read; found: its value, None when it has none.
    in_scan, indent, seen, found = False, None, False, None
    for line in text.splitlines():
        if line[: len(line) - len(line.lstrip())].count("\t"):
            raise Unreadable("a tab in the indentation")
        body = re.sub(r"(^|\s)#.*$", "", line).rstrip()
        if not body.strip():
            continue
        lead = len(body) - len(body.lstrip(" "))
        if seen:
            # A value continued on the lines below "<key>:".
            if lead > indent:
                raise Unreadable(body)
            return found
        if lead == 0:
            if body in ("---", "..."):
                in_scan, indent = False, None
                continue
            if not re.fullmatch(r"[A-Za-z_][\w-]*:(\s.*)?", body) or (body.split(":", 1)[0] == "scan" and body != "scan:"):
                raise Unreadable(body)
            in_scan, indent = body == "scan:", None
            continue
        if not in_scan:
            continue
        if indent is None:
            indent = lead
        if lead != indent:
            continue
        if not re.match(r"[A-Za-z_-]", body.strip()):
            raise Unreadable(body)
        match = re.fullmatch(re.escape(key) + r"\s*:(?:\s+(.*))?", body.strip())
        if match:
            value = (match.group(1) or "").strip()
            seen = True
            if value[:1] in ("'", '"'):
                if len(value) < 2 or value[-1] != value[0]:
                    raise Unreadable(body)
                # '' is a path to foxguard: the config's directory.
                found = value[1:-1]
            elif value[:1] in tuple("|>&*!{[%@`"):
                raise Unreadable(body)
            elif value in ("", "~", "null", "Null", "NULL"):
                found = None
            else:
                found = value
    return found


class OutsideError(Exception):
    pass


class Unreadable(Exception):
    pass


def config_path(path, key):
    # scan.<key> of the config, relative to its directory, or "". An
    # absolute path, or one that leaves the directory, raises OutsideError.
    with Path(path).open(encoding="utf-8") as handle:
        value = scan_value(handle.read(), key)
    if value is None:
        return ""
    if "\n" in value or "\t" in value or value.startswith("/"):
        raise OutsideError(value)
    parts = []
    for part in value.split("/"):
        if part == "..":
            if not parts:
                raise OutsideError(value)
            parts.pop()
        elif part not in ("", "."):
            parts.append(part)
    # "." is the config's directory itself, not unset.
    return "/".join(parts) or "."


def config_baseline(path):
    # The baseline the config names, relative to its directory, or "".
    try:
        return config_path(path, "baseline")
    except OutsideError:
        return ""


def clean(text):
    return " ".join(str(text or "").split())


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--names")
    parser.add_argument("--config-baseline")
    parser.add_argument("--config-rules")
    parser.add_argument("--config-key", choices=("rules", "sca_db", "sca_cache"))
    parser.add_argument("--level", choices=sorted(RANK))
    parser.add_argument("--tip")
    # Kept in command-line order: each --base-unscanned and --base-absent
    # belongs to the --base before it.
    parser.add_argument("--base", dest="reports", action="append", type=lambda v: ("base", v), default=[])
    parser.add_argument("--base-unscanned", dest="reports", action="append", type=lambda v: ("skip", v))
    parser.add_argument("--base-absent", dest="reports", action="append", type=lambda v: ("absent", v))
    parser.add_argument("--allow-unscanned", action="store_true")
    parser.add_argument("--base-incomplete", action="store_true")
    args = parser.parse_args()
    # The hook reads the lines as UTF-8, each ended by a line feed. Left to
    # the locale (cp1252 on Windows), a file name outside it would fail the
    # print and the push; left to the platform, each line would end in a
    # carriage return.
    sys.stdout.reconfigure(encoding="utf-8", newline="\n")
    if args.config_baseline is not None:
        if args.names is not None or args.config_rules is not None or args.config_key or args.level or args.tip or args.reports or args.allow_unscanned or args.base_incomplete:
            parser.error("--config-baseline takes no other argument")
        try:
            value = config_baseline(args.config_baseline)
        except (OSError, UnicodeDecodeError, Unreadable) as exc:
            print(f"error: {exc}", file=sys.stderr)
            return 2
        if value:
            print(value)
        return 0
    if args.config_rules is not None:
        if args.names is not None or args.config_baseline is not None or args.level or args.tip or args.reports or args.allow_unscanned or args.base_incomplete:
            parser.error("--config-rules takes no other argument")
        try:
            value = config_path(args.config_rules, args.config_key or "rules")
        except (OSError, UnicodeDecodeError, Unreadable) as exc:
            print(f"error: {exc}", file=sys.stderr)
            return 2
        except OutsideError as exc:
            value = str(exc)
            if not value.startswith("/") or "\n" in value or "\t" in value:
                print(f"error: scan.{args.config_key or 'rules'} leaves the config's directory: {value!r}", file=sys.stderr)
                return 5
        if value:
            print(value)
        return 0
    if args.config_key:
        parser.error("--config-key takes --config-rules")
    if args.names is not None:
        if args.level or args.tip or args.reports or args.allow_unscanned or args.base_incomplete:
            parser.error("--names takes no other argument")
        return check_names(args.names)
    if not args.level or not args.tip:
        parser.error("--level and --tip are required")
    try:
        tip = load(args.tip)
        bases, skips, absents = [], [], []
        for kind, path in args.reports:
            if kind == "base":
                bases.append(Counter(key(f) for f in load(path)))
                skips.append({})
                absents.append(set())
            elif not skips:
                flag = "--base-unscanned" if kind == "skip" else "--base-absent"
                raise ValueError(f"{flag} {path} has no --base before it")
            elif kind == "skip":
                for name, reason in load_unscanned(path).items():
                    skips[-1].setdefault(name, reason)
            else:
                absents[-1].update(load_absent(path))
        # Unscanned: a base skipped it, and every other base skipped it too
        # or does not have it. A file no base has was skipped by none.
        unscanned = {}
        for skipped in skips:
            for name, reason in skipped.items():
                if name not in unscanned and all(name in s or name in a for s, a in zip(skips, absents)):
                    unscanned[name] = reason
    except (OSError, ValueError) as err:
        print(f"foxguard report unreadable: {err}", file=sys.stderr)
        return 2
    known = Counter()
    for counts in bases:
        for k, n in counts.items():
            known[k] = max(known[k], n)
    threshold = RANK[args.level]
    seen = Counter()
    blocked = False
    tip.sort(key=lambda f: (norm_file(f.get("file")), str(f.get("line") or 0).zfill(12)))
    for finding in tip:
        k = key(finding)
        seen[k] += 1
        severity = str(finding.get("severity") or "").lower()
        # An unknown severity counts as critical: never let it through unread.
        rank = RANK.get(severity, RANK["critical"])
        if seen[k] <= known[k]:
            verdict, why = "WARN", "already in the base"
        elif k[1] in unscanned and rank >= threshold:
            reason = f"the base copy could not be scanned ({unscanned[k[1]]})"
            if args.base_incomplete:
                # A base that is not here skipped nothing: it might have read the file.
                verdict, why = "BLOCK", f"{reason}; another base was not scanned, so {ALLOW}=1 does not apply"
                blocked = True
            elif args.allow_unscanned:
                verdict, why = "WARN", f"{reason}; allowed by {ALLOW}=1"
            else:
                verdict, why = "BLOCK", f"{reason}; review the file, then push with {ALLOW}=1"
                blocked = True
        elif rank >= threshold:
            verdict, why = "BLOCK", "new"
            blocked = True
        else:
            verdict, why = "WARN", "new, below the block level"
        print("\t".join([
            verdict, severity or "unknown",
            f"{shown(norm_file(finding.get('file')))}:{finding.get('line', '?')}",
            # Never empty: the hook splits on tabs, and two in a row read as one.
            clean(finding.get("rule_id")) or "-", why, clean(finding.get("description")),
        ]))
    return 3 if blocked else 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception as err:  # a crash must refuse, not pass
        print(f"foxguard_push_compare: {err}", file=sys.stderr)
        sys.exit(2)
