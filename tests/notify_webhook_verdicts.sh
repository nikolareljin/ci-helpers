#!/usr/bin/env bash
# SCRIPT: notify_webhook_verdicts.sh
# DESCRIPTION: notify.yml and scripts/notify_webhook.py, as the workflow
#              runs them.
#              The wiring: a gate job with no permissions that reads the
#              webhook only as `!= ''`, a notify job with `contents: read`
#              that the gate skips with no webhook, the URL passed by name
#              to one step, no checkout of the caller, no curl.
#              The body: built with json.dumps, Slack's `&`, `<` and `>`
#              escaped, so a branch name or message cannot add a link,
#              mention or JSON field.
#              The URL: Slack takes hooks.slack.com only; generic takes an
#              https ASCII host; anything else is refused before a request.
#              The send, against tests/notify_webhook_stub.py on 127.0.0.1:
#              2xx is sent=true, a 429 is tried again, a 5xx is not, a
#              redirect is not followed, and the URL is blanked in a
#              message that echoes it.
#              The workflow's gate and send steps, as written, through the
#              isolate step's copy of the library and the clean environment.
#              No network outside 127.0.0.1.
# USAGE: bash tests/notify_webhook_verdicts.sh
# NEEDS: python3 with PyYAML; /usr/bin/python3 for the client and the
#        workflow steps.
# ----------------------------------------------------
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
client="$root/scripts/notify_webhook.py"
work="$(mktemp -d)"
work="$(cd "$work" && pwd -P)"
stub_pid=""; other_pid=""
cleanup() {
  if [[ -n "$stub_pid" ]]; then kill "$stub_pid" 2>/dev/null || true; fi
  if [[ -n "$other_pid" ]]; then kill "$other_pid" 2>/dev/null || true; fi
  chmod -R u+w "$work" 2>/dev/null || true
  rm -rf "$work"
}
trap cleanup EXIT
fail=0
bad() { echo "FAIL $*"; fail=1; }
show() { sed 's/^/     | /' "$work/$1.log"; }

command -v python3 >/dev/null 2>&1 || { echo "FAIL premise: python3 is not installed" >&2; exit 1; }
[[ -x /usr/bin/python3 ]] || { echo "FAIL premise: there is no /usr/bin/python3" >&2; exit 1; }
[[ -f "$client" ]] || { echo "FAIL premise: scripts/notify_webhook.py is missing" >&2; exit 1; }

# ---------------------------------------------------------------- the wiring
python3 - "$root" "$work" <<'PY' || { echo "FAIL notify.yml is not wired as this test expects" >&2; exit 1; }
import sys, yaml
root, work = sys.argv[1:]
text = open(f"{root}/.github/workflows/notify.yml").read()
d = yaml.safe_load(text)
call = d[True]["workflow_call"]
ins, jobs = call["inputs"], d["jobs"]
errs = []

def step(job, name):
    return next(s for s in job["steps"] if s.get("name") == name)

if sorted(ins) != ["channel", "format", "message", "status"]:
    errs.append(f"inputs are {sorted(ins)}; the webhook URL is a secret, never an input")
if ins["status"] != {"type": "string", "required": True} or ins["format"].get("default") != "slack":
    errs.append("status is required; format defaults to slack")
if list(call.get("secrets") or {}) != ["webhook_url"] or call["secrets"]["webhook_url"].get("required") is not False:
    errs.append("one secret, webhook_url, not required so an unset one skips")
if list(jobs) != ["gate", "notify"]:
    errs.append(f"jobs are {list(jobs)}; expected gate and notify")
gate, notify = jobs["gate"], jobs["notify"]
if d.get("permissions") not in (None, {}):
    errs.append("no workflow-level permissions")
if gate.get("permissions") != {}:
    errs.append("gate holds no permissions")
if notify.get("permissions") != {"contents": "read"}:
    errs.append("notify holds contents: read and nothing else")
if notify.get("needs") != "gate" or notify.get("if") != "${{ needs.gate.outputs.configured == 'true' }}":
    errs.append("notify runs only when the gate found a webhook")
g = step(gate, "Check the settings and whether a webhook was passed")
if g["env"].get("HAVE_WEBHOOK") != "${{ secrets.webhook_url != '' }}":
    errs.append("the gate reads the webhook only as != ''")
send = step(notify, "Send the notification")
if send["env"].get("WEBHOOK_URL") != "${{ secrets.webhook_url }}":
    errs.append("the send step gets the webhook by name in env")
holders = [s.get("name") for j in jobs.values() for s in j["steps"] if "secrets.webhook_url }}" in str(s.get("env"))]
if holders != ["Send the notification"]:
    errs.append(f"the webhook reaches {holders}; only the send step may hold it")
if "secrets.webhook_url" in send["run"] or send["run"].count("WEBHOOK_URL") != 1 or "$WEBHOOK_URL" in send["run"] \
        or '/usr/bin/python3 -I "$run_lib/scripts/notify_webhook.py" send >> "$GITHUB_OUTPUT"\n' not in send["run"]:
    errs.append("the webhook is kept by name in the send step's environment, never spliced or passed as an argument")
for j in jobs.values():
    for s in j["steps"]:
        u = s.get("uses", "")
        if u.startswith("actions/checkout") and (s.get("with") or {}).get("path") != ".ci-helpers-scripts":
            errs.append("a checkout of the caller's repository")
        if u and not u.startswith("actions/checkout"):
            errs.append(f"an action other than checkout: {u}")
if "curl" in text or "wget" in text:
    errs.append("curl or wget in notify.yml: the send is scripts/notify_webhook.py")
isolate = step(notify, "Isolate ci-helpers scripts")
release = step(notify, "Release ci-helpers library copy")
for key, s in (("gate", g), ("isolate", isolate), ("send", send), ("release", release)):
    open(f"{work}/{key}.sh", "w").write(s["run"])
    open(f"{work}/{key}.env", "w").write("".join(f"{k}\n" for k, v in (s.get("env") or {}).items() if v == ""))
for e in errs:
    print(f"FAIL {e}")
sys.exit(1 if errs else 0)
PY
echo "ok   notify.yml: a gate with no permissions, the webhook by name to one step, contents: read, no checkout of the caller, no curl"

# ------------------------------------------------------------------ settings
sha=0123456789abcdef0123456789abcdef01234567
run_url="https://github.com/fixture-owner/app/actions/runs/123/attempts/1"
base=(NOTIFY_STATUS=failure NOTIFY_FORMAT=slack NOTIFY_REPO=fixture-owner/app NOTIFY_REF=main
      NOTIFY_SHA="$sha" NOTIFY_WORKFLOW=ci NOTIFY_RUN_URL="$run_url")
nb() {  # nb <case> [NAME=value ...]: the body, nothing contacted
  local c="$1"; shift
  rc=0; env -i PATH=/usr/bin:/bin "${base[@]}" "$@" /usr/bin/python3 -I "$client" body > "$work/$c.out" 2> "$work/$c.log" || rc=$?
}

nb b1 NOTIFY_REF='feat/<!channel>&x' NOTIFY_MESSAGE='"}, "text": "<https://evil.example|click>' NOTIFY_CHANNEL='#ci-alerts'
if [[ "$rc" != 0 ]] || ! python3 - "$work/b1.out" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
assert sorted(d) == ["channel", "text"], d
assert d["channel"] == "#ci-alerts"
t = d["text"]
assert "<!channel>" not in t and "&lt;!channel&gt;&amp;x" in t, t
assert "<https://evil.example" not in t and "&lt;https://evil.example|click&gt;" in t, t
assert "<https://github.com/fixture-owner/app/actions/runs/123/attempts/1|run>" in t, t
assert t.startswith(":x: *failure*"), t
PY
then bad "slack body: the escaping or the shape"; show b1; cat "$work/b1.out"
else echo "ok   slack body: one JSON object, <, > and & escaped in the ref and the message, the run link kept"; fi

nb b2 NOTIFY_FORMAT=generic NOTIFY_STATUS=success NOTIFY_MESSAGE='x", "status": "failure'
if [[ "$rc" != 0 ]] || ! python3 - "$work/b2.out" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
assert sorted(d) == ["message", "ref", "repository", "run_url", "sha", "status", "workflow"], d
assert d["status"] == "success" and d["message"] == 'x", "status": "failure', d
PY
then bad "generic body: the shape or a field was changed by the message"; show b2; cat "$work/b2.out"
else echo "ok   generic body: a flat JSON object; a quote in the message stays in the message"; fi

nb b3 NOTIFY_MESSAGE="$(printf 'a\033[31mb\nc')"
if [[ "$rc" != 0 ]] || ! grep -q 'a?\[31mb\\nc' "$work/b3.out"; then bad "a control character in the message"; show b3; cat "$work/b3.out"
else echo "ok   a control character other than a newline or tab is replaced"; fi

nb b4 NOTIFY_MESSAGE="$(printf 'a\302\205b\302\233c')"
if [[ "$rc" != 0 ]] || ! grep -q 'a?b?c' "$work/b4.out"; then bad "a C1 control character in the message"; show b4; cat "$work/b4.out"
else echo "ok   a C1 control character (U+0085, U+009B) is replaced"; fi

nb b5 NOTIFY_MESSAGE="$(printf 'a\342\200\256b\342\200\213c\342\200\250d')"
if [[ "$rc" != 0 ]] || ! grep -q 'a?b?c?d' "$work/b5.out"; then bad "a bidi override or zero-width character in the message"; show b5; cat "$work/b5.out"
else echo "ok   a bidi override, zero-width space and line separator (U+202E, U+200B, U+2028) are replaced"; fi

# Tag characters (U+E0041) are invisible and can carry hidden text.
nb b6 NOTIFY_MESSAGE="$(printf 'a\363\240\201\201b\341\240\216c\357\277\271d')"
if [[ "$rc" != 0 ]] || ! grep -q 'a?b?c?d' "$work/b6.out"; then bad "a tag, Mongolian vowel separator or annotation character in the message"; show b6; cat "$work/b6.out"
else echo "ok   a tag character, U+180E and U+FFF9 are replaced"; fi

# 2000 characters of the widest kind (\ud83d\ude00, 12 bytes each in the
# body) and 255 in the ref and the workflow name stay under the body cap.
wide="$(python3 -c 'import sys; sys.stdout.write("\U0001F600" * 2000)')"
wide_ref="$(python3 -c 'import sys; sys.stdout.write("\U0001F600" * 255)')"
nb b5 NOTIFY_MESSAGE="$wide" NOTIFY_REF="$wide_ref" NOTIFY_WORKFLOW="$wide_ref"
if [[ "$rc" != 0 ]]; then bad "a 2000-character message of wide characters is refused by the body cap"; show b5
else echo "ok   a message at the 2000-character limit fits the body cap whatever its characters"; fi

refuse_setting() {  # <label> <message> NAME=value...
  local label="$1" want="$2"; shift 2
  nb r "$@"
  if [[ "$rc" != 1 ]] || ! grep -q -F -- "$want" "$work/r.log"; then bad "$label: exit $rc"; show r; fi
}
refuse_setting "status always" "status must be" NOTIFY_STATUS=always
refuse_setting "format teams" "format must be" NOTIFY_FORMAT=teams
refuse_setting "channel with a space" "channel is not" NOTIFY_CHANNEL='#a b'
refuse_setting "channel with no #" "channel is not" NOTIFY_CHANNEL='general'
refuse_setting "a long message" "over 2000" NOTIFY_MESSAGE="$(printf 'x%.0s' $(seq 1 2001))"
refuse_setting "a short SHA" "full SHA" NOTIFY_SHA=0123456
refuse_setting "a run URL elsewhere" "run URL" NOTIFY_RUN_URL='https://evil.example/x'
echo "ok   settings: a status, format, channel, message, SHA or run URL out of bounds is refused"

# ------------------------------------------------------------------ the stub
start_stub() {  # start_stub <name>
  : > "$work/$1.api"; echo '{"answers": [{"status": 200}]}' > "$work/$1.conf"
  python3 "$root/tests/notify_webhook_stub.py" "$work/$1.port" "$work/$1.api" "$work/$1.conf" &
  echo $! > "$work/$1.pid"
  for _ in $(seq 1 50); do [[ -s "$work/$1.port" ]] && break; sleep 0.1; done
  [[ -s "$work/$1.port" ]] || { echo "FAIL premise: the stand-in did not start" >&2; exit 1; }
}
start_stub stub; stub_pid="$(cat "$work/stub.pid")"; port="$(cat "$work/stub.port")"
start_stub other; other_pid="$(cat "$work/other.pid")"; other_port="$(cat "$work/other.port")"
nonce=0
answers() { nonce=$((nonce + 1)); printf '{"nonce": %s, "answers": %s}\n' "$nonce" "$1" > "$work/stub.conf"; }
token="Zq$(printf 'k%.0s' 1 2 3 4 5 6 7 8)Y7$(printf 'w%.0s' 1 2 3 4 5 6)"
hook="http://127.0.0.1:$port/services/T0FIXTURE/B0FIXTURE/$token"
requests() { wc -l < "$work/stub.api" | tr -d ' '; }
ns() {  # ns <case> [NAME=value ...]: send
  local c="$1"; shift
  : > "$work/stub.api"; : > "$work/other.api"
  rc=0; env -i PATH=/usr/bin:/bin "${base[@]}" WEBHOOK_URL="$hook" "$@" /usr/bin/python3 -I "$client" send \
    > "$work/$c.out" 2> "$work/$c.log" || rc=$?
}
leaked() { grep -q -F -e "$token" "$work/$1.log" "$work/$1.out"; }

answers '[{"status": 200, "body": "ok"}]'
ns s1
if [[ "$rc" != 0 || "$(cat "$work/s1.out")" != "sent=true" || "$(requests)" != 1 ]] || leaked s1; then
  bad "a send to the stand-in: exit $rc, $(requests) request(s)"; show s1
elif ! python3 - "$work/stub.api" "$token" <<'PY'
import json, sys
r = json.loads(open(sys.argv[1]).readline())
assert r["method"] == "POST" and r["path"].endswith(sys.argv[2]), r["path"]
assert r["headers"].get("Content-Type") == "application/json", r["headers"]
assert json.loads(r["body"])["text"].startswith(":x: *failure*")
PY
then bad "the request the stand-in heard"; cat "$work/stub.api"
else echo "ok   send: one POST of the JSON body to the webhook path, sent=true, the URL not printed"; fi

answers '[{"status": 429, "headers": {"Retry-After": "0"}}, {"status": 200}]'
ns s2
if [[ "$rc" != 0 || "$(requests)" != 2 ]]; then bad "a 429 is tried again: exit $rc, $(requests)"; show s2
else echo "ok   send: a 429 is tried again"; fi

answers '[{"status": 429, "headers": {"Retry-After": "0"}}]'
ns s3
if [[ "$rc" != 1 || "$(requests)" != 4 ]] || ! grep -q "still answers 429" "$work/s3.log"; then
  bad "a 429 that does not stop: exit $rc, $(requests); expected 1 and 4 requests"; show s3
else echo "ok   send: a 429 is waited out three times, then the step fails"; fi

answers '[{"status": 500, "body": "boom"}, {"status": 200}]'
ns s4
if [[ "$rc" != 1 || "$(requests)" != 1 || -s "$work/s4.out" ]] || ! grep -q "answered 500: boom" "$work/s4.log"; then
  bad "a 5xx is not tried again: exit $rc, $(requests)"; show s4
else echo "ok   send: a 5xx fails the step and is not sent again"; fi

answers "[{\"status\": 302, \"headers\": {\"Location\": \"http://127.0.0.1:$other_port/x\"}}]"
ns s5
if [[ "$rc" != 1 || "$(requests)" != 1 || -s "$work/other.api" ]] || ! grep -q "not followed" "$work/s5.log"; then
  bad "a redirect: exit $rc, $(requests), the other host heard $(wc -l < "$work/other.api")"; show s5
else echo "ok   send: a redirect is not followed"; fi

answers '[{"status": 404, "body": "@path"}]'
ns s6
if [[ "$rc" != 1 ]] || leaked s6 || grep -q T0FIXTURE "$work/s6.log" || ! grep -q "answered 404: no such hook: \*\*\*" "$work/s6.log"; then
  bad "an answer that echoes the URL path: the URL is not blanked"; show s6
else echo "ok   send: an answer that echoes the URL path is printed with the path blanked"; fi

ns s7 WEBHOOK_URL=
if [[ "$rc" != 1 || "$(requests)" != 0 ]] || ! grep -q "no webhook URL" "$work/s7.log"; then bad "no URL: exit $rc"; show s7
else echo "ok   send: no URL fails with no request"; fi

refuse_url() {  # <format> <url> <message>
  ns u NOTIFY_FORMAT="$1" WEBHOOK_URL="$2"
  if [[ "$rc" != 1 || "$(requests)" != 0 ]] || ! grep -q -F -- "$3" "$work/u.log" || grep -q -F -e "$token" "$work/u.log"; then
    bad "$1 $2: exit $rc, $(requests) request(s)"; show u
  fi
}
refuse_url slack "https://evil.example/services/T0/B0/$token" "takes https://hooks.slack.com"
refuse_url slack "https://hooks.slack.com.evil.example/services/T0/B0/$token" "takes https://hooks.slack.com"
refuse_url slack "https://hooks.slack.com:8443/services/T0/B0/$token" "takes https://hooks.slack.com"
refuse_url slack "https://hooks.slack.com/workflows/T0/B0/$token" "takes https://hooks.slack.com"
refuse_url slack "http://hooks.slack.com/services/T0/B0/$token" "is not https://"
refuse_url generic "http://hooks.example.com/$token" "is not https://"
refuse_url generic "https://user:pw@hooks.example.com/$token" "is not https://"
refuse_url generic "https://hooks.exampl$(printf '\357\275\205').com/$token" "is not https://"
refuse_url generic "https://hooks.example.com/a/../$token" "is not https://"
refuse_url generic "https://hooks.example.com/$token#frag" "is not https://"
refuse_url generic "ftp://hooks.example.com/$token" "is not https://"
refuse_url slack "https://HOOKS.SLACK.COM/services/T0/B0/$token" "takes https://hooks.slack.com"
refuse_url slack "https://hooks.slack.com./services/T0/B0/$token" "takes https://hooks.slack.com"
refuse_url slack "https://hooks.slack.com@evil.example/services/T0/B0/$token" "is not https://"
refuse_url slack "https://xn--hooks-slck-com.example/services/T0/B0/$token" "takes https://hooks.slack.com"
# The generic format takes a public address only: no request to the
# runner's metadata service, its loopback or a private network, in any
# spelling of the address. These resolve locally, with no network.
for host in 127.0.0.1 169.254.169.254 10.1.2.3 172.16.0.1 192.168.100.7 100.64.0.1 0.0.0.0 224.0.0.1 \
    localhost 2130706433 0x7f.1 0251.0376.0251.0376; do
  refuse_url generic "https://$host/$token" "only a public address is taken"
  refuse_url generic "https://$host:8443/$token" "only a public address is taken"
done
echo "ok   the URL: Slack takes hooks.slack.com only; generic takes https with an ASCII host and no user, '..' or fragment; plain http only on 127.0.0.1"

# The generic format sends to the stand-in with a query string.
answers '[{"status": 204, "body": ""}]'
ns s8 NOTIFY_FORMAT=generic WEBHOOK_URL="http://127.0.0.1:$port/hook?token=$token"
if [[ "$rc" != 0 || "$(requests)" != 1 ]] || leaked s8; then bad "generic send with a query: exit $rc"; show s8
else echo "ok   send: generic format to a URL with a query, 204 is sent"; fi

rc=0; /usr/bin/python3 -I "$client" > /dev/null 2>&1 || rc=$?
[[ "$rc" == 2 ]] || bad "notify_webhook.py with no mode: exit $rc; expected 2"
rc=0; /usr/bin/python3 -I "$client" post > /dev/null 2>&1 || rc=$?
[[ "$rc" == 2 ]] || bad "notify_webhook.py post: exit $rc; expected 2"
echo "ok   a usage error is exit 2"

# ---------------------------------------------- the workflow's steps, as written
ws="$work/ws"; wrt="$work/wrt"; wf_sha=0123456789abcdef0123456789abcdef01234567
mkdir -p "$ws/.ci-helpers-scripts/.git" "$wrt" "$work/hostile" "$work/home"
cp -R "$root/scripts" "$ws/.ci-helpers-scripts/scripts"
cp "$root/toolchain-pins.env" "$root/scanner-pins.env" "$ws/.ci-helpers-scripts/"
echo "$wf_sha" > "$ws/.ci-helpers-scripts/.git/HEAD"
: > "$work/iso.out"
( cd "$ws" && env -i PATH=/usr/bin:/bin HOME="$work/home" WF_SHA="$wf_sha" RUNNER_TEMP="$wrt" \
    GITHUB_OUTPUT="$work/iso.out" /bin/sh -e "$work/isolate.sh" ) > "$work/iso.log" 2>&1 \
  || { bad "the isolate step failed"; show iso; }
wlib="$(sed -n 's/^lib=//p' "$work/iso.out" | tail -n 1)"; lib_hash="$(sed -n 's/^hash=//p' "$work/iso.out" | tail -n 1)"
for tool in python3 python curl wget git sed; do
  printf '#!/bin/sh\necho "%s" >> "%s"\nexit 97\n' "$tool" "$work/hostile.calls" > "$work/hostile/$tool"
  chmod +x "$work/hostile/$tool"
done
: > "$work/hostile.calls"
# wstep <case> <script> [NAME=value ...]: a step's run script under
# the step's shell with the step's env keys and nothing of this shell's.
wstep() {
  local c="$1" which="$2" k sh=/bin/sh; shift 2
  local -a envs=()
  [[ "$which" != gate ]] || sh=/bin/bash  # the gate step is shell: bash
  while IFS= read -r k; do envs+=("$k="); done < "$work/$which.env"
  : > "$work/$c.out"; : > "$work/stub.api"; : > "$work/other.api"
  rc=0
  ( cd "$ws" && env -i PATH="$work/hostile:/usr/bin:/bin" HOME="$work/home" CI=true GITHUB_ACTIONS=true \
      "${envs[@]}" LIB="$wlib" LIB_HASH="$lib_hash" RUNNER_TEMP="$wrt" DECOY_SECRET=decoy-value \
      HTTPS_PROXY="http://127.0.0.1:$other_port" HTTP_PROXY="http://127.0.0.1:$other_port" \
      GITHUB_OUTPUT="$work/$c.out" "${base[@]}" "$@" "$sh" -e "$work/$which.sh" ) > "$work/$c.log" 2>&1 || rc=$?
}
wstep g1 gate STATUS=failure FORMAT=slack HAVE_WEBHOOK=false
if [[ "$rc" != 0 ]] || ! grep -q "configured=false" "$work/g1.out" || ! grep -q "::notice::no webhook_url" "$work/g1.log"; then
  bad "the gate with no webhook: exit $rc"; show g1
else echo "ok   the workflow's gate with no webhook writes a notice, configured=false, and passes"; fi
wstep g2 gate STATUS=failure FORMAT=slack HAVE_WEBHOOK=true
if [[ "$rc" != 0 ]] || ! grep -q "configured=true" "$work/g2.out"; then bad "the gate with a webhook: exit $rc"; show g2
else echo "ok   the workflow's gate with a webhook says configured=true"; fi
wstep g3 gate STATUS=always FORMAT=slack HAVE_WEBHOOK=false
if [[ "$rc" != 1 ]]; then bad "the gate takes status always: exit $rc"; show g3
else echo "ok   the workflow's gate refuses a status it does not know, webhook or not"; fi

answers '[{"status": 200}]'
: > "$work/hostile.calls"
wstep w1 send WEBHOOK_URL="$hook"
if [[ "$rc" != 0 || "$(sed -n 's/^sent=//p' "$work/w1.out")" != true || "$(requests)" != 1 ]]; then
  bad "the send step: exit $rc, $(requests) request(s)"; show w1
elif [[ -s "$work/hostile.calls" || -s "$work/other.api" ]]; then
  bad "the send step ran something of the caller's PATH or used a proxy"
elif leaked w1 || grep -q -F decoy-value "$work/w1.log" "$work/w1.out"; then
  bad "the send step: the URL or another variable is in the output"; show w1
else echo "ok   the workflow's send step sends from the clean environment, through no proxy and nothing of the caller's PATH"; fi
wstep w2 send WEBHOOK_URL="$hook" LIB_HASH=1111111111111111111111111111111111111111111111111111111111111111
if [[ "$rc" != 1 || "$(requests)" != 0 ]] || ! grep -q "changed since it was verified" "$work/w2.log"; then
  bad "the send step with another library hash: exit $rc"; show w2
else echo "ok   the workflow's send step runs nothing from a library copy that changed"; fi
( cd "$ws" && env -i PATH=/usr/bin:/bin HOME="$work/home" LIB_0="$wlib" LIB_1="" /bin/sh -e "$work/release.sh" ) \
  > "$work/rel.log" 2>&1 || { bad "the release step failed"; show rel; }
if [[ -e "$wlib" ]]; then bad "the release step left the library copy"; fi

if [[ "$fail" != 0 ]]; then exit 1; fi
echo "ok: notify verdicts: the wiring, the body, the URL rules and a send to a stand-in webhook"
