#!/usr/bin/env bash
# SCRIPT: script_env_gate_test.sh
# DESCRIPTION: Every file in scripts/*.sh that is started as a program
#              unsets the functions and the variable names it inherited
#              (tests/deploy_script_env.py), so a new script cannot miss it.
#              An upper-case name it keeps is unset too, unless
#              tests/script_env_inputs.txt lists it as an input the caller
#              passes in (PATH, a workflow `env:` entry, a secret).
#              The only files left out are the ones a script sources:
#              unsetting functions there would remove the caller's own.
#              Then the opening lines of each script run with a function
#              exported for every command the scripts call and for the
#              builtins: none runs, none is left, and inherit_errexit is
#              off, as it is on a bash that never entered posix mode.
# USAGE: bash tests/script_env_gate_test.sh
#        BASH32=/bin/bash bash tests/script_env_gate_test.sh   (macOS, bash 3.2)
# ENVIRONMENT:
#   BASH32  The bash that runs the opening lines (default: /bin/bash).
# ----------------------------------------------------
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
sh="${BASH32:-/bin/bash}"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
fail=0
rc=0
bad() { echo "FAIL $*"; fail=1; }
show() { sed 's/^/     | /' "$work/$1.log"; }
checker="$root/tests/deploy_script_env.py"

# Sourced, never started: no shebang, and a script names each after `.`.
sourced=(fastlane_run.sh lib_path.sh)

# Every line that sources a file, in the scripts and the workflows.
grep -rhE '^[[:space:]]*(\.|source) ' "$root/scripts" "$root/.github" > "$work/source-lines" || true

started=()
for s in "$root"/scripts/*; do
  name="${s##*/}"
  [[ -f "$s" ]] || continue
  if [[ "$name" != *.sh ]]; then
    # A shell program under another name would not be read below.
    case "$(head -n 1 "$s")" in
      '#!'*sh|'#!'*'sh '*) bad "$name starts a shell but is not named *.sh: this gate reads scripts/*.sh" ;;
    esac
    continue
  fi
  if [[ " ${sourced[*]} " == *" $name "* ]]; then
    if [[ "$(head -n 1 "$s")" == '#!'* ]]; then
      bad "$name is listed as sourced but has a shebang: take it off the list"
    elif ! grep -qF -- "/$name\"" "$work/source-lines"; then
      bad "$name is listed as sourced but nothing sources it"
    elif grep -qxF 'POSIXLY_CORRECT=1' "$s"; then
      bad "$name is sourced and unsets functions: that removes the caller's own"
    fi
    continue
  fi
  started+=("$s")
  python3 "$checker" "$s" > /dev/null 2> "$work/static.err" || { bad "$(sed 's/^FAIL //' "$work/static.err")"; }
done
[[ ${#started[@]} -ge 50 ]] || bad "premise: ${#started[@]} scripts found in scripts/; expected 50 or more"
[[ "$fail" != 0 ]] || echo "ok   ${#started[@]} scripts unset the functions and the names they inherited (static)"

# The static check can fail: a copy without one opening line, one that no
# longer unsets a name it assigns, and one that unsets a name it never
# assigns are each refused.
sample="$root/scripts/install_trivy.sh"
refused() {  # refused <label> <sed expression> [line to append]
  # The line is appended by printf: BSD sed (macOS) takes `$a` text only
  # after a backslash and a newline.
  { sed -e "$2" "$sample"; [[ $# -lt 3 ]] || printf '%s\n' "$3"; } > "$work/sample.sh"
  if cmp -s "$sample" "$work/sample.sh"; then
    bad "premise: '$2' changed nothing in ${sample##*/}"
  elif python3 "$checker" "$work/sample.sh" > /dev/null 2>&1; then
    bad "premise: the static check passes ${sample##*/} $1"
  else
    echo "ok   the static check refuses ${sample##*/} $1"
  fi
}
refused "without the posix mode line" '/^POSIXLY_CORRECT=1$/d'
refused "without the loop over inherited functions" '/^set -f; for fn in /d'
refused "without the inherit_errexit line" '/^shopt -u inherit_errexit /d'
refused "with one of its names not unset" 's/^unset -v actual /unset -v /'
refused "with a name it never assigns unset" 's/^unset -v actual /unset -v actual never_assigned /'
refused "with a name assigned only in a one-line function body" '' 'f2() { zz=1; }'
refused "with a name assigned only by getopts" '' 'getopts ab zz'
refused 'with a name assigned only by ${name:=}' '' ': "${zz:=1}"'
refused "with a name assigned only in (( ))" '' '(( zz += 1 ))'
refused "with a name assigned only by read with no option" '' 'read zz < /dev/null || :'
refused "with a name assigned only as an array element" '' 'zz[0]=1'

# Upper-case names: one the script keeps must be unset or listed as an input
# in tests/script_env_inputs.txt; an input must not be unset. A name set for
# one command only, or only exported, needs neither.
judged() {  # judged <ok|refused> <label> <inputs line> <sed expression> [line to append]
  printf '%s\n' "$3" > "$work/inputs.txt"
  { sed -e "$4" "$sample"; [[ $# -lt 5 ]] || printf '%s\n' "$5"; } > "$work/sample.sh"
  if python3 "$checker" --inputs "$work/inputs.txt" "$work/sample.sh" > /dev/null 2> "$work/judged.err"; then
    got=ok
  else
    got=refused
  fi
  if [[ "$got" == "$1" ]]; then
    echo "ok   the static check: $1 ${sample##*/} $2"
  else
    bad "the static check: $got, not $1, ${sample##*/} $2: $(cat "$work/judged.err")"
  fi
}
judged refused "with an upper-case name it keeps and neither unsets nor lists" '' '' 'ZZ_NAME=1'
judged refused "with an upper-case name it exports and neither unsets nor lists" '' '' 'export ZZ_NAME=1'
judged refused "with an upper-case local it neither unsets nor lists" '' '' 'f2() { local ZZ_NAME; }'
judged refused "with an upper-case name kept by a chain of assignments" '' '' 'zz=1 ZZ_NAME=2'
judged refused "with an upper-case name assigned only by read" '' '' 'read -r ZZ_NAME < /dev/null || :'
judged refused 'with an upper-case name assigned only by ${NAME:=}' '' '' ': "${ZZ_NAME:=1}"'
judged refused "with an upper-case name assigned only by for" '' '' 'for ZZ_NAME in a; do :; done'
judged refused "with an upper-case name assigned only by read with no option" '' '' 'while read ZZ_NAME; do :; done < /dev/null'
judged refused "with an upper-case name assigned only by mapfile with no option" '' '' 'mapfile ZZ_NAME < /dev/null'
judged refused "with an upper-case name assigned only as an array element" '' '' 'ZZ_NAME[0]=1'
judged refused "with an upper-case name assigned only by let" '' '' 'let ZZ_NAME=1'
judged refused "with an upper-case name assigned after a quoted <<" '' '' "echo '<<EOF'
ZZ_NAME=1"
judged refused "with an upper-case name assigned after a shift in (( ))" '' '' "(( actual = 1<<actual ))
ZZ_NAME=1"
judged ok "with an upper-case name only in a here-document" '' '' 'cat <<EOF
ZZ_NAME=1
EOF'
judged ok "with an upper-case name only in a quoted here-document" '' '' "cat <<'EOF'
ZZ_NAME=1
EOF"
judged refused "with an input it unsets" 'sample.sh ZZ_NAME' \
  's/^unset -v actual /unset -v actual ZZ_NAME /' 'ZZ_NAME="${ZZ_NAME:-1}"'
judged refused "with an input listed that it never assigns" 'sample.sh ZZ_NAME' ''
judged refused "with a lower-case name in the inputs list" 'sample.sh zz_name' '' 'zz_name=1'
judged refused "with an upper-case name unset only after its export" '' '' 'export ZZ_NAME=1
unset -v ZZ_NAME'
# An export before the unset lines, as `export LC_ALL=C` once stood: the
# later `unset -v LC_ALL` emptied the script's own value.
awk '/^unset -v actual / && !done { print "export ZZ_NAME=1"; done = 1 } { print }' "$sample" \
  | sed 's/^unset -v actual /unset -v actual ZZ_NAME /' > "$work/sample.sh"
if python3 "$checker" --inputs /dev/null "$work/sample.sh" > /dev/null 2>&1; then
  bad "premise: the static check passes ${sample##*/} with an export before the unset of that name"
else
  echo "ok   the static check refuses ${sample##*/} with an export before the unset of that name"
fi
judged refused "with a name unset only after its declare" '' '' 'declare zz=1
unset -v zz'
judged ok "with an upper-case name it unsets first" '' \
  's/^unset -v actual /unset -v actual ZZ_NAME /' 'ZZ_NAME=1'
judged ok "with an upper-case input it lists and keeps" 'sample.sh ZZ_NAME' '' 'ZZ_NAME="${ZZ_NAME:-1}"'
judged ok "with PATH listed as an input and extended" 'sample.sh PATH' '' 'PATH="/opt/bin:$PATH"'
judged ok "with an upper-case name set for one command only" '' '' 'ZZ_NAME=1 true'
judged ok "with an upper-case name only exported" '' '' 'export ZZ_NAME'
judged ok "with an upper-case name only in a quoted string" '' '' 'echo "kept (ZZ_NAME=1)"'
judged ok "with an upper-case export only in a quoted string" '' '' 'echo "run: export ZZ_NAME=1; read -r ZZ_OTHER"'

# Every script the inputs list names is one this gate checks.
while read -r listed _; do
  [[ -z "$listed" || "$listed" == '#'* ]] && continue
  [[ " ${started[*]##*/} " == *" $listed "* ]] || bad "tests/script_env_inputs.txt lists $listed, which is not a started script in scripts/"
done < "$root/tests/script_env_inputs.txt"

# The opening lines of each script, as written in it, then a probe.
fn_env=()  # fn_setup fills it
real_path="/usr/bin:/bin"
# shellcheck source=/dev/null
. "$root/tests/deploy_env_cases.sh"
fn_setup "${started[@]}"

head_of() {  # head_of <script> > its lines up to `set -euo pipefail`
  awk '{ print } $0 == "set -euo pipefail" { found = 1; exit } END { exit !found }' "$1"
}
# Every exported function names $work/fn.calls, and nothing else in the
# environment of the probe does.
# shellcheck disable=SC2016 # the probe expands it
printf 'case "$(/usr/bin/env)" in *"%s"*) echo "a function is still exported"; exit 7 ;; esac\n' "$work/fn.calls" > "$work/probe"
cat >> "$work/probe" <<'PROBE'
if [[ -n "$(compgen -A function)" ]]; then echo "a function is left: $(compgen -A function)"; exit 8; fi
if shopt -q inherit_errexit 2>/dev/null; then echo "inherit_errexit is on"; exit 9; fi
sub() { false | true; return 0; }
out="$(sub; echo reached)"
[[ "$out" == reached ]] || { echo "a command substitution stopped at a failed pipeline"; exit 6; }
echo probe-end
PROBE

# Premise: the same lines without the posix mode line run the caller's
# `unset`, and without the inherit_errexit line leave it on where this bash
# does that after posix mode (4.4 and later; 3.2
# has no such option).
head_of "$sample" > "$work/head.sh" || { echo "FAIL premise: no opening lines in ${sample##*/}" >&2; exit 1; }
{ grep -v -x -F 'POSIXLY_CORRECT=1' "$work/head.sh"; cat "$work/probe"; } > "$work/run.sh"
( env -i PATH="$real_path" "${fn_env[@]}" "$sh" "$work/run.sh" || true ) > /dev/null 2>&1
[[ -s "$work/fn.calls" ]] || { echo "FAIL premise: the opening lines out of posix mode ran none of the caller's functions" >&2; exit 1; }
: > "$work/fn.calls"
# shellcheck disable=SC2016 # $BASH_VERSION is for the bash under test
ver="$("$sh" -c 'echo "$BASH_VERSION"')"
if "$sh" -c 'POSIXLY_CORRECT=1; unset -v POSIXLY_CORRECT; shopt -q inherit_errexit' > /dev/null 2>&1; then
  { grep -v '^shopt -u inherit_errexit ' "$work/head.sh"; cat "$work/probe"; } > "$work/run.sh"
  prc=0; env -i PATH="$real_path" "$sh" "$work/run.sh" > "$work/premise.log" 2>&1 || prc=$?
  [[ "$prc" == 9 ]] || { echo "FAIL premise: without the inherit_errexit line the probe exits $prc, not 9" >&2; exit 1; }
  echo "ok   premise: posix mode leaves inherit_errexit on in bash $ver"
else
  echo "ok   bash $ver does not leave inherit_errexit on after posix mode; the line changes nothing here"
fi

ran=0
for s in "${started[@]}"; do
  name="${s##*/}"
  head_of "$s" > "$work/head.sh" || { bad "$name: no 'set -euo pipefail' line"; continue; }
  cat "$work/head.sh" "$work/probe" > "$work/run.sh"
  : > "$work/fn.calls"
  rc=0; env -i PATH="$real_path" "${fn_env[@]}" "$sh" "$work/run.sh" > "$work/head.log" 2>&1 || rc=$?
  if [[ -s "$work/fn.calls" ]]; then
    bad "$name: the function the caller exported as $(tr '\n' ' ' < "$work/fn.calls")ran in its opening lines"
  elif [[ "$rc" != 0 || "$(tail -n 1 "$work/head.log")" != probe-end ]]; then
    bad "$name: after its opening lines, with ${#fn_env[@]} functions exported by the caller: exit $rc"; show head
  else
    ran=$((ran + 1))
  fi
done
[[ "$ran" != "${#started[@]}" ]] \
  || echo "ok   the opening lines of $ran scripts leave none of the ${#fn_env[@]} functions the caller exported, and inherit_errexit off"

if [[ "$fail" != 0 ]]; then
  echo "script_env_gate_test: FAILED"
  exit 1
fi
echo "script_env_gate_test: all checks passed"
