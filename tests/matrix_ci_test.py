#!/usr/bin/env python3
"""matrix-ci.yml: the resolve step as written, and the shape of the legs.

Runs the resolve step's `run:` block with bash and its own env, checks its
default lists against toolchain-pins.env, then checks each language job: the version reaches the
preset, every leg gets its own concurrency group, fail-fast follows the input,
and each `||` fallback equals the default the called preset declares.
"""
import json
import os
import pathlib
import re
import subprocess
import sys
import tempfile

import yaml

ROOT = pathlib.Path(__file__).resolve().parent.parent
WF = ROOT / ".github/workflows"
PINS = ROOT / "toolchain-pins.env"
doc = yaml.safe_load((WF / "matrix-ci.yml").read_text())
inputs = doc[True]["workflow_call"]["inputs"]
jobs = doc["jobs"]
step = [s for s in jobs["resolve"]["steps"] if s.get("id") == "resolve"][0]

failures = []


def check(ok, msg):
    if not ok:
        failures.append(msg)


def resolve(language, versions="", locale=None):
    with tempfile.TemporaryDirectory() as tmp:
        out = pathlib.Path(tmp, "out")
        out.write_text("")
        env = {"PATH": os.environ["PATH"], "HOME": tmp, "GITHUB_OUTPUT": str(out),
               "LANGUAGE": language, "VERSIONS": versions}
        env.update({k: v for k, v in step["env"].items() if k.startswith("DEFAULT_")})
        # The step sets LC_ALL=C in its env and again in the script; start the
        # script from a UTF-8 locale so a missing `export` would show.
        env["LC_ALL"] = locale or "C.UTF-8"
        p = subprocess.run(["bash", "-c", step["run"]], env=env, cwd=tmp,
                           stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        got = None
        for line in out.read_text().splitlines():
            if line.startswith("versions="):
                got = json.loads(line[len("versions="):])
        return p.returncode, got, p.stdout


check(step["env"].get("LC_ALL") == "C", "resolve step env does not set LC_ALL=C")
check("${{" not in step["run"], "resolve step run: holds an expression; pass it via env")

# The step's defaults are the lists in toolchain-pins.env, one leg per entry.
pins = dict(l.split("=", 1) for l in PINS.read_text().splitlines()
            if l and not l.startswith("#") and "=" in l)
for lang in ("node", "python", "go", "java"):
    want = pins.get("MATRIX_%s_VERSIONS" % lang.upper(), "").split(",")
    check(step["env"].get("DEFAULT_" + lang.upper()) == ",".join(want),
          "%s: DEFAULT_%s in matrix-ci.yml is not MATRIX_%s_VERSIONS in toolchain-pins.env"
          % (lang, lang.upper(), lang.upper()))
    check(len(want) >= 2, "%s: fewer than two default versions in toolchain-pins.env" % lang)
    rc, got, out = resolve(lang)
    check(rc == 0 and got == want, "%s defaults: rc=%s got=%s want=%s\n%s" % (lang, rc, got, want, out))

# Accepted.
for versions, want in [('["20", "22"]', ["20", "22"]),
                       ('["1.26.3"]', ["1.26.3"]),
                       ('[\n  "3.12",\n  "3.13"\n]', ["3.12", "3.13"])]:
    rc, got, out = resolve("node", versions)
    check(rc == 0 and got == want, "accept %r: rc=%s got=%s\n%s" % (versions, rc, got, out))

# Refused: each must exit non-zero and write no output.
refused = [
    ("node", '[]'), ("node", '"22"'), ("node", '{"v": "22"}'), ("node", '[22]'),
    ("node", '[""]'), ("node", '[" 22"]'), ("node", '["22 "]'), ("node", '["lts/*"]'),
    ("go", '["go.mod"]'), ("node", '["22", "22"]'), ("node", '["1.2.3.4"]'),
    ("node", '["22\\n24"]'), ("node", '["2\\u00002"]'), ("node", '["22\\t"]'), ("node", '["22$(id)"]'), ("node", '["v22"]'),
    ("node", '["12345"]'), ("node", json.dumps(["\u0662\u0662"])), ("node", json.dumps(["\uff12\uff12"])),
    ("node", "not json"), ("ruby", '["3.3"]'), ("Node", ""), ("", ""),
    ("node", json.dumps([str(i) for i in range(1, 18)])),
]
for lang, versions in refused:
    for loc in ("C.UTF-8", "en_US.UTF-8"):
        rc, got, out = resolve(lang, versions, loc)
        check(rc != 0 and got is None,
              "refuse %s %r under %s: rc=%s got=%s" % (lang, versions, loc, rc, got))

# Legs.
check(inputs["fail_fast"] == {"type": "boolean", "default": False}, "fail_fast is not boolean default false")
check(inputs["versions"].get("default") == "", "versions default is not empty")
presets = {"node": "node.yml", "python": "python.yml", "go": "go.yml",
           "go-custom-test": "go.yml", "java": "java.yml"}
version_key = {"node.yml": "node_version", "python.yml": "python_version",
               "go.yml": "go_version", "java.yml": "java_version"}
check(set(jobs) == {"resolve"} | set(presets), "unexpected jobs: %s" % sorted(jobs))
fallback_re = re.compile(r"^\$\{\{ inputs\.([a-z_]+) \|\| '(.*)' \}\}$", re.S)
for name, preset in presets.items():
    job = jobs[name]
    with_ = job["with"]
    check(job["uses"] == "./.github/workflows/" + preset, "%s: uses %s" % (name, job["uses"]))
    check(job["needs"] == "resolve", "%s: does not need resolve" % name)
    check(job["strategy"]["fail-fast"] == "${{ inputs.fail_fast }}", "%s: fail-fast not from input" % name)
    check(job["strategy"]["matrix"] == {"version": "${{ fromJSON(needs.resolve.outputs.versions) }}"},
          "%s: matrix not from resolve" % name)
    check(with_[version_key[preset]] == "${{ matrix.version }}", "%s: version not passed" % name)
    ck = with_["concurrency_key"]
    check("matrix.version" in ck and "inputs.concurrency_key" in ck,
          "%s: concurrency_key is not suffixed per leg: %s" % (name, ck))
    pdoc = yaml.safe_load((WF / preset).read_text())
    pinputs = pdoc[True]["workflow_call"]["inputs"]
    for key, value in with_.items():
        check(key in pinputs, "%s: passes %s, which %s does not declare" % (name, key, preset))
        m = fallback_re.match(str(value))
        if m:
            check(m.group(1) == key, "%s: %s falls back from inputs.%s" % (name, key, m.group(1)))
            check(m.group(2).replace("''", "'") == pinputs[key].get("default"),
                  "%s: %s fallback %r is not %s's default %r"
                  % (name, key, m.group(2), preset, pinputs[key].get("default")))
        elif key.endswith("_command"):
            check(value == "${{ inputs.%s }}" % key, "%s: %s is %r" % (name, key, value))
            if name != "go-custom-test" or key != "test_command":
                check(pinputs[key].get("default") == "",
                      "%s: %s passed through, but %s's default is not empty" % (name, key, preset))
    # Every non-empty command default of the preset is either passed with a
    # fallback or, for the go default leg, not passed at all.
    for key, spec in pinputs.items():
        if key.endswith("_command") and spec.get("default") and key in with_:
            check(fallback_re.match(str(with_[key])) or name == "go-custom-test",
                  "%s: %s passed without the preset default" % (name, key))
check("test_command" not in jobs["go"]["with"], "go: passes test_command, dropping go.yml's default")
check("inputs.test_command == ''" in jobs["go"]["if"] and "inputs.test_command != ''" in jobs["go-custom-test"]["if"],
      "go jobs do not split on test_command")

# Forwarding: each leg passes every matrix-ci input its preset declares, and
# the preset inputs it does not pass are the ones the docs name as not
# forwarded. Without this, dropping `cache: ${{ inputs.cache }}` from a leg
# passed every check above.
OWN = {"language", "versions", "fail_fast"}
NOT_FORWARDED = {"run_audit", "modules", "e2e_command", "docker_command"}
docs = (ROOT / "docs/workflows.md").read_text()
section = docs.split("## matrix-ci.yml", 1)[-1].split("\n## ", 1)[0]
for name in NOT_FORWARDED:
    check("`%s`" % name in section, "docs/workflows.md matrix-ci.yml does not say `%s` is not forwarded" % name)
for name, preset in presets.items():
    with_ = jobs[name]["with"]
    pinputs = yaml.safe_load((WF / preset).read_text())[True]["workflow_call"]["inputs"]
    want = {version_key[preset]} | ((set(inputs) - OWN) & set(pinputs))
    if name == "go":
        want.discard("test_command")
    check(set(with_) == want, "%s: forwards %s, want %s" % (name, sorted(set(with_)), sorted(want)))
    # An input matrix-ci does not forward takes the preset's default, so a
    # preset adding an optional input must not fail this test. Only a required
    # one, which no leg could satisfy, does.
    for key in set(pinputs) - want - {"test_command"}:
        check(not pinputs[key].get("required"),
              "%s: %s's input %s is required and not forwarded" % (name, preset, key))
    for key in set(with_) & (set(inputs) - OWN):
        if not key.endswith("_command") and key != "concurrency_key":
            check(with_[key] == "${{ inputs.%s }}" % key, "%s: %s is %r" % (name, key, with_[key]))

# Every language job runs for real in a self-test suite, and one call passes
# fail_fast: true so the boolean reaches strategy.fail-fast on a live run.
calls = []
for suite in ("self-test.yml", "self-test-web.yml", "self-test-compiled.yml", "self-test-matrix.yml"):
    for jname, job in yaml.safe_load((WF / suite).read_text())["jobs"].items():
        if job.get("uses") == "./.github/workflows/matrix-ci.yml":
            calls.append((suite, jname, job.get("with") or {}))
reached = set()
for _, _, w in calls:
    lang = w.get("language")
    if lang == "go":
        reached.add("go-custom-test" if w.get("test_command") else "go")
    elif lang:
        reached.add(lang)
    check(bool(w.get("concurrency_key")), "self-test matrix-ci call without concurrency_key: %s" % w)
check(reached == set(presets), "matrix-ci jobs with no self-test leg: %s" % sorted(set(presets) - reached))
check(any(w.get("fail_fast") is True for _, _, w in calls), "no self-test leg passes fail_fast: true")

# No called workflow uploads an artifact, so legs cannot collide on a name.
for f in ("ci.yml", "node.yml", "python.yml", "go.yml", "java.yml"):
    check("upload-artifact" not in (WF / f).read_text(),
          "%s uploads an artifact: give matrix-ci legs an artifact suffix" % f)

if failures:
    print("\n".join("FAIL: " + f for f in failures))
    sys.exit(1)
print("matrix_ci_test: ok")
