#!/usr/bin/env bash
# SCRIPT: preflight.sh
# DESCRIPTION: Run every check CI would have run, locally, before pushing.
# USAGE: bash scripts/preflight.sh [--quick] [--stack <name>] [--docker] [--skip-security|--security-only] [--list]
#
# PARAMETERS:
#   --quick           Skip build/assemble steps. Tests and lint still run. The
#                     iOS stack is skipped entirely: its analyze and test belong
#                     to the flutter stack for the same directory, so the build
#                     is all it does.
#                     This is what the pre-push hook uses.
#   --stack <name>    Check one stack only, instead of every stack detected.
#                     Repeatable. One of: flutter gradle ios node python django
#                     go rust php make.
#   --docker          Reproduce CI in containers via the ci_*.sh runners, using
#                     the images pinned in lib/ci_defaults.sh. Slower and closer
#                     to CI. The default runs on the host, which is what makes
#                     this fast enough to sit in a git hook.
#   --skip-security   Skip the secret / dependency scan.
#   --security-only   Run only the secret / dependency scan (`./dev scan`). No
#                     stack is needed.
#   --list            Print the stacks that would run (after --stack) and exit.
#   --dir <path>      Project directory (default: the repository root).
#   -h, --help        Show this help message.
#
#   A repo may pin exactly what runs with a `.preflight` file at its root:
#   one "<stack> <dir>" per line, # comments allowed. When present it replaces
#   autodetection, which is how a repo excludes a helper directory that merely
#   happens to contain a package.json.
#
# EXIT_CODES:
#   0  Every check that ran passed.
#   1  At least one check failed, or run with CI=true (preflight is local only).
#   2  Bad arguments, or an unknown --stack.
#   3  No stack could be detected in this directory.
#
# ENVIRONMENT:
#   PREFLIGHT_NO_INSTALL=1  Do not install a missing gitleaks or foxguard (the
#                           pinned releases, into ~/.cache/script-helpers).
# EXAMPLE:
#   bash scripts/preflight.sh                  # everything, on the host
#   bash scripts/preflight.sh --quick          # what pre-push runs
#   bash scripts/preflight.sh --stack flutter --docker
# ----------------------------------------------------
set -uo pipefail

# Deliberately not `set -e`: preflight runs every check and reports all the
# failures, rather than stopping at the first one. A developer fixing three
# things wants to see three things.


SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT_HELPERS_DIR="${SCRIPT_HELPERS_DIR:-$(cd "$SCRIPT_DIR/.." && pwd)}"

# shellcheck source=/dev/null
source "$SCRIPT_HELPERS_DIR/helpers.sh"
shlib_import help logging os foxguard gitleaks safe_rm

QUICK=false
USE_DOCKER=false
SKIP_SECURITY=false
SECURITY_ONLY=false
LIST_ONLY=false
PROJECT_DIR=""
declare -a WANTED_STACKS=()

while [[ $# -gt 0 ]]; do
  case "$1" in
    --quick) QUICK=true; shift ;;
    --docker) USE_DOCKER=true; shift ;;
    --no-docker) USE_DOCKER=false; shift ;;   # accepted for symmetry with ci_*.sh
    --skip-security) SKIP_SECURITY=true; shift ;;
    --security-only) SECURITY_ONLY=true; shift ;;
    --list) LIST_ONLY=true; shift ;;
    # No `set -e` here, so a failed `shift 2` on a trailing flag would leave
    # $1 in place and loop forever. Check for the value first.
    --stack) [[ $# -ge 2 ]] || { echo "--stack needs a value" >&2; exit 2; }
             WANTED_STACKS+=("$2"); shift 2 ;;
    --dir) [[ $# -ge 2 ]] || { echo "--dir needs a value" >&2; exit 2; }
           PROJECT_DIR="$2"; shift 2 ;;
    -h|--help) show_help "${BASH_SOURCE[0]}"; exit 0 ;;
    *) echo "Unknown arg: $1" >&2; exit 2 ;;
  esac
done

# After the options, so -h/--help and a bad argument answer the same in CI
# as anywhere; nothing above runs a check.
if [[ "${CI:-}" == "true" ]]; then
  echo "This script is intended for local use only." >&2
  echo "In CI, run the checks directly - preflight exists to replace CI, not to run inside it." >&2
  exit 1
fi

if [[ -z "$PROJECT_DIR" ]]; then
  PROJECT_DIR="$(git rev-parse --show-toplevel 2>/dev/null || pwd)"
fi
[[ -d "$PROJECT_DIR" ]] || { log_error "preflight: not a directory: $PROJECT_DIR"; exit 2; }
cd "$PROJECT_DIR" || exit 2
# Absolute from here on. A relative --dir sub was left as "sub" after this cd,
# so every later "$PROJECT_DIR/$dir" -- the iOS pubspec check, in_dir, the
# runner arguments -- resolved to sub/sub/... from inside sub and skipped or
# failed a valid nested project. The runners happened to survive because they
# re-anchor a relative path on the git root; nothing else did.
PROJECT_DIR="$(pwd)"

KNOWN_STACKS="flutter gradle ios node python django go rust php make"
for s in "${WANTED_STACKS[@]+"${WANTED_STACKS[@]}"}"; do
  [[ " $KNOWN_STACKS " == *" $s "* ]] || {
    log_error "preflight: unknown stack '$s'. Known: $KNOWN_STACKS"
    exit 2
  }
done

# ---------------------------------------------------------------------------
# Detection
#
# A repo can be more than one stack at once, and in this fleet several are: an
# Android app under android/ plus a Python host under host/, a Flutter app under
# mobile/ plus a Go CLI. Detecting a list of (stack, directory) pairs rather
# than one winner at the root is exactly what lets this replace a multi-job CI
# workflow with one command.
#
# Emits "<stack>\t<dir>" lines, <dir> relative to the project root.
# ---------------------------------------------------------------------------

# Directories that hold someone else's code or this build's output.
_is_pruned() {
  case "$1" in
    */node_modules/*|*/build/*|*/.git/*|*/vendor/*|*/.dart_tool/*|*/.gradle/*|*/target/*|*/venv/*|*/.venv/*) return 0 ;;
  esac
  return 1
}

# A path the repository itself ignores is not a project: a stale local copy left
# beside the real one is the common case. Only git knows, so ask it -- and treat
# every other outcome as "not ignored", because failing open detects one project
# too many, while failing closed silently drops a real one.
#
# Note it consults the index, so a file force-added under an ignored directory
# still reports "not ignored" and is still detected. That is the behaviour we
# want: the repository tracks it, so it is ours. Do not add --no-index.
_is_git_ignored() {
  [[ "${_PREFLIGHT_IN_GIT_REPO:-}" == "1" ]] || return 1
  git -C "$PROJECT_DIR" check-ignore -q -- "$1" 2>/dev/null
}

# Someone else's repository, nested inside this one. A submodule is *tracked*,
# so `check-ignore` correctly answers "not ignored" and `_is_pruned` does not
# name it -- yet its contents are upstream code this gate must never lint, test
# or install into. Left detected, the pre-push hook builds a virtualenv inside
# the submodule working tree and installs upstream's dependencies, which dirties
# the superproject and fails on code that is not ours.
#
# A submodule worktree has `.git` as a *file* (a gitdir pointer), where an
# ordinary repository has a directory -- so this needs no subprocess.
_is_submodule_path() {
  local d="${1#./}"
  d="$(dirname "$d")"
  while [[ -n "$d" && "$d" != "." && "$d" != "/" ]]; do
    [[ -f "$PROJECT_DIR/$d/.git" ]] && return 0
    d="$(dirname "$d")"
  done
  return 1
}

# True when this project is inside a git work tree. Resolved once: the answer
# cannot change during a run, and asking per marker doubled the git calls.
_preflight__detect_git() {
  _PREFLIGHT_IN_GIT_REPO=0
  command -v git >/dev/null 2>&1 || return 0
  git -C "$PROJECT_DIR" rev-parse --is-inside-work-tree >/dev/null 2>&1 &&
    _PREFLIGHT_IN_GIT_REPO=1
  return 0
}

# Is <key> a key of the top-level JSON object in <file>?
#
# A substring grep for '"workspaces"' also matches it as a value -- a
# `"keywords": ["monorepo", "workspaces"]` would declare a workspace that does
# not exist, and every sibling package would then be dropped from the gate
# without a word. Tracking brace depth costs one awk and removes the class.
#
# POSIX awk only: no gensub, no length(array), no \s. Escaped quotes inside
# strings are removed first so they cannot be read as delimiters.
_preflight__has_top_level_key() {
  local file="$1" key="$2"
  [[ -f "$file" ]] || return 1
  awk -v k="$key" '
    {
      line = $0; gsub(/\\"/, "", line)
      n = length(line)
      for (i = 1; i <= n; i++) {
        c = substr(line, i, 1)
        if (instr) {
          if (c == "\"") { instr = 0; closed = 1 } else cur = cur c
          continue
        }
        if (c == "\"") { instr = 1; cur = ""; strdepth = depth; closed = 0; continue }
        # A string followed by a colon is a key, and its depth is where it began
        # -- which is why depth is read at the string, not at end of line. A
        # compact one-line object is back to depth 0 by then.
        if (closed && c == ":") { if (strdepth == 1 && cur == k) found = 1; closed = 0 }
        else if (c != " " && c != "\t") closed = 0
        if (c == "{" || c == "[") depth++
        else if (c == "}" || c == "]") depth--
      }
    }
    END { exit found ? 0 : 1 }
  ' "$file" 2>/dev/null
}

# Does <file> declare a Cargo workspace?
#
# `[workspace]` may be indented (cargo accepts it) and must not be matched
# inside a multi-line string. Anchoring on a whole line that is exactly the
# table header, optionally followed by a comment, covers both.
_preflight__has_cargo_workspace() {
  local file="$1"
  [[ -f "$file" ]] || return 1
  awk '
    /^[ \t]*\[workspace\][ \t]*(#.*)?$/ { found = 1 }
    END { exit found ? 0 : 1 }
  ' "$file" 2>/dev/null
}

# Does the project at <outer> actually build the one at <inner>?
#
# Only true where the outer project's own build system is told about the inner
# one. A workspace root does install and test its members, so checking both runs
# the same tests twice. Nothing else does: a directory merely containing another
# is not a build relationship, and treating it as one is how sibling projects
# disappear from the gate entirely.
#
# Deliberately loose for node and rust: it asks whether the outer declares a
# workspace at all, not whether the inner matches its globs. Glob membership is
# the stricter test, but every workspace in this fleet nests its members, so the
# looser rule keeps behaviour identical for them while fixing everything else.
_preflight__owns() {
  local stack="$1" outer="$2" inner="$3" root
  # A build relationship needs containment first.
  [[ "$outer" != "$inner" ]] || return 1
  if [[ "$outer" == "." ]]; then
    root="$PROJECT_DIR"
  else
    case "$inner" in "$outer"/*) ;; *) return 1 ;; esac
    root="$PROJECT_DIR/$outer"
  fi
  case "$stack" in
    node)
      # npm and yarn declare members in package.json; pnpm uses its own file,
      # and four of this fleet's five workspaces use only the latter.
      [[ -f "$root/pnpm-workspace.yaml" ]] && return 0
      _preflight__has_top_level_key "$root/package.json" workspaces && return 0
      return 1
      ;;
    rust)
      _preflight__has_cargo_workspace "$root/Cargo.toml" && return 0
      return 1
      ;;
    *)
      # python, go, php, flutter, gradle, ios: no construct by which a project
      # at the root builds a sibling directory. Go modules in particular are
      # independent build units however they are nested.
      return 1
      ;;
  esac
}

# The Makefile make would read in <dir>, in make's own order, or nothing.
_preflight__makefile() {
  local f
  for f in GNUmakefile makefile Makefile; do
    [[ -f "$1/$f" ]] && { printf '%s\n' "$1/$f"; return 0; }
  done
  return 0
}

# Does <makefile> define a `test` target? A rule line that names it, alone or
# with other targets ("test test-bash32:"), or "test::"; not an assignment
# such as "test := x", "test ::= x" or "test :::= x".
_preflight__has_make_test() {
  awk '
    /^[^\t#][^:=]*:([^=]|$)/ {
      c = index($0, ":")
      if (substr($0, c) ~ /^:+=/) next
      n = split(substr($0, 1, c - 1), t, /[ \t]+/)
      for (i = 1; i <= n; i++) if (t[i] == "test") found = 1
    }
    END { exit found ? 0 : 1 }
  ' "$1" 2>/dev/null
}

detect_stacks() {
  local marker dir
  local -a pairs=() flutter_dirs=()

  _preflight__detect_git

  while IFS= read -r marker; do
    _is_pruned "$marker" && continue
    _is_submodule_path "$marker" && continue
    _is_git_ignored "$marker" && continue
    dir="$(dirname "$marker")"; dir="${dir#./}"; [[ -n "$dir" ]] || dir="."
    case "$(basename "$marker")" in
      pubspec.yaml)                       pairs+=("flutter	$dir"); flutter_dirs+=("$dir") ;;
      gradlew|settings.gradle|settings.gradle.kts) pairs+=("gradle	$dir") ;;
      package.json)                       pairs+=("node	$dir") ;;
      pyproject.toml|setup.py|requirements.txt|requirements-dev.txt) pairs+=("python	$dir") ;;
      manage.py)                          pairs+=("django	$dir") ;;
      go.mod)                             pairs+=("go	$dir") ;;
      Cargo.toml)                         pairs+=("rust	$dir") ;;
      composer.json)                      pairs+=("php	$dir") ;;
    esac
  done < <(find . -maxdepth 3 -type f \
             \( -name pubspec.yaml -o -name gradlew -o -name 'settings.gradle' \
                -o -name 'settings.gradle.kts' -o -name package.json \
                -o -name pyproject.toml -o -name setup.py -o -name requirements.txt \
                -o -name requirements-dev.txt -o -name manage.py \
                -o -name go.mod -o -name Cargo.toml -o -name composer.json \) 2>/dev/null | sort)

  # iOS. Detected from a Flutter project that has an ios/ directory, and from a
  # Podfile. The stack directory is the Flutter project root rather than the
  # ios/ folder itself, because that is what ci_ios.sh takes as its --workdir.
  # Without this, `preflight` on a Mac demanded the Android SDK and never once
  # invoked Xcode, while ci_ios.sh sat in the library with no caller at all.
  local fdir podfile pdir_ios
  for fdir in "${flutter_dirs[@]+"${flutter_dirs[@]}"}"; do
    [[ -n "$fdir" ]] || continue
    [[ -d "$fdir/ios" ]] && pairs+=("ios	$fdir")
  done
  while IFS= read -r podfile; do
    _is_pruned "$podfile" && continue
    # The same three filters as the marker loop above. Applying them to one loop
    # and not the other let a gitignored stale copy back in as an ios project,
    # and an ios check is an Xcode build -- the slowest step in the run.
    _is_submodule_path "$podfile" && continue
    _is_git_ignored "$podfile" && continue
    pdir_ios="$(dirname "$podfile")"; pdir_ios="${pdir_ios#./}"
    [[ -n "$pdir_ios" ]] || pdir_ios="."
    # A Podfile lives in the ios/ folder; the project it belongs to is above it.
    if [[ "$(basename "$pdir_ios")" == "ios" ]]; then
      pdir_ios="$(dirname "$pdir_ios")"; pdir_ios="${pdir_ios#./}"
      [[ -n "$pdir_ios" ]] || pdir_ios="."
    fi
    pairs+=("ios	$pdir_ios")
  done < <(find . -maxdepth 4 -type f -name Podfile 2>/dev/null | sort)

  # make: a Makefile with a `test` target at the root, only when no other
  # stack was found anywhere (a shell library). Any project runner wins, so a
  # repository that already had a stack is checked exactly as before, and a
  # Makefile that calls into android/ or tool/ does not run those tests twice.
  # --stack make asks for it explicitly, beside any other stack.
  local mk
  if [[ ${#pairs[@]} -eq 0 || " ${WANTED_STACKS[*]-} " == *" make "* ]]; then
    mk="$(_preflight__makefile "$PROJECT_DIR")"
    [[ -n "$mk" ]] && _preflight__has_make_test "$mk" && pairs+=("make	.")
  fi

  # Deduplicate, then drop two kinds of redundant project:
  #
  #  * A Gradle project inside a Flutter app. A Flutter repo's android/ tree is
  #    built by `flutter build`, not by a second Gradle pass; running both
  #    doubles the slowest step for no extra coverage.
  #  * A same-stack project nested inside another. A Cargo workspace member, or
  #    a package inside an npm workspace, is built by its root - checking both
  #    runs the same tests twice.
  local pair stack pdir other odir ostack skip
  local -a seen=() kept=()
  for pair in "${pairs[@]+"${pairs[@]}"}"; do
    case " ${seen[*]-} " in *" $pair "*) continue ;; esac
    seen+=("$pair")
    stack="${pair%%	*}"; pdir="${pair#*	}"
    skip=0
    if [[ "$stack" == "gradle" ]]; then
      for other in "${flutter_dirs[@]-}"; do
        [[ -n "$other" ]] || continue
        # Only the Gradle tree *belonging to* this Flutter app. This condition
        # used to include `"$other" == "."`, which with an app at the repository
        # root dropped every Gradle project anywhere in the tree -- a standalone
        # wear/ or automotive/ module was never built and the run still passed.
        # That is the same defect the same-stack pass below was fixed for.
        [[ "$pdir" == "$other" ]] && { skip=1; break; }
        if [[ "$other" == "." ]]; then
          # Everything is under the root, so containment alone proves nothing;
          # a Flutter app at the root owns android/ and nothing else.
          [[ "$pdir" == "android" || "$pdir" == android/* ]] && { skip=1; break; }
        elif [[ "$pdir" == "$other"/* ]]; then
          skip=1; break
        fi
      done
    fi
    [[ "$skip" -eq 1 ]] && continue
    kept+=("$pair")
  done

  for pair in "${kept[@]-}"; do
    [[ -n "$pair" ]] || continue
    stack="${pair%%	*}"; pdir="${pair#*	}"
    skip=0
    # A Django project is checked by the django stack (ci_django.sh), not by
    # pytest as well: its requirements.txt also marks it python.
    if [[ "$stack" == "python" ]]; then
      case " ${kept[*]} " in *" django	$pdir "*) continue ;; esac
    fi
    for other in "${kept[@]+"${kept[@]}"}"; do
      ostack="${other%%	*}"; odir="${other#*	}"
      [[ "$ostack" == "$stack" && "$odir" != "$pdir" ]] || continue
      # Drop $pdir only when $odir's build system genuinely builds it. This
      # used to also drop every project of the stack whenever one sat at the
      # root, which silently removed sibling projects from the gate.
      if _preflight__owns "$stack" "$odir" "$pdir"; then skip=1; break; fi
    done
    [[ "$skip" -eq 1 ]] && continue
    printf '%s\n' "$pair"
  done
}

# A repo may pin exactly what preflight checks with a `.preflight` file at its
# root: one "<stack> <dir>" per line, blank lines and # comments ignored. When
# present it is authoritative, because autodetection cannot tell a project that
# CI built from a helper directory that merely contains a package.json.
read_preflight_config() {
  local file="$PROJECT_DIR/.preflight" stack dir
  [[ -f "$file" ]] || return 1
  # `|| [[ -n "$stack" ]]` keeps a last line that has no trailing newline:
  # read returns non-zero for it even though it filled the variables.
  while read -r stack dir _ || [[ -n "$stack" ]]; do
    [[ -n "$stack" ]] || continue
    [[ "$stack" == \#* ]] && continue
    [[ " $KNOWN_STACKS " == *" $stack "* ]] || {
      log_error ".preflight: unknown stack '$stack'"
      return 2
    }
    printf '%s\t%s\n' "$stack" "${dir:-.}"
  done < "$file"
}

DETECTED=()
CONFIGURED=false
if [[ -f "$PROJECT_DIR/.preflight" ]]; then
  # Captured rather than read from a process substitution, whose exit status
  # is lost: a misspelled stack used to be dropped silently, with every line
  # before it still run.
  PREFLIGHT_CONFIG="$(read_preflight_config)" || exit 2
  while IFS= read -r line; do [[ -n "$line" ]] && DETECTED+=("$line"); done <<< "$PREFLIGHT_CONFIG"
  [[ ${#DETECTED[@]} -gt 0 ]] || { log_error "preflight: .preflight is present but lists no usable projects"; exit 2; }
  CONFIGURED=true
else
  while IFS= read -r line; do [[ -n "$line" ]] && DETECTED+=("$line"); done < <(detect_stacks)
fi

# --stack filters the detected pairs rather than replacing them, so the
# directory a stack lives in is still discovered rather than assumed to be root.
PAIRS=()
if [[ ${#WANTED_STACKS[@]} -gt 0 ]]; then
  for pair in "${DETECTED[@]-}"; do
    [[ -n "$pair" ]] || continue
    for s in "${WANTED_STACKS[@]+"${WANTED_STACKS[@]}"}"; do
      [[ "${pair%%	*}" == "$s" ]] && { PAIRS+=("$pair"); break; }
    done
  done
  if [[ ${#PAIRS[@]} -eq 0 ]]; then
    log_error "preflight: --stack ${WANTED_STACKS[*]} requested, but none was detected in $PROJECT_DIR"
    exit 3
  fi
else
  PAIRS=("${DETECTED[@]-}")
fi

if [[ "$LIST_ONLY" == "true" ]]; then
  if [[ ${#DETECTED[@]} -eq 0 ]]; then
    echo "No stack detected in $PROJECT_DIR"
    exit 3
  fi
  # PAIRS, not DETECTED: --list shows what --stack selects; preflight.ps1 -List does the same.
  printf '%s\n' "${PAIRS[@]+"${PAIRS[@]}"}"
  exit 0
fi

if [[ "$SKIP_SECURITY" == "true" && "$SECURITY_ONLY" == "true" ]]; then
  echo "--skip-security and --security-only cannot be combined" >&2
  exit 2
fi

# One private directory per run (mktemp -d, mode 700), removed on any exit, so
# an interrupted step leaves nothing under $TMPDIR. Made after the options, so
# --help and --list need no temp space.
_pf_tmp="$(mktemp -d "${TMPDIR:-/tmp}/preflight.XXXXXX" 2>/dev/null)" && [[ -n "$_pf_tmp" && -d "$_pf_tmp" && ! -L "$_pf_tmp" ]] || {
  echo "[preflight] could not create a private temp directory (TMPDIR=${TMPDIR:-unset})." >&2
  exit 1
}
chmod 700 "$_pf_tmp" 2>/dev/null || true
# Guarded: a subshell inherits an EXIT trap (see the pre-push hook).
trap 'if [[ ${BASHPID-$$} == "$$" ]]; then safe_rm_rf "$_pf_tmp"; fi' EXIT

# The projects whose dependencies the security step audits, kept before the
# security-only mode empties PAIRS: a dependency audit reads a project's
# manifest, so it has to run where the project is, not only at the root.
SCAN_PAIRS=("${PAIRS[@]-}")

# The scan reads the repository, not a stack: none is needed for it.
if [[ "$SECURITY_ONLY" == "true" ]]; then
  PAIRS=()
elif [[ ${#PAIRS[@]} -eq 0 || -z "${PAIRS[0]}" ]]; then
  log_error "preflight: no stack detected in $PROJECT_DIR"
  log_error "Looked for: pubspec.yaml, gradlew, package.json, pyproject.toml, manage.py, go.mod, Cargo.toml, composer.json, a Makefile with a test target"
  log_error "Pass --stack <name> to force one."
  exit 3
fi

# ---------------------------------------------------------------------------
# Step runner
# ---------------------------------------------------------------------------

declare -a RESULTS=()
FAILED=0

# run_step <label> <command...>; run a check, record pass/fail, never abort.
# Exit 3 from a local_test_*.sh runner, with a reason written to
# $PREFLIGHT_SKIP_FILE, means it could not run the check -- nothing to test, or
# its tool is missing; that is a SKIP, which the summary reports separately,
# never a PASS.
run_step() {
  local label="$1" rc=0 reason skip_file; shift
  print_line 2>/dev/null || true
  log_info "preflight: $label"
  # A runner that cannot check writes its one-line reason here.
  skip_file="$_pf_tmp/skip"
  : > "$skip_file"
  PREFLIGHT_SKIP_FILE="$skip_file" "$@" || rc=$?
  reason="$(head -n 1 -- "$skip_file" 2>/dev/null || true)"
  rm -f -- "$skip_file"
  if [[ $rc -eq 0 ]]; then
    RESULTS+=("PASS  $label")
    return 0
  fi
  # Only with a reason: exit 3 alone can be a test command's own code (pytest's
  # internal error, a test script's exit), and that is a failure.
  if [[ $rc -eq 3 && -n "$reason" ]]; then
    skip_step "$label" "$reason"
    return 0
  fi
  RESULTS+=("FAIL  $label")
  FAILED=1
  log_error "preflight: $label FAILED"
  return 1
}

# skip_step <label> <reason>; record a check that could not run. A skip is not a
# pass - it is reported separately so an absent toolchain cannot look green.
skip_step() {
  RESULTS+=("SKIP  $1 — $2")
  log_warn "preflight: skipping $1 — $2"
}

helper_script() { printf '%s/scripts/%s\n' "$SCRIPT_HELPERS_DIR" "$1"; }

# in_dir <dir> <command...>; run a command from inside its project directory.
# Used only for tools invoked directly (a raw `flutter build`); the
# local_test_*.sh runners take --dir instead, because each of them resolves its
# directory against the repository root rather than the current one - cd alone
# silently ran them against the wrong tree, and a runner that finds nothing
# reports success.
# Invoked indirectly, as the command argument to run_step.
# shellcheck disable=SC2329
in_dir() {
  local dir="$1"; shift
  ( cd "$PROJECT_DIR/$dir" && "$@" )
}

# label <stack> <dir>; "gradle" at the root, "gradle (android/)" in a subdir.
label() {
  [[ "$2" == "." ]] && { printf '%s\n' "$1"; return; }
  printf '%s (%s/)\n' "$1" "$2"
}

# ---------------------------------------------------------------------------
# Per-stack checks. Each takes the directory its project lives in.
# ---------------------------------------------------------------------------

# install_hint <brew-formula> <apt-package>; a platform-appropriate way to get a
# missing tool. A skip that names the fix is actionable; "go is not installed"
# on a Mac, where nothing here has ever run, is not.
install_hint() {
  case "$(get_os)" in
    mac)   printf 'brew install %s' "$1" ;;
    linux) printf 'apt install %s' "$2" ;;
    *)     printf 'your package manager' ;;
  esac
}

# Whether an Android SDK is installed. Checked by location rather than by a
# command, because the SDK is a directory and its tools are not usually on PATH.
_android_sdk_present() {
  [[ -n "${ANDROID_HOME:-}" && -d "${ANDROID_HOME}" ]] && return 0
  [[ -n "${ANDROID_SDK_ROOT:-}" && -d "${ANDROID_SDK_ROOT}" ]] && return 0
  [[ -d "$HOME/Android/Sdk" ]] && return 0
  [[ -d "$HOME/Library/Android/sdk" ]] && return 0
  return 1
}

check_flutter() {
  local dir="$1" name; name="$(label flutter "$dir")"
  if [[ "$USE_DOCKER" == "true" ]]; then
    local args=(--workdir "$dir")
    [[ "$QUICK" == "true" ]] && args+=(--skip-build)
    run_step "$name (docker)" bash "$(helper_script ci_flutter.sh)" "${args[@]+"${args[@]}"}"
    return
  fi
  if ! command -v flutter >/dev/null 2>&1 && [[ ! -x "${FLUTTER_ROOT:-}/bin/flutter" ]]; then
    skip_step "$name" "flutter is not installed (try --docker, or set FLUTTER_ROOT)"
    return
  fi
  local args=()
  [[ "$QUICK" == "true" ]] && args+=(--quick)
  local what="analyze + test"; [[ "$QUICK" == "true" ]] && what="test"
  run_step "$name $what" bash "$(helper_script local_test_flutter.sh)" --dir "$PROJECT_DIR/$dir" "${args[@]+"${args[@]}"}"
  if [[ "$QUICK" == "false" ]]; then
    # An APK build needs the Android SDK, which a Mac set up for iOS work has no
    # reason to have. This used to be unconditional, so preflight on a Mac
    # failed on a toolchain the repo never asked for. The iOS build is the
    # `ios` stack's job, not this one's.
    if [[ ! -d "$PROJECT_DIR/$dir/android" ]]; then
      skip_step "$name build apk --debug" "no android/ directory in this project"
    elif _android_sdk_present; then
      run_step "$name build apk --debug" in_dir "$dir" flutter build apk --debug
    else
      skip_step "$name build apk --debug" "no Android SDK (set ANDROID_HOME or ANDROID_SDK_ROOT)"
    fi
  fi
}

# iOS is the one stack that cannot fall back to Docker: Xcode runs on macOS
# only. Everywhere else this reports a skip rather than a failure, because a
# Linux box failing an iOS check would be noise on every run.
check_ios() {
  local dir="$1" name; name="$(label ios "$dir")"
  if ! is_macos; then
    skip_step "$name" "iOS checks need macOS with Xcode"
    return
  fi
  if ! command -v xcrun >/dev/null 2>&1; then
    skip_step "$name" "xcrun not found - install Xcode and its command line tools"
    return
  fi
  if [[ ! -f "$PROJECT_DIR/$dir/pubspec.yaml" ]]; then
    skip_step "$name" "only Flutter iOS projects are checked here"
    return
  fi
  if ! command -v flutter >/dev/null 2>&1 && [[ ! -x "${FLUTTER_ROOT:-}/bin/flutter" ]]; then
    skip_step "$name" "flutter is not installed (set FLUTTER_ROOT)"
    return
  fi
  # analyze and test belong to the flutter stack for this same directory;
  # running them again here would double the slowest part of the run. The build
  # is therefore the whole of this step -- so --quick, which skips it, leaves
  # ci_ios.sh with nothing but `flutter pub get`, and reporting that as a passed
  # "ios build" claims a build that never ran. The flutter check for this same
  # directory fetches the dependencies anyway, so there is nothing left to do.
  if [[ "$QUICK" == "true" ]]; then
    skip_step "$name" "--quick skips the iOS build, which is all this step does"
    return
  fi
  local args=(--workdir "$dir" --skip-analyze --skip-test)
  run_step "$name build" bash "$(helper_script ci_ios.sh)" "${args[@]+"${args[@]}"}"
}

check_gradle() {
  local dir="$1" name; name="$(label gradle "$dir")"
  if [[ "$USE_DOCKER" == "true" ]]; then
    local args=(--workdir "$dir" --skip-detekt)
    [[ "$QUICK" == "true" ]] && args+=(--skip-build)
    run_step "$name (docker)" bash "$(helper_script ci_gradle.sh)" "${args[@]+"${args[@]}"}"
    return
  fi
  if [[ ! -x "$PROJECT_DIR/$dir/gradlew" ]]; then
    skip_step "$name" "no executable ./gradlew (try --docker)"
    return
  fi
  local args=()
  [[ "$QUICK" == "true" ]] && args+=(--quick)
  local what="lint + test + assemble"; [[ "$QUICK" == "true" ]] && what="test"
  run_step "$name $what" bash "$(helper_script local_test_gradle.sh)" --dir "$PROJECT_DIR/$dir" "${args[@]+"${args[@]}"}"
}

check_node() {
  local dir="$1" name; name="$(label node "$dir")"
  if ! command -v npm >/dev/null 2>&1; then
    skip_step "$name" "npm is not installed - $(install_hint node nodejs)"
    return
  fi
  local args=() what="lint + test + build"
  [[ "$QUICK" == "true" ]] && { args+=(--quick); what="lint + test"; }
  run_step "$name $what" bash "$(helper_script local_test_node.sh)" --dir "$PROJECT_DIR/$dir" "${args[@]+"${args[@]}"}"
}

check_python() {
  local dir="$1" name; name="$(label python "$dir")"
  if ! command -v python3 >/dev/null 2>&1 && ! command -v python >/dev/null 2>&1; then
    skip_step "$name" "no python interpreter found - $(install_hint python python3)"
    return
  fi
  local args=()
  [[ "$QUICK" == "true" ]] && args+=(--quick)
  run_step "$name lint + test" bash "$(helper_script local_test_python.sh)" --dir "$PROJECT_DIR/$dir" "${args[@]+"${args[@]}"}"
}

# ci_django.sh: migrate, makemigrations --check, manage.py test. The runner
# picks the host or the python image (PEP 668) and reports a SKIP itself.
check_django() {
  local dir="$1" name; name="$(label django "$dir")"
  local args=()
  [[ "$QUICK" == "true" ]] && args+=(--quick)
  [[ "$USE_DOCKER" == "true" ]] && args+=(--docker)
  run_step "$name migrations + test" bash "$(helper_script local_test_django.sh)" --dir "$PROJECT_DIR/$dir" "${args[@]+"${args[@]}"}"
}

check_go() {
  local dir="$1" name; name="$(label go "$dir")"
  if ! command -v go >/dev/null 2>&1; then
    skip_step "$name" "go is not installed - $(install_hint go golang)"
    return
  fi
  local args=()
  [[ "$QUICK" == "true" ]] && args+=(--quick)
  run_step "$name vet + test" bash "$(helper_script local_test_go.sh)" --dir "$PROJECT_DIR/$dir" "${args[@]+"${args[@]}"}"
}

check_rust() {
  local dir="$1" name; name="$(label rust "$dir")"
  local args=()
  [[ "$QUICK" == "true" ]] && args+=(--quick)
  # cargo on PATH is not the precondition local_test_rust.sh actually has, and
  # it is not even a precondition in the default case. That runner targets
  # *rustup's* toolchain, because that is what CI compiles with, and resolves it
  # before it ever looks at PATH -- prepending ~/.cargo/bin itself. So demanding
  # cargo up front turned away a machine with rustup installed and ~/.cargo/bin
  # not yet on PATH, which the runner handles unaided. cargo is the precondition
  # for --any-cargo; rustup is the precondition for everything else. Either one
  # missing is a skip naming both remedies, the way every other absent toolchain
  # here is handled, rather than a failed run advising a flag preflight has no
  # way to pass on.
  if [[ "${PREFLIGHT_RUST_ANY_CARGO:-false}" == "true" ]]; then
    if ! command -v cargo >/dev/null 2>&1; then
      skip_step "$name" "cargo is not installed - $(install_hint rust rustc)"
      return
    fi
    args+=(--any-cargo)
  elif ! command -v rustup >/dev/null 2>&1; then
    skip_step "$name" "rustup is not installed - CI compiles with rustup's ${RUST_TOOLCHAIN:-stable}; install it from https://rustup.rs, or set PREFLIGHT_RUST_ANY_CARGO=true to check against PATH's cargo"
    return
  else
    # rustup being present is still not the runner's precondition: it asks
    # rustup for the selected toolchain's cargo and refuses when there is none
    # (rustup installed, `stable` never added). Ask the same question here so
    # that state is the documented skip and not a failed step.
    local rustup_cargo
    rustup_cargo="$(rustup which --toolchain "${RUST_TOOLCHAIN:-stable}" cargo 2>/dev/null || true)"
    if [[ -z "$rustup_cargo" || ! -x "$rustup_cargo" ]]; then
      skip_step "$name" "rustup has no cargo for '${RUST_TOOLCHAIN:-stable}' - run: rustup toolchain install ${RUST_TOOLCHAIN:-stable}, or set PREFLIGHT_RUST_ANY_CARGO=true to check against PATH's cargo"
      return
    fi
  fi
  run_step "$name clippy + test" bash "$(helper_script local_test_rust.sh)" --dir "$PROJECT_DIR/$dir" "${args[@]+"${args[@]}"}"
}

check_php() {
  local dir="$1" name; name="$(label php "$dir")"
  if ! command -v php >/dev/null 2>&1; then
    skip_step "$name" "php is not installed - $(install_hint php php-cli)"
    return
  fi
  local args=()
  [[ "$QUICK" == "true" ]] && args+=(--quick)
  run_step "$name lint + test" bash "$(helper_script local_test_php.sh)" --dir "$PROJECT_DIR/$dir" "${args[@]+"${args[@]}"}"
}

# make test, on the host. There is no container runner for it, so --docker
# runs it on the host too; --quick does not change it (tests always run).
check_make() {
  local dir="$1" name; name="$(label make "$dir")"
  if ! command -v make >/dev/null 2>&1; then
    skip_step "$name test" "make is not installed - $(install_hint make make)"
    return
  fi
  run_step "$name test" make -C "$PROJECT_DIR/$dir" test
}

check_security() {
  local scanner pair stack dir
  scanner="$(helper_script ci_security.sh)"
  [[ -f "$scanner" ]] || { skip_step "security" "ci_security.sh not found"; return; }
  local common=() args=(--workdir . --skip-python --skip-node) suffix=" (report only)" have_gitleaks=true have_foxguard=true
  [[ "$USE_DOCKER" == "true" ]] || common+=(--no-docker)
  # `./dev scan` fails on findings; the pre-push run reports them without
  # blocking, as it always has, and says so in the summary.
  if [[ "$SECURITY_ONLY" == "true" ]]; then
    common+=(--fail-on-findings)
    suffix=""
  fi
  # A missing scanner is installed: the pinned release, checked against its
  # SHA-256, into ~/.cache. No sudo, the same on Linux, macOS and Git Bash.
  # PREFLIGHT_NO_INSTALL=1 turns it off; a failed install (offline) is a SKIP.
  if [[ "${PREFLIGHT_NO_INSTALL:-}" != "1" ]]; then
    if [[ "$USE_DOCKER" == "false" ]] && ! gitleaks_bin >/dev/null; then
      log_info "preflight: $(gitleaks_missing_reason); installing the pinned $CI_DEFAULT_GITLEAKS_VERSION"
      gitleaks_install || log_warn "preflight: gitleaks install failed"
    fi
    if ! foxguard_bin >/dev/null; then
      log_info "preflight: $(foxguard_missing_reason); installing the pinned $CI_DEFAULT_FOXGUARD_VERSION"
      foxguard_install || log_warn "preflight: foxguard install failed"
    fi
  fi
  # gitleaks on the host needs the binary; in Docker mode it comes from the image.
  if [[ "$USE_DOCKER" == "false" ]] && ! gitleaks_bin >/dev/null; then
    args+=(--skip-gitleaks)
    log_warn "This is the one check the weekly scheduled sweep exists to backstop. Install gitleaks, or run with --docker."
    # In the summary too: without it, "PASS  security scan" read as if secrets
    # had been scanned.
    skip_step "gitleaks secret scan" "$(gitleaks_missing_reason) - bash $scanner --install-gitleaks, $(install_hint gitleaks gitleaks), or run with --docker"
    have_gitleaks=false
  fi
  # foxguard runs on the host in both modes; there is no image of it.
  if ! foxguard_bin >/dev/null; then
    skip_step "foxguard code scan" "$(foxguard_missing_reason); bash $scanner --install-foxguard"
    have_foxguard=false
  fi
  # The repository-wide part: the secret scan and foxguard. Not run when both are
  # missing; the two SKIP lines above already say so. The scanner script
  # installs nothing itself: what could be installed was, above, and a scanner
  # reported as SKIP here must not be downloaded and run after all.
  local -a scan=(env SCRIPT_HELPERS_NO_AUTO_INSTALL=1 bash "$scanner")
  if [[ "$SECURITY_ONLY" == "true" ]]; then
    [[ "$have_gitleaks" == "true" || "$have_foxguard" == "true" ]] && run_step "security scan" "${scan[@]}" "${common[@]+"${common[@]}"}" "${args[@]}"
  else
    # A secret blocks the push in every mode: report only, a gitleaks finding
    # printed a WARN and the push went out. Git mode, so a fixture in a vendored
    # submodule or an ignored .env is not a finding. Only commits no remote has
    # yet, which is what a push can send, HEAD included (a detached HEAD is
    # on no branch). On the whole history, 10 of 34 fleet repos had old
    # fixtures flagged and every push would fail. ./dev scan still reads the
    # whole history. foxguard stays report only.
    # HEAD only once it exists: in a repository with no commit yet, git log
    # HEAD fails and the scan with it.
    local log_opts="--branches --tags --not --remotes"
    git -C "$PROJECT_DIR" rev-parse -q --verify HEAD >/dev/null 2>&1 && log_opts="HEAD $log_opts"
    [[ "$have_gitleaks" == "true" ]] && run_step "secret scan" "${scan[@]}" "${common[@]+"${common[@]}"}" "${args[@]}" \
      --skip-foxguard --fail-on-findings --gitleaks-log-opts "$log_opts"
    [[ "$have_foxguard" == "true" ]] && run_step "foxguard code scan$suffix" "${scan[@]}" "${common[@]+"${common[@]}"}" "${args[@]}" --skip-gitleaks
  fi
  # The dependency audits, one step per project, in the project's directory. At
  # the root only, a repository with backend/ and frontend/ got gitleaks alone
  # and "PASS  security scan". Not in --quick, the pre-push run: they go to the
  # network (pip-audit resolves the project: 14 s measured, npm audit 1 s), per
  # project, on every push. ./dev scan and a full preflight run them.
  if [[ "$QUICK" == "true" && "$SECURITY_ONLY" != "true" ]]; then
    for pair in "${SCAN_PAIRS[@]+"${SCAN_PAIRS[@]}"}"; do
      case "${pair%%	*}" in python|django|node)
        skip_step "dependency audits" "not run with --quick; ./dev scan runs them"
        return ;;
      esac
    done
    return
  fi
  for pair in "${SCAN_PAIRS[@]+"${SCAN_PAIRS[@]}"}"; do
    [[ -n "$pair" ]] || continue
    stack="${pair%%	*}"; dir="${pair#*	}"
    case "$stack" in
      python|django) run_step "$(label "$stack" "$dir") dependency audit$suffix" bash "$scanner" "${common[@]+"${common[@]}"}" \
                --workdir "$PROJECT_DIR/$dir" --skip-node --skip-gitleaks --skip-foxguard ;;
      node)   run_step "$(label node "$dir") dependency audit$suffix" bash "$scanner" "${common[@]+"${common[@]}"}" \
                --workdir "$PROJECT_DIR/$dir" --skip-python --skip-gitleaks --skip-foxguard ;;
    esac
  done
}

# ---------------------------------------------------------------------------
# Run
# ---------------------------------------------------------------------------

log_info "preflight: $PROJECT_DIR"
[[ "$SECURITY_ONLY" == "true" ]] && log_info "preflight: security scan only"
[[ "$SECURITY_ONLY" == "true" ]] || log_info "preflight: ${#PAIRS[@]} project(s)$([[ "$CONFIGURED" == "true" ]] && echo ' from .preflight')$([[ "$QUICK" == "true" ]] && echo ' (quick)')$([[ "$USE_DOCKER" == "true" ]] && echo ' (docker)')"
for pair in "${PAIRS[@]+"${PAIRS[@]}"}"; do
  log_info "  - $(label "${pair%%	*}" "${pair#*	}")"
done

for pair in "${PAIRS[@]+"${PAIRS[@]}"}"; do
  stack="${pair%%	*}"; stack_dir="${pair#*	}"
  case "$stack" in
    flutter) check_flutter "$stack_dir" ;;
    ios)     check_ios     "$stack_dir" ;;
    gradle)  check_gradle  "$stack_dir" ;;
    node)    check_node    "$stack_dir" ;;
    python)  check_python  "$stack_dir" ;;
    django)  check_django  "$stack_dir" ;;
    go)      check_go      "$stack_dir" ;;
    rust)    check_rust    "$stack_dir" ;;
    php)     check_php     "$stack_dir" ;;
    make)    check_make    "$stack_dir" ;;
  esac
done

[[ "$SKIP_SECURITY" == "true" ]] || check_security

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------

echo
echo "preflight summary"
echo "-----------------"
printf '%s\n' "${RESULTS[@]+"${RESULTS[@]}"}"
echo

if [[ "$FAILED" -eq 0 ]]; then
  log_info "preflight: all checks passed."
  exit 0
fi
log_error "preflight: one or more checks failed. Fix them, or push with --no-verify if you know why."
exit 1
