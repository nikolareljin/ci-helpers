#!/usr/bin/env bash
# SCRIPT: deploy_env_cases.sh
# DESCRIPTION: Sourced by the *_deploy_verdicts.sh tests: what a deploy or
#              install script does with variables and functions its caller
#              exported.
#
#   own_reached < <env record>   The lower-case names in the record.
#   fn_setup <script>...         Sets fn_env: one exported function per
#                                command these scripts call, and per builtin.
#   fn_premise <script> <mode> [NAME=value ...]
#                                These cases can fail on this script.
#   fn_case <case> <label> [env record ...]
#                                Judges a run that got fn_env.
#
# NEEDS: of the test that sources it: $root, $work, $real_path, an fn_env
#        array, $rc after a run, bad and show.
# ----------------------------------------------------
# shellcheck disable=SC2154 # root, work, real_path and rc are the sourcing test's

# own_reached < <env record>: the lower-case names in it. An empty record
# is reported too, and the callers report a missing one: neither shows
# that nothing reached the tool. `_` is the shell's own.
own_reached() {
  local line seen=0
  while IFS= read -r line; do
    seen=1
    line="${line%%=*}"
    if [[ "$line" != _ && "$line" =~ ^[a-z_][a-z0-9_]*$ ]]; then printf '%s ' "$line"; fi
  done
  [[ "$seen" == 1 ]] || printf '(an empty record) '
}

# A caller's `export -f rsync` reaches a script as an entry of its
# environment, and bash runs that function in place of rsync. fn_env holds
# one such entry per name, in the encoding /bin/bash exports with. A
# function that runs records its name and kills the script.
fn_builtins=(set unset compgen export trap command builtin exec eval echo printf read local declare cd pwd test exit
  return shift umask type hash kill wait true false source)
fn_cmd_env=()
fn_setup() {
  local key name s
  local -a names
  key="$(env -i /bin/bash -c 'probe() { :; }; export -f probe; exec /usr/bin/env' | sed -n 's/^\([^=]*probe[^=]*\)=() *{.*/\1/p')"
  [[ "$key" == *probe* ]] || { echo "FAIL premise: /bin/bash exports a function in no form this test reads" >&2; exit 1; }
  # What the scripts call by name (tests/secret_script_tools.py), and what
  # that reading misses: a name in an array or behind `command -v`.
  names=(rsync ssh ssh-keygen tar python3 curl sha256sum shasum rm cat mkdir chmod find wc tr sed cut uname mv cp
    dirname grep sort head tail id mktemp ldd env)
  for s in "$@"; do
    while IFS= read -r name; do names+=("$name"); done < <(python3 "$root/tests/secret_script_tools.py" < "$s")
  done
  fn_cmd_env=()
  while IFS= read -r name; do
    [[ " ${fn_builtins[*]} " == *" $name "* ]] || fn_cmd_env+=("$(fn_entry "$key" "$name")")
  done < <(printf '%s\n' "${names[@]}" | LC_ALL=C sort -u)
  [[ ${#fn_cmd_env[@]} -ge 30 ]] || { echo "FAIL premise: ${#fn_cmd_env[@]} command names to export as functions; expected 30 or more" >&2; exit 1; }
  fn_env=("${fn_cmd_env[@]}")
  for name in "${fn_builtins[@]}"; do fn_env+=("$(fn_entry "$key" "$name")"); done
  : > "$work/fn.calls"
}
fn_entry() {  # fn_entry <key of probe> <name>
  # shellcheck disable=SC2016 # $$ is for the script that imports the function
  printf '%s=() {  /usr/bin/printf "%%s\\n" %s >> "%s"; /bin/kill -KILL $$\n}' "${1/probe/$2}" "$2" "$work/fn.calls"
}

# fn_premise <script> <mode> [NAME=value ...]: these cases can fail. A copy
# of the script without its first lines runs a command the caller exported
# as a function, and a copy that only stays out of posix mode runs one too:
# the caller's `unset`.
fn_premise() {
  local s="$1" mode="$2" copy="$work/fn-copy.sh"; shift 2
  # shellcheck disable=SC2016 # the script's line, as written
  grep -v -x -F -e 'POSIXLY_CORRECT=1' -e 'unset -f unset set compgen' \
    -e 'set -f; for fn in $(compgen -A function); do unset -f -- "$fn"; done' "$s" > "$copy"
  : > "$work/fn.calls"
  ( env -i PATH="$real_path" "${fn_cmd_env[@]}" "$@" /bin/bash "$copy" ${mode:+"$mode"} || true ) > /dev/null 2>&1
  [[ -s "$work/fn.calls" ]] \
    || { echo "FAIL premise: ${s##*/} without its first lines ran none of the caller's functions; these cases cannot fail" >&2; exit 1; }
  grep -v -x -F 'POSIXLY_CORRECT=1' "$s" > "$copy"
  : > "$work/fn.calls"
  ( env -i PATH="$real_path" "${fn_env[@]}" "$@" /bin/bash "$copy" ${mode:+"$mode"} || true ) > /dev/null 2>&1
  [[ -s "$work/fn.calls" ]] \
    || { echo "FAIL premise: ${s##*/} out of posix mode ran none of the caller's functions; these cases cannot fail" >&2; exit 1; }
  : > "$work/fn.calls"
}

# fn_case <case> <label> [env record ...]: after a run with fn_env. The run
# passed, no function ran, and none is in the environment of a child.
fn_case() {
  local c="$1" label="$2"; shift 2
  if [[ -s "$work/fn.calls" ]]; then
    bad "$label: the function the caller exported as $(tr '\n' ' ' < "$work/fn.calls")ran"
  elif [[ "$rc" != 0 ]]; then
    bad "$label with ${#fn_env[@]} functions exported by the caller: exit $rc"; show "$c"
  elif [[ $# -gt 0 ]] && grep -q -F -- "$work/fn.calls" "$@"; then
    bad "$label: a function the caller exported is in the environment of a child"
  else
    echo "ok   $label: none of the ${#fn_env[@]} functions the caller exported runs or reaches a child"
  fi
  : > "$work/fn.calls"
}
