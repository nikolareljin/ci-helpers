#!/usr/bin/env bash
# Guards: rule ids with levels (error|warn|off), level resolution, reporting
# (GitHub annotations or plain text), a summary table and the exit status.
#
# Level of a rule, first match wins:
#   1. --rule-level id=level      (guards_parse_args / guards_set_rule_level)
#   2. .wp-guards.yml rules: map  (guards_load_config)
#   3. WP_GUARDS_RULE_LEVELS="id=level,id=level"   (set by CI wrappers)
#   4. --level level              (guards_parse_args / guards_set_level)
#   5. .wp-guards.yml level:
#   6. WP_GUARDS_LEVEL
#   7. the default given to guards_rule_register
# A per-rule level from any source beats every global level.
#
# bash 3.2: no associative arrays. State lives in indexed arrays and
# newline-delimited "id=level" strings.

_GUARDS_IDS=()
_GUARDS_DEFAULTS=()
_GUARDS_RESULTS=()
_GUARDS_CLI_LEVEL=""
_GUARDS_CLI_RULES=""
_GUARDS_FILE_LEVEL=""
_GUARDS_FILE_RULES=""
_GUARDS_REPO_ROOT=""
GUARDS_REST=()

# Usage: _guards_err <message...>; usage error on stderr. The message quotes
# values from .wp-guards.yml, which the checked repository may hold, so it
# goes through guards_clean.
_guards_err() { echo "[guards] $(guards_clean "$*" 0)" >&2; }

# Usage: _guards_lower <text>; prints the text in lower case.
_guards_lower() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }

# Usage: _guards_trim <text>; prints the text without surrounding whitespace.
_guards_trim() {
  local s="$1"
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "$s"
}

# Usage: guards_valid_level <level>; returns 0 for error, warn or off.
guards_valid_level() {
  case "${1:-}" in error|warn|off) return 0 ;; esac
  return 1
}

# Usage: _guards_valid_id <id>; lower-case letters, digits, '.', '_', '-'.
_guards_valid_id() {
  [[ "${1:-}" =~ ^[a-z0-9][a-z0-9._-]*$ ]]
}

# Usage: _guards_index <id>; prints the rule's index; returns 1 if unknown.
_guards_index() {
  local i
  for ((i = 0; i < ${#_GUARDS_IDS[@]}; i++)); do
    if [[ "${_GUARDS_IDS[$i]}" == "$1" ]]; then echo "$i"; return 0; fi
  done
  return 1
}

# Usage: _guards_lookup <id> <list>; prints the level for id from an
# "id=level" newline list; the last entry wins. Returns 1 if absent.
_guards_lookup() {
  local id="$1" list="$2" line found=""
  while IFS= read -r line; do
    [[ "${line%%=*}" == "$id" ]] && found="${line#*=}"
  done <<< "$list"
  [[ -n "$found" ]] || return 1
  printf '%s' "$found"
}

# Usage: _guards_pair <source> <id=level>; prints the normalized pair.
# Returns: 2 when the pair is malformed or the level is not error|warn|off.
_guards_pair() {
  local src="$1" pair="$2" id level
  if [[ "$pair" != *=* ]]; then
    _guards_err "$src: expected id=level, got '$pair'"; return 2
  fi
  id="$(_guards_trim "${pair%%=*}")"
  level="$(_guards_lower "$(_guards_trim "${pair#*=}")")"
  if ! _guards_valid_id "$id"; then
    _guards_err "$src: invalid rule id '$id'"; return 2
  fi
  if ! guards_valid_level "$level"; then
    _guards_err "$src: invalid level '$level' for $id (use error, warn or off)"; return 2
  fi
  printf '%s=%s' "$id" "$level"
}

# Usage: guards_reset; forgets every rule, result and level setting.
guards_reset() {
  _GUARDS_IDS=(); _GUARDS_DEFAULTS=(); _GUARDS_RESULTS=()
  _GUARDS_CLI_LEVEL=""; _GUARDS_CLI_RULES=""
  _GUARDS_FILE_LEVEL=""; _GUARDS_FILE_RULES=""
  _GUARDS_REPO_ROOT=""
  GUARDS_REST=()
}

# Usage: guards_rule_register <id> <default_level>
# Returns: 0 registered; 2 invalid id, invalid level or id already registered.
guards_rule_register() {
  local id="${1:-}" level
  level="$(_guards_lower "${2:-}")"
  if ! _guards_valid_id "$id"; then _guards_err "invalid rule id '$id'"; return 2; fi
  if ! guards_valid_level "$level"; then
    _guards_err "invalid default level '${2:-}' for $id (use error, warn or off)"; return 2
  fi
  if _guards_index "$id" >/dev/null; then _guards_err "rule already registered: $id"; return 2; fi
  _GUARDS_IDS+=("$id"); _GUARDS_DEFAULTS+=("$level"); _GUARDS_RESULTS+=("")
}

# Usage: guards_set_level <level>; the command-line global level.
# Returns: 0; 2 when the level is not error|warn|off.
guards_set_level() {
  local level
  level="$(_guards_lower "${1:-}")"
  if ! guards_valid_level "$level"; then
    _guards_err "--level: invalid level '${1:-}' (use error, warn or off)"; return 2
  fi
  _GUARDS_CLI_LEVEL="$level"
}

# Usage: guards_set_rule_level <id=level>; a command-line per-rule level.
# Returns: 0; 2 when malformed.
guards_set_rule_level() {
  local pair
  pair="$(_guards_pair "--rule-level" "${1:-}")" || return 2
  _GUARDS_CLI_RULES="${_GUARDS_CLI_RULES}${pair}"$'\n'
}

# Usage: guards_parse_args "$@"; takes --level X, --level=X, --rule-level id=X,
# --rule-level=id=X and --config FILE; everything else lands in GUARDS_REST.
# A FILE that starts with '-' is refused; --config=FILE takes any name.
# Returns: 0; 2 on a missing value, an invalid level or such a FILE.
guards_parse_args() {
  GUARDS_REST=()
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --level|--rule-level|--config)
        if [[ $# -lt 2 ]]; then _guards_err "$1 needs a value"; return 2; fi
        # --level and --rule-level refuse such a value as a bad level.
        if [[ "$1" == --config ]]; then guards_require_value "$@" || return 2; fi
        case "$1" in
          --level) guards_set_level "$2" || return 2 ;;
          --rule-level) guards_set_rule_level "$2" || return 2 ;;
          --config) guards_load_config "$2" || return 2 ;;
        esac
        shift 2 ;;
      --level=*) guards_set_level "${1#*=}" || return 2; shift ;;
      --rule-level=*) guards_set_rule_level "${1#*=}" || return 2; shift ;;
      --config=*) guards_load_config "${1#*=}" || return 2; shift ;;
      *) GUARDS_REST+=("$1"); shift ;;
    esac
  done
}

# Usage: guards_require_value "$@"   (inside an option loop, with $1 the option)
# Checks that the option in $1 has a value after it, and that the value does
# not start with '-': `--main-file --help` and `--slug --dir x` are a missing
# value, not a file named --help or a slug named --dir. An empty value passes.
# For an option whose value may start with '-' (a password) call
# require_value (lib/help.sh), which checks only that a value follows.
# Returns: 0; 2 when $1 is the last argument or the value starts with '-'.
# Output: stderr "<script>: <option> needs a value" on 2, with the refused
# value through guards_clean.
guards_require_value() {
  local me opt="${1:-option}"
  me="$(basename "${0:-script}")"
  if [[ $# -lt 2 ]]; then echo "$me: $opt needs a value" >&2; return 2; fi
  case "$2" in
    -*) echo "$me: $opt needs a value, and '$(guards_clean "$2")' starts with '-'" >&2; return 2 ;;
  esac
  return 0
}

# Usage: guards_set_repo_root <dir>; the repository root named on the command
# line (--repo-root), which guards_file_prefix then uses alone.
# Returns: 0; 2 when <dir> is empty or no directory.
guards_set_repo_root() {
  local root="${1:-}"
  if [[ -z "$root" || ! -d "$root" ]]; then
    _guards_err "--repo-root is not a directory: $root"; return 2
  fi
  case "$root" in /*) ;; *) root="$PWD/$root" ;; esac
  _GUARDS_REPO_ROOT="$root"
}

# Usage: _guards_under <dir> <root>; prints <dir> relative to <root>: nothing
# when they are equal. Both absolute. Returns 1 when <dir> is not in <root>.
_guards_under() {
  local dir="$1" root="$2"
  # '/' as the root: every absolute path is under it.
  [[ "$dir" == / ]] || dir="${dir%/}"
  root="${root%/}"
  if [[ "$dir" == "$root" || ( -z "$root" && "$dir" == / ) ]]; then return 0; fi
  case "$dir" in "$root"/*) printf '%s' "${dir#"$root"/}"; return 0 ;; esac
  return 1
}

# Usage: guards_file_prefix <dir> [fallback-root...]; prints the path of
# <dir> (the plugin directory) relative to the repository root, without a
# final '/': nothing when <dir> is the root. A guard puts it before the
# plugin-relative path it hands to guards_fail, so `file=` in an annotation
# names the file in the repository: `plugins/my-plugin/readme.txt`, not
# `readme.txt`.
# The root is the first of these that holds <dir>: GITHUB_WORKSPACE, then
# each <fallback-root> (a guard that has always named files from the current
# directory passes "$PWD"). After guards_set_repo_root it is that directory
# alone. Paths are compared as given and, when both exist, with symlinks
# resolved. A <dir> in none of them gives no prefix.
# Returns: 0; 2 when <dir> is empty or not in the --repo-root directory.
guards_file_prefix() {
  local dir="${1:-}" root dir_phys="" root_phys rel
  if [[ -z "$dir" ]]; then _guards_err "guards_file_prefix: no directory"; return 2; fi
  shift
  case "$dir" in /*) ;; *) dir="$PWD/$dir" ;; esac
  if [[ -d "$dir" ]]; then dir_phys="$(cd -P -- "$dir" 2>/dev/null && pwd -P)" || dir_phys=""; fi
  for root in "$_GUARDS_REPO_ROOT" "${GITHUB_WORKSPACE:-}" "$@"; do
    [[ -n "$root" ]] || continue
    # A relative GITHUB_WORKSPACE names no directory a path can be compared to.
    case "$root" in /*) ;; *) continue ;; esac
    if rel="$(_guards_under "$dir" "$root")"; then printf '%s' "$rel"; return 0; fi
    if [[ -n "$dir_phys" && -d "$root" ]]; then
      root_phys="$(cd -P -- "$root" 2>/dev/null && pwd -P)" || root_phys=""
      if [[ -n "$root_phys" ]] && rel="$(_guards_under "$dir_phys" "$root_phys")"; then
        printf '%s' "$rel"; return 0
      fi
    fi
    if [[ -n "$_GUARDS_REPO_ROOT" ]]; then
      _guards_err "--repo-root $root does not hold $dir"; return 2
    fi
  done
  return 0
}

# Usage: guards_repo_file <prefix> <path>; prints <path> (relative to the
# plugin directory) as a path from the repository root: <prefix>/<path> with
# '.' parts dropped and 'x/..' pairs resolved by name, so --changelog
# ../CHANGELOG.md under plugins/my-plugin is plugins/CHANGELOG.md.
# With an empty prefix (the plugin is the root, or outside it), and for an
# absolute or empty path, the path is printed unchanged.
guards_repo_file() {
  local prefix="${1:-}" path="${2:-}" rest part out=""
  case "$path" in ''|/*) printf '%s' "$path"; return 0 ;; esac
  if [[ -z "$prefix" ]]; then printf '%s' "$path"; return 0; fi
  rest="$prefix/$path"
  while [[ -n "$rest" ]]; do
    part="${rest%%/*}"
    if [[ "$rest" == */* ]]; then rest="${rest#*/}"; else rest=""; fi
    case "$part" in
      ''|.) ;;
      ..)
        if [[ -z "$out" || "${out##*/}" == .. ]]; then
          out="${out:+$out/}.."
        elif [[ "$out" == */* ]]; then
          out="${out%/*}"
        else
          out=""
        fi ;;
      *) out="${out:+$out/}$part" ;;
    esac
  done
  printf '%s' "${out:-.}"
}

# Usage: _guards_unquote <value>; strips one pair of surrounding quotes.
_guards_unquote() {
  local v="$1"
  if [[ "$v" =~ ^\"(.*)\"$ || "$v" =~ ^\'(.*)\'$ ]]; then v="${BASH_REMATCH[1]}"; fi
  printf '%s' "$v"
}

# Usage: guards_load_config [file]; reads a flat .wp-guards.yml:
#   level: warn
#   rules:
#     dist.size: error
# Default file: .wp-guards.yml in the current directory; a missing default
# file is not an error. Other top-level keys are ignored.
# Returns: 0; 2 when a named file is missing or a line under rules: or the
# level: value is invalid.
guards_load_config() {
  local file="${1:-}" explicit=1 line content key value in_rules=0 n=0 pair
  if [[ -z "$file" ]]; then file=".wp-guards.yml"; explicit=0; fi
  if [[ ! -f "$file" ]]; then
    if [[ $explicit -eq 1 ]]; then _guards_err "config not found: $file"; return 2; fi
    return 0
  fi
  _GUARDS_FILE_LEVEL=""; _GUARDS_FILE_RULES=""
  while IFS= read -r line || [[ -n "$line" ]]; do
    n=$((n + 1))
    line="${line%$'\r'}"
    # A comment starts with '#' at the line start or after whitespace.
    content="$(printf '%s' "$line" | sed -e 's/^#.*//' -e 's/[[:space:]]#.*//')"
    [[ -z "$(_guards_trim "$content")" ]] && continue
    if [[ "$content" =~ ^[[:space:]] ]]; then
      [[ $in_rules -eq 1 ]] || continue
      key="$(_guards_trim "${content%%:*}")"
      value="$(_guards_unquote "$(_guards_trim "${content#*:}")")"
      if [[ "$content" != *:* ]]; then
        _guards_err "$file:$n: expected 'id: level' under rules:"; return 2
      fi
      pair="$(_guards_pair "$file:$n" "$(_guards_unquote "$key")=$value")" || return 2
      _GUARDS_FILE_RULES="${_GUARDS_FILE_RULES}${pair}"$'\n'
      continue
    fi
    in_rules=0
    key="$(_guards_trim "${content%%:*}")"
    value="$(_guards_unquote "$(_guards_trim "${content#*:}")")"
    case "$key" in
      level)
        value="$(_guards_lower "$value")"
        if ! guards_valid_level "$value"; then
          _guards_err "$file:$n: invalid level '$value' (use error, warn or off)"; return 2
        fi
        _GUARDS_FILE_LEVEL="$value" ;;
      rules)
        if [[ -n "$value" ]]; then
          _guards_err "$file:$n: rules: must be a map on the following lines"; return 2
        fi
        in_rules=1 ;;
    esac
  done < "$file"
}

# Usage: guards_level <id>; prints the resolved level (see the header).
# Returns: 0; 2 when the rule is unknown or an env value is invalid.
guards_level() {
  local id="${1:-}" i v item pair env_rules="" env_level
  if ! i="$(_guards_index "$id")"; then _guards_err "unknown rule: $id"; return 2; fi
  # The env values are checked even when a higher source decides, so a typo
  # in a CI wrapper is refused instead of hidden by a --level.
  if [[ -n "${WP_GUARDS_RULE_LEVELS:-}" ]]; then
    while IFS= read -r item; do
      item="$(_guards_trim "$item")"
      [[ -z "$item" ]] && continue
      pair="$(_guards_pair "WP_GUARDS_RULE_LEVELS" "$item")" || return 2
      env_rules="${env_rules}${pair}"$'\n'
    done <<< "$(printf '%s' "$WP_GUARDS_RULE_LEVELS" | tr ',' '\n')"
  fi
  env_level=""
  if [[ -n "${WP_GUARDS_LEVEL:-}" ]]; then
    env_level="$(_guards_lower "$(_guards_trim "$WP_GUARDS_LEVEL")")"
    if ! guards_valid_level "$env_level"; then
      _guards_err "WP_GUARDS_LEVEL: invalid level '$WP_GUARDS_LEVEL' (use error, warn or off)"; return 2
    fi
  fi
  if v="$(_guards_lookup "$id" "$_GUARDS_CLI_RULES")"; then echo "$v"; return 0; fi
  if v="$(_guards_lookup "$id" "$_GUARDS_FILE_RULES")"; then echo "$v"; return 0; fi
  if v="$(_guards_lookup "$id" "$env_rules")"; then echo "$v"; return 0; fi
  if [[ -n "$_GUARDS_CLI_LEVEL" ]]; then echo "$_GUARDS_CLI_LEVEL"; return 0; fi
  if [[ -n "$_GUARDS_FILE_LEVEL" ]]; then echo "$_GUARDS_FILE_LEVEL"; return 0; fi
  if [[ -n "$env_level" ]]; then echo "$env_level"; return 0; fi
  echo "${_GUARDS_DEFAULTS[$i]}"
}

# Usage: _guards_gh_escape <text> [prop]; escapes for a workflow command.
_guards_gh_escape() {
  local s="$1"
  s="${s//%/%25}"; s="${s//$'\r'/%0D}"; s="${s//$'\n'/%0A}"
  if [[ -n "${2:-}" ]]; then s="${s//:/%3A}"; s="${s//,/%2C}"; fi
  printf '%s' "$s"
}

# Usage: guards_clean <text> [max]; prints the text as it may go to a CI log:
# control and non-ASCII bytes become '?', '::' becomes ':?' and '##[' becomes
# '##?', cut to <max> characters (default 80; 0: no limit). For a value read
# from untrusted input (a file name, a header value) in a message: it cannot
# be or start a GitHub workflow command ('::name::', or '##[name]' anywhere
# in a line).
# The byte range ' -~', not [:print:]: busybox tr takes no class with -c.
guards_clean() {
  local s max="${2:-80}"
  s="$(printf '%s' "${1:-}" | LC_ALL=C tr -c ' -~' '?')" || s=""
  s="${s//::/:?}"
  s="${s//##\[/##?}"
  [[ "$max" =~ ^[0-9]+$ ]] || max=80
  if [[ $max -gt 0 ]]; then s="${s:0:$max}"; fi
  printf '%s' "$s"
}

# Usage: guards_clean_e <text> [max]; guards_clean, with every backslash
# doubled. For a value in a message printed by `echo -e` (log_info, log_warn,
# log_error in lib/logging.sh): there '\n\x3a\x3aerror\x3a\x3ax', which
# guards_clean leaves alone, prints a line that starts with '::error::'.
guards_clean_e() {
  # tr: BSD sed ends its output with a newline the text does not have.
  guards_clean "$@" | sed 's/\\/\\\\/g' | tr -d '\n'
}

# Usage: guards_typed_e <text>; the text with every backslash doubled and
# nothing else changed, so `echo -e` (log_info, log_warn, log_error) prints
# it as it was typed. For a value the caller of the script wrote, such as a
# command: printf "a\nb" is then shown on one line. Not for untrusted text:
# that is guards_clean_e.
guards_typed_e() {
  local s
  # sed, not ${s//...}: bash versions differ on a backslash in a replacement.
  # The x keeps a final newline of the text through the substitution.
  s="$(printf '%sx' "${1:-}" | sed 's/\\/\\\\/g')"
  printf '%s' "${s%x}"
}

# Usage: _guards_token; prints a new stop-commands token when GITHUB_ACTIONS
# is set, else nothing.
_guards_token() {
  [[ -n "${GITHUB_ACTIONS:-}" ]] || return 0
  _guards_random
}

# Usage: _guards_random; prints 32 random hex digits (a weaker value without
# od or /dev/urandom).
_guards_random() {
  local token
  token="$(od -An -N16 -tx1 /dev/urandom 2>/dev/null | tr -d ' \n')" || token=""
  [[ "$token" =~ ^[0-9a-f]{32}$ ]] || token="guards$$x$RANDOM$RANDOM$RANDOM$RANDOM"
  printf '%s' "$token"
}

# Usage: _guards_neutral <prefix> [token] [end] < text; prints stdin so that
# no line is a workflow command: a CR before the LF is dropped, any other CR
# starts a new line, every line starts with '<prefix>: ', '##[' becomes '##?'
# and the last line ends with a newline. With a token the lines sit between
# '::stop-commands::<token>' and '::<token>::', and both are printed only
# when there is at least one line.
# With <end>, reading stops at a line equal to it, and an empty line right
# before it is not printed: guards_run_untrusted writes '\n<end>\n' when the
# command returns, so the wait is for the command, not for a process it left
# running with the pipe open.
# A bash loop, not awk: mawk reads a pipe in blocks, so the output of a
# running tool would show only when the tool ends.
_guards_neutral() {
  local p="$1: " token="${2:-}" end="${3:-}" line cr=$'\r' nl open=0 held=0
  nl=$'\n'"$p"
  while IFS= read -r line || [[ -n "$line" ]]; do
    if [[ -n "$end" ]]; then
      if [[ "$line" == "$end" ]]; then held=0; break; fi
      # An empty line waits for the next one: it may be the one before <end>.
      if [[ -z "$line" && $held -eq 0 ]]; then held=1; continue; fi
    fi
    if [[ $open -eq 0 ]]; then
      open=1
      [[ -z "$token" ]] || printf '::stop-commands::%s\n' "$token"
    fi
    if [[ $held -eq 1 ]]; then
      printf '%s\n' "$p"
      if [[ -n "$line" ]]; then held=0; else continue; fi
    fi
    # Tested first: a substitution on every line halves the throughput.
    case "$line" in *"$cr"*) line="${line%"$cr"}"; line="${line//$cr/$nl}" ;; esac
    case "$line" in *'##['*) line="${line//##\[/##?}" ;; esac
    printf '%s%s\n' "$p" "$line"
  done
  # The input ended without <end> (the command's shell was killed).
  if [[ $held -eq 1 ]]; then
    [[ $open -eq 1 || -z "$token" ]] || printf '::stop-commands::%s\n' "$token"
    open=1
    printf '%s\n' "$p"
  fi
  [[ $open -eq 0 || -z "$token" ]] || printf '::%s::\n' "$token"
  return 0
}

# Usage: guards_log_untrusted <prefix> <file>...; prints the files (output of
# a tool that ran on untrusted input) on stderr so that no line is a GitHub
# workflow command: a CR before the LF is dropped, any other CR starts a new
# line, every line starts with '<prefix>: ', '##[' becomes '##?', and when
# GITHUB_ACTIONS is set the block sits between '::stop-commands::<token>' and
# '::<token>::', with a new random token per call. The closing token is on a
# line of its own: after a log without a final newline it would otherwise sit
# on the log's last line, behind the prefix, and commands would stay off for
# the rest of the job.
# A missing, unreadable or empty file is skipped; nothing is printed when all
# are. The prefix is letters, digits, space, '.', '_' and '-'.
# Returns: 0; 2 on a bad prefix.
guards_log_untrusted() {
  local prefix="${1:-}" token="" f
  local files=()
  if [[ ! "$prefix" =~ ^[A-Za-z0-9][A-Za-z0-9\ ._-]*$ ]]; then
    _guards_err "guards_log_untrusted: bad prefix '$(guards_clean "$prefix")'"; return 2
  fi
  shift
  for f in "$@"; do
    if [[ -f "$f" && -r "$f" && -s "$f" ]]; then files+=("$f"); fi
  done
  [[ ${#files[@]} -gt 0 ]] || return 0
  token="$(_guards_token)"
  [[ -z "$token" ]] || printf '::stop-commands::%s\n' "$token" >&2
  # One call per file: each ends its last line with a newline, so neither the
  # next file nor the caller's next line is glued to untrusted text.
  for f in "${files[@]}"; do
    _guards_neutral "$prefix" < "$f" 2>/dev/null
  done >&2 || true
  [[ -z "$token" ]] || printf '\n::%s::\n' "$token" >&2
  return 0
}

# Usage: guards_run_untrusted [--keep-stdout] <prefix> <command> [args...]
# Runs the command (a program or a shell function) and prints its stdout and
# stderr on stderr, line by line while it runs, the way guards_log_untrusted
# prints a file: '<prefix>: ' before every line, CR as a line end, '##[' as
# '##?', and in Actions between '::stop-commands::<token>' and '::<token>::'.
# A command that prints nothing adds no line. stdin is the caller's.
# --keep-stdout: the command's stdout is left alone (for `> file` or `$(...)`)
# and only its stderr is printed that way.
# Live, not captured to a file and replayed: a run that hangs shows where it
# stopped, and a cancelled job keeps what was printed.
# The command runs in a subshell, with `set -e` as the caller has it; its
# output is a pipe, not a terminal. --keep-stdout uses file descriptor 3.
# The call returns when the command does. A process it left in the background
# is not waited for; what that prints later is not shown, and its next write
# to the pipe fails.
# Returns: the command's exit code; 2 on a bad prefix or no command.
guards_run_untrusted() {
  local keep=0 prefix token end had_e=0 rc=0
  local st=()
  if [[ "${1:-}" == "--keep-stdout" ]]; then keep=1; shift; fi
  prefix="${1:-}"
  if [[ ! "$prefix" =~ ^[A-Za-z0-9][A-Za-z0-9\ ._-]*$ ]]; then
    _guards_err "guards_run_untrusted: bad prefix '$(guards_clean "$prefix")'"; return 2
  fi
  shift
  if [[ $# -eq 0 ]]; then _guards_err "guards_run_untrusted: no command"; return 2; fi
  token="$(_guards_token)"
  # The command's subshell writes this line when it exits, and the reader
  # stops there. Without it the pipeline ends only when every process the
  # command started has closed the pipe: `server & run-tests` would hold the
  # caller until the server stops.
  end="guards-end-$(_guards_random)"
  # errexit is off for the pipeline: with it a failing command would end the
  # caller before its code is read from PIPESTATUS. The command's subshell
  # gets errexit back, in a subshell of its own: the brace group around it
  # writes <end> also when errexit ended the command. Not an EXIT trap: bash
  # 3.2 runs none for a brace group in a pipeline, and on an errexit exit
  # bash 5 runs it after it restored the redirections, so on the wrong fd.
  case "$-" in *e*) had_e=1 ;; esac
  set +e
  if [[ $keep -eq 1 ]]; then
    {
      { ( [[ $had_e -eq 0 ]] || set -e; "$@" ); rc=$?; printf '\n%s\n' "$end" >&2; exit "$rc"; } 2>&1 1>&3 3>&- \
        | _guards_neutral "$prefix" "$token" "$end" >&2 3>&-
      st=("${PIPESTATUS[@]}")
    } 3>&1
  else
    { ( [[ $had_e -eq 0 ]] || set -e; "$@" ); rc=$?; printf '\n%s\n' "$end" >&2; exit "$rc"; } 2>&1 \
      | _guards_neutral "$prefix" "$token" "$end" >&2
    st=("${PIPESTATUS[@]}")
  fi
  [[ $had_e -eq 0 ]] || set -e
  return "${st[0]:-1}"
}

# Usage: guards_pass <id>; records a pass unless the rule already failed.
# Returns: 0; 2 when the rule is unknown.
guards_pass() {
  local i
  if ! i="$(_guards_index "${1:-}")"; then _guards_err "unknown rule: ${1:-}"; return 2; fi
  [[ -z "${_GUARDS_RESULTS[$i]}" ]] && _GUARDS_RESULTS[$i]="pass"
  return 0
}

# Usage: guards_fail <id> <message> [file] [line]; records and reports a
# failure at the rule's level. An off rule prints nothing and is not a failure.
# Output: GITHUB_ACTIONS=true: '::error file=F,line=L,title=id::message' or
# '::warning ...'; otherwise 'ERROR [id] F:L: message' or 'WARN ...' on one
# line, with control characters as '?' and '##[' as '##?'. stdout.
# Returns: 0; 2 when the rule is unknown or a level setting is invalid.
guards_fail() {
  local id="${1:-}" msg="${2:-}" file="${3:-}" line="${4:-}" i level props cmd where
  if ! i="$(_guards_index "$id")"; then _guards_err "unknown rule: $id"; return 2; fi
  level="$(guards_level "$id")" || return 2
  [[ "$level" == "off" ]] && return 0
  _GUARDS_RESULTS[$i]="fail"
  if [[ "${GITHUB_ACTIONS:-}" == "true" ]]; then
    cmd="error"; [[ "$level" == "warn" ]] && cmd="warning"
    props=""
    [[ -n "$file" ]] && props="file=$(_guards_gh_escape "$file" p)"
    [[ -n "$file" && -n "$line" ]] && props="$props,line=$(_guards_gh_escape "$line" p)"
    props="${props:+$props,}title=$(_guards_gh_escape "$id" p)"
    echo "::$cmd $props::$(_guards_gh_escape "$msg")"
  else
    # One line whatever the values hold: a file name with a newline must not
    # start a line of its own, and '##[' is a workflow command anywhere in a
    # line. A runner also sees this branch from inside a container that was
    # not handed GITHUB_ACTIONS.
    msg="${msg//[[:cntrl:]]/?}"; msg="${msg//##\[/##?}"
    file="${file//[[:cntrl:]]/?}"; file="${file//##\[/##?}"
    line="${line//[[:cntrl:]]/?}"; line="${line//##\[/##?}"
    where=""
    [[ -n "$file" ]] && where="$file${line:+:$line}: "
    if [[ "$level" == "warn" ]]; then
      echo "WARN [$id] $where$msg"
    else
      echo "ERROR [$id] $where$msg"
    fi
  fi
}

# Usage: guards_summary; prints the rule | level | result table, appends it as
# Markdown to GITHUB_STEP_SUMMARY when set, and warns about a --rule-level or
# config entry naming no registered rule.
# Result: pass, fail, off, or 'not run' for a rule never checked.
# Returns: 1 when an error-level rule failed; 2 on an invalid level setting;
# else 0 (warn failures never block).
guards_summary() {
  local i id level result status=0 line md
  local n=${#_GUARDS_IDS[@]}
  local levels=() results=()
  for ((i = 0; i < n; i++)); do
    id="${_GUARDS_IDS[$i]}"
    level="$(guards_level "$id")" || return 2
    result="${_GUARDS_RESULTS[$i]:-not run}"
    [[ "$level" == "off" ]] && result="off"
    [[ "$level" == "error" && "$result" == "fail" ]] && status=1
    levels+=("$level"); results+=("$result")
  done
  while IFS= read -r line; do
    [[ -z "$line" ]] && continue
    _guards_index "${line%%=*}" >/dev/null || echo "WARN level set for unknown rule: ${line%%=*}"
  done <<< "${_GUARDS_CLI_RULES}${_GUARDS_FILE_RULES}"
  printf '%-32s %-6s %s\n' "rule" "level" "result"
  for ((i = 0; i < n; i++)); do
    printf '%-32s %-6s %s\n' "${_GUARDS_IDS[$i]}" "${levels[$i]}" "${results[$i]}"
  done
  if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
    md=$'| rule | level | result |\n| --- | --- | --- |\n'
    for ((i = 0; i < n; i++)); do
      md="${md}| \`${_GUARDS_IDS[$i]}\` | ${levels[$i]} | ${results[$i]} |"$'\n'
    done
    printf '%s\n' "$md" >> "$GITHUB_STEP_SUMMARY" || _guards_err "cannot write GITHUB_STEP_SUMMARY"
  fi
  return "$status"
}
