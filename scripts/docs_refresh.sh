#!/usr/bin/env bash
# SCRIPT: docs_refresh.sh
# DESCRIPTION: The steps of docs-refresh.yml: check the request, run
#              docforge on each documentation root, check what it wrote,
#              commit it to the target repository and push the commit.
#
#   plan      Check every setting and the event. Writes run=true, or
#             run=false when the pushed commit is this workflow's own
#             documentation commit (or the merge of its pull request), so a
#             refresh does not start the next one.
#   generate  Run docforge once per root: SOURCE_DIRS line N is read,
#             and what docforge writes for it is staged for OUTPUT_DIRS
#             line N. docforge writes into a directory outside the
#             checkout; OUT_DIR gets docs.tar.gz with one top-level
#             directory, docs/<N>/.
#   check     Check the unpacked STAGED_DIR: one directory per root, in each
#             only regular .md files with plain names.
#   apply     The checks of check, then copy the files that pass
#             INCLUDE_PATHS and EXCLUDE_PATHS into TARGET_DIR and commit
#             them. Nothing staged that differs: changed=false, no commit.
#             pr mode commits on PR_BRANCH, commit mode on the checked-out
#             branch.
#   push      Push the commit apply made. pr mode creates PR_BRANCH on the
#             remote, or replaces it when its head is an earlier commit of
#             this workflow (same email, same first line of the message);
#             the default branch and any other branch are left alone.
#             commit mode pushes the branch and, when the remote moved,
#             rebases onto it and tries again, three times in all.
#
#   REFRESH_EVENT         plan: the event that started the run
#   REFRESH_HEAD_MESSAGE  plan: the message of the pushed head commit
#   REFRESH_REPOSITORY    plan, check: owner/repo of the calling repository
#   DOCFORGE_REF          a commit id to use in place of the pinned one
#   SOURCE_DIRS           one directory per line, relative to the checkout
#   OUTPUT_DIRS           one directory per line, relative to the target
#                         repository; as many lines as SOURCE_DIRS
#   DOCFORGE_CONFIG       the docforge config file, relative to each source
#                         directory. Empty: the first of .docforge.yml,
#                         .docforge.yaml, docforge.yml and docforge.yaml
#                         there. Either way docforge gets the real path of
#                         the file docforge/check_source.py checked
#   DOCFORGE_ONLY         developer, user or both. Empty: from the config
#   INCLUDE_PATHS         glob patterns, one per line, matched against
#                         <output dir>/<file>. Empty: every generated file
#   EXCLUDE_PATHS         glob patterns for files to leave out
#   UPDATE_MODE           pr or commit
#   TARGET_REPOSITORY     owner/repo that receives the files. Empty: the
#                         calling repository
#   TARGET_BRANCH         the branch that receives them. Empty: the branch
#                         the target checkout is on
#   PR_BRANCH             pr mode: the branch the pull request comes from
#   PR_TITLE              pr mode: the pull request title
#   COMMIT_MESSAGE        the commit message
#   COMMIT_USER_NAME      author and committer name of the commit
#   COMMIT_USER_EMAIL     author and committer email of the commit
#   SOURCE_ROOT           generate: the caller's checkout
#   DOCFORGE_DIR          generate: docforge, as install_docforge.sh left it
#   DOCFORGE_PYTHON       generate: the Python of its environment
#   OUT_DIR               generate: an existing empty directory
#   DOCFORGE_API_KEY      generate: the key of the provider the docforge
#                         config names
#   ALLOW_CUSTOM_ENDPOINT generate: true lets the config send the key to any
#                         ai.base_url (docforge/check_source.py). Default false
#   TARGET_TOKEN_SET      check: true when the target_token secret is passed
#   STAGED_DIR            check, apply: the unpacked docs/ directory
#   TARGET_DIR            apply, push: the checkout of the target repository
#
#              docforge is the only program that gets DOCFORGE_API_KEY, in
#              its environment and never as an argument. Its environment
#              is PATH, HOME (a private directory), LANG,
#              GITHUB_ACTION_PATH and that key, and no other entry: no
#              GitHub token is in it.
#              push reads no token: the workflow step hands git the
#              credential as configuration in its environment.
#
#              Writes run, files, changed, base, branch and sha to
#              GITHUB_OUTPUT when it is set.
# USAGE: env REFRESH_EVENT=push UPDATE_MODE=pr ... bash scripts/docs_refresh.sh plan
#        env SOURCE_ROOT=. DOCFORGE_DIR=/tmp/d/src DOCFORGE_PYTHON=/tmp/d/venv/bin/python \
#          OUT_DIR=/tmp/out ... bash scripts/docs_refresh.sh generate
#        env STAGED_DIR=/tmp/in/docs ... bash scripts/docs_refresh.sh check
#        env STAGED_DIR=/tmp/in/docs TARGET_DIR=target ... bash scripts/docs_refresh.sh apply
#        env TARGET_DIR=target ... bash scripts/docs_refresh.sh push
# EXIT: 0 done, 1 refused or failed, 2 usage.
# ----------------------------------------------------
# Functions the caller exported, before the first command: one named git,
# tar or set would run in place of it. The assignment turns posix mode on,
# where `unset` is the builtin whatever functions exist. The loop runs with
# it off again: bash 3.2 in posix mode does not unset a name with a hyphen.
# Posix mode turns inherit_errexit on and leaves it on (bash 4.4 and later;
# 3.2 has no such option), so it is turned off again.
POSIXLY_CORRECT=1
unset -f unset set compgen
unset -v POSIXLY_CORRECT fn
set -f; for fn in $(compgen -A function); do unset -f -- "$fn"; done
set +f; unset -v fn
shopt -u inherit_errexit 2>/dev/null || :
set -euo pipefail
set +xv

# This script's own variables first: one the caller exported under the same
# name would stay exported, a `local` included, and hand its value to every
# child: `key` to git and tar.
unset -v here nl cr key cleanup_dir items sources outputs includes excludes mode config only
unset -v cfg target_repo target_branch pr_branch pr_title message user_name user_email ref
unset -v line v seg rest what allow_dot a b pos i f d rel name size count total subject same
unset -v root src docforge python out work stage home args staged target base cur dest part
unset -v keep hit pat try pushed sha genv tool max_bytes max_files max_roots list head_ref old got allow
unset -v LC_ALL
export LC_ALL=C

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
fail() { echo "::error::docs_refresh: $*" >&2; exit 1; }
output() { if [[ -n "${GITHUB_OUTPUT:-}" ]]; then echo "$1" >> "$GITHUB_OUTPUT"; fi; }
summary() { if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then printf '%s\n' "$@" >> "$GITHUB_STEP_SUMMARY"; fi; }

nl=$'\n'; cr=$'\r'
# Out of the environment before anything starts: only docforge gets it back.
key="${DOCFORGE_API_KEY:-}"
unset DOCFORGE_API_KEY
cleanup_dir=""
cleanup() { if [[ -n "$cleanup_dir" ]]; then rm -rf -- "$cleanup_dir"; fi; }
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

# One file docforge wrote is at most this many bytes, and one root holds at
# most this many files.
max_bytes=5242880
max_files=20
max_roots=20

# Sets items: the non-empty lines of $1, without surrounding blanks.
read_list() {
  local line
  items=()
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%"$cr"}"
    line="${line#"${line%%[! 	]*}"}"
    line="${line%"${line##*[! 	]}"}"
    if [[ -n "$line" ]]; then items+=("$line"); fi
  done <<< "$1"
}

# A value with a control character in it is refused before it is printed.
no_control() {
  local what="$1" v="$2"
  [[ "$v" != *[[:cntrl:]]* ]] || fail "$what holds a control character."
}

# rel_path <what> <value> [dot]: a relative path of plain segments. No `..`,
# no `.git` segment, no leading `-`. `.` alone is allowed with dot.
rel_path() {
  local what="$1" v="$2" allow_dot="${3:-}" rest seg
  no_control "$what" "$v"
  if [[ "$v" == "." && "$allow_dot" == dot ]]; then return 0; fi
  [[ "$v" =~ ^[A-Za-z0-9._/-]+$ ]] \
    || fail "$what '$v' must be a relative path of letters, digits, '.', '_', '-' and '/'."
  [[ "$v" != /* && "$v" != */ && "$v" != *//* ]] \
    || fail "$what '$v' must be relative, with no empty segment and no trailing '/'."
  rest="$v"
  while :; do
    seg="${rest%%/*}"
    [[ "$seg" != "." && "$seg" != ".." && "$seg" != -* ]] \
      || fail "$what '$v' has a '.' or '..' segment, or one that starts with '-'."
    shopt -s nocasematch
    if [[ "$seg" == .git ]]; then shopt -u nocasematch; fail "$what '$v' names .git."; fi
    shopt -u nocasematch
    [[ "$rest" == */* ]] || break
    rest="${rest#*/}"
  done
}

# A branch name git accepts, of plain characters.
branch_name() {
  local what="$1" v="$2"
  no_control "$what" "$v"
  [[ "$v" =~ ^[A-Za-z0-9][A-Za-z0-9._/-]*$ && "$v" != *..* && "$v" != */ && "$v" != *//* \
     && "$v" != *.lock && "$v" != */.* && "$v" != *. ]] \
    || fail "$what '$v' is not a branch name this workflow accepts (letters, digits, '.', '_', '-' and '/')."
}

# Reads and checks every setting. Sets sources, outputs, includes, excludes
# and the scalars below.
read_settings() {
  local a b i
  ref="${DOCFORGE_REF:-}"
  [[ -z "$ref" || "$ref" =~ ^[0-9a-f]{40}$ ]] \
    || fail "docforge_ref must be a full commit id (40 lower-case hex digits); a tag or a branch name is refused. Leave it empty for the pinned release."

  read_list "${SOURCE_DIRS:-.}"
  sources=(${items[@]+"${items[@]}"})
  read_list "${OUTPUT_DIRS:-docs}"
  outputs=(${items[@]+"${items[@]}"})
  [[ "${#sources[@]}" -ge 1 ]] || fail "source_dirs names no directory."
  [[ "${#sources[@]}" -le "$max_roots" ]] || fail "source_dirs names more than $max_roots directories."
  [[ "${#sources[@]}" == "${#outputs[@]}" ]] \
    || fail "source_dirs has ${#sources[@]} lines and output_dirs has ${#outputs[@]}; line N of one belongs to line N of the other."
  for a in "${sources[@]}"; do rel_path "source_dirs entry" "$a" dot; done
  i=0
  for a in "${outputs[@]}"; do
    rel_path "output_dirs entry" "$a" dot
    pos=0
    for b in "${outputs[@]}"; do
      if [[ "$pos" -lt "$i" && "$a" == "$b" ]]; then fail "output_dirs names '$a' twice; two roots would overwrite each other's files."; fi
      pos=$((pos + 1))
    done
    i=$((i + 1))
  done

  config="${DOCFORGE_CONFIG:-}"
  if [[ -n "$config" ]]; then rel_path "config" "$config"; fi
  only="${DOCFORGE_ONLY:-}"
  [[ -z "$only" || "$only" == developer || "$only" == user || "$only" == both ]] \
    || fail "only must be developer, user, both or empty."

  read_list "${INCLUDE_PATHS:-}"
  includes=(${items[@]+"${items[@]}"})
  read_list "${EXCLUDE_PATHS:-}"
  excludes=(${items[@]+"${items[@]}"})
  for a in ${includes[@]+"${includes[@]}"} ${excludes[@]+"${excludes[@]}"}; do
    no_control "an include or exclude pattern" "$a"
    [[ "$a" =~ ^[A-Za-z0-9._*?/-]+$ && "$a" != /* ]] \
      || fail "pattern '$a' must be a relative glob of letters, digits, '.', '_', '-', '/', '*' and '?'."
  done

  mode="${UPDATE_MODE:-pr}"
  [[ "$mode" == pr || "$mode" == commit ]] || fail "update_mode must be pr or commit."

  target_repo="${TARGET_REPOSITORY:-}"
  no_control "target_repository" "$target_repo"
  [[ -z "$target_repo" || "$target_repo" =~ ^[A-Za-z0-9-]+/[A-Za-z0-9._-]+$ ]] \
    || fail "target_repository must be owner/repo or empty."
  target_branch="${TARGET_BRANCH:-}"
  if [[ -n "$target_branch" ]]; then branch_name "target_branch" "$target_branch"; fi
  pr_branch="${PR_BRANCH:-}"
  pr_title="${PR_TITLE:-}"
  if [[ "$mode" == pr ]]; then
    [[ -n "$pr_branch" ]] || fail "pr_branch is empty; update_mode pr needs a branch for the pull request."
    branch_name "pr_branch" "$pr_branch"
    [[ "$pr_branch" != "$target_branch" ]] || fail "pr_branch and target_branch are both '$pr_branch'."
    no_control "pr_title" "$pr_title"
    [[ -n "$pr_title" && "${#pr_title}" -le 200 ]] || fail "pr_title must be one line of 1 to 200 characters."
  fi

  message="${COMMIT_MESSAGE:-}"
  [[ "$message" != *"$cr"* ]] || fail "commit_message holds a carriage return."
  no_control "commit_message" "${message//"$nl"/}"
  [[ -n "${message%%"$nl"*}" && "${#message}" -le 2000 ]] \
    || fail "commit_message needs a first line, and 2000 characters at most."
  user_name="${COMMIT_USER_NAME:-}"
  user_email="${COMMIT_USER_EMAIL:-}"
  no_control "commit_user_name" "$user_name"
  no_control "commit_user_email" "$user_email"
  [[ -n "$user_name" && "${#user_name}" -le 100 && "$user_name" != *[\<\>]* ]] \
    || fail "commit_user_name must be 1 to 100 characters without '<' or '>'."
  [[ "$user_email" =~ ^[^[:space:]\<\>@]+@[A-Za-z0-9.-]+$ && "${#user_email}" -le 200 ]] \
    || fail "commit_user_email must be name@host."
}

# check_staged <dir>: one directory per root, named 0..N-1, each holding
# regular .md files only. Sets total.
check_staged() {
  local d="$1" i f name size count
  [[ -d "$d" && ! -L "$d" ]] || fail "there is no staged documentation directory."
  count="$(find "$d" -mindepth 1 -maxdepth 1 -print | wc -l | tr -d ' ')"
  [[ "$count" == "${#sources[@]}" ]] \
    || fail "the staged documentation holds $count entries for ${#sources[@]} roots."
  total=0
  i=0
  while [[ "$i" -lt "${#sources[@]}" ]]; do
    [[ -d "$d/$i" && ! -L "$d/$i" ]] || fail "the staged documentation has no directory for root $i."
    count=0
    while IFS= read -r f; do
      name="${f##*/}"
      no_control "a generated file name" "$name"
      [[ -f "$f" && ! -L "$f" ]] \
        || fail "docforge wrote '$name' for root $i (${outputs[$i]}), which is not a regular file; only .md files are published."
      [[ "$name" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*\.md$ ]] \
        || fail "docforge wrote '$name' for root $i (${outputs[$i]}); only plainly named .md files are published."
      size="$(wc -c < "$f" | tr -d ' ')"
      [[ "$size" -gt 0 ]] || fail "docforge wrote an empty '$name' for root $i (${outputs[$i]})."
      [[ "$size" -le "$max_bytes" ]] || fail "'$name' for root $i is $size bytes; the limit is $max_bytes."
      count=$((count + 1))
    done < <(find "$d/$i" -mindepth 1 -print)
    [[ "$count" -ge 1 ]] || fail "docforge wrote nothing for root $i (${outputs[$i]})."
    [[ "$count" -le "$max_files" ]] || fail "docforge wrote $count files for root $i; the limit is $max_files."
    total=$((total + count))
    i=$((i + 1))
  done
}

# under <dir> <root>: <dir> resolves inside <root>.
under() {
  local a b
  a="$(cd "$1" && pwd -P)" || return 1
  b="$(cd "$2" && pwd -P)" || return 1
  [[ "$a" == "$b" || "$a" == "$b"/* ]]
}

# git for the target checkout with no configuration but the repository's,
# no prompt and no hook: for the steps that hold no credential.
plain_git() {
  env GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_TERMINAL_PROMPT=0 \
    git -c core.hooksPath=/dev/null -c core.fsmonitor= -c commit.gpgsign=false -c advice.detachedHead=false "$@"
}

target_checkout() {
  target="${TARGET_DIR:-}"
  [[ -n "$target" && -d "$target" && ! -L "$target" && -d "$target/.git" && ! -L "$target/.git" ]] \
    || fail "TARGET_DIR is not a checkout of the target repository."
  target="$(cd "$target" && pwd -P)"
}

# Sets same: 1 when the target is the calling repository.
same_repository() {
  same=0
  shopt -s nocasematch
  if [[ -z "$target_repo" || "$target_repo" == "${REFRESH_REPOSITORY:-}" ]]; then same=1; fi
  shopt -u nocasematch
}

do_plan() {
  local subject
  read_settings
  no_control "the event name" "${REFRESH_EVENT:-}"
  [[ "${REFRESH_EVENT:-}" == push || "${REFRESH_EVENT:-}" == workflow_dispatch || "${REFRESH_EVENT:-}" == schedule ]] \
    || fail "this run is a '${REFRESH_EVENT:-}' event. docs-refresh runs after a merge: call it on push to the default branch, workflow_dispatch or schedule, never on a pull request."
  same_repository
  if [[ "$mode" == commit && "$same" == 0 && -z "$target_branch" ]]; then
    echo "target_branch is empty: the commit goes to the default branch of $target_repo."
  fi
  # The push that this workflow's own commit, or the merge of its pull
  # request, causes: generating again would open the next one.
  if [[ "${REFRESH_EVENT:-}" == push && "$same" == 1 ]]; then
    subject="${REFRESH_HEAD_MESSAGE:-}"
    subject="${subject%%"$nl"*}"
    subject="${subject%"$cr"}"
    if [[ "$subject" == "${message%%"$nl"*}" || "$subject" == "${message%%"$nl"*} (#"*")" ]] \
       || [[ -n "$pr_title" && ( "$subject" == "$pr_title" || "$subject" == "$pr_title (#"*")" ) ]] \
       || [[ -n "$pr_branch" && "$subject" == "Merge pull request #"*" from "*"/$pr_branch" ]]; then
      echo "::notice::The pushed commit is this workflow's own documentation commit; nothing is generated."
      summary "### Documentation refresh" "" "Skipped: the pushed commit is this workflow's own documentation commit."
      output "run=false"
      return 0
    fi
  fi
  echo "Refreshing ${#sources[@]} documentation root(s), update_mode $mode."
  output "run=true"
}

do_generate() {
  local i src stage args d cfg
  read_settings
  root="${SOURCE_ROOT:-}"
  docforge="${DOCFORGE_DIR:-}"
  python="${DOCFORGE_PYTHON:-}"
  out="${OUT_DIR:-}"
  [[ -n "$root" && -d "$root" ]] || fail "SOURCE_ROOT is not a directory."
  root="$(cd "$root" && pwd -P)"
  [[ -n "$docforge" && -f "$docforge/generate.py" && ! -L "$docforge/generate.py" ]] || fail "DOCFORGE_DIR holds no generate.py."
  docforge="$(cd "$docforge" && pwd -P)"
  [[ "$python" == /* && -x "$python" && ! -d "$python" ]] || fail "DOCFORGE_PYTHON is not an executable given by absolute path."
  [[ -n "$out" && -d "$out" && ! -L "$out" ]] || fail "OUT_DIR is not a directory."
  allow="${ALLOW_CUSTOM_ENDPOINT:-false}"
  [[ "$allow" == true || "$allow" == false ]] || fail "allow_custom_endpoint must be true or false."
  [[ -z "$(find "$out" -mindepth 1 -print | head -n 1)" ]] || fail "OUT_DIR is not empty."
  out="$(cd "$out" && pwd -P)"
  for tool in tar find; do
    command -v "$tool" >/dev/null 2>&1 || fail "$tool is not on PATH."
  done

  cleanup_dir="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/docs-refresh.XXXXXX")"
  work="$cleanup_dir"
  home="$work/home"
  staged="$work/tree/docs"
  mkdir -p "$home" "$staged"
  chmod 700 "$work" "$home"

  i=0
  while [[ "$i" -lt "${#sources[@]}" ]]; do
    src="$root/${sources[$i]}"
    [[ -d "$src" ]] || fail "source_dirs entry '${sources[$i]}' is not a directory in the checkout."
    under "$src" "$root" || fail "source_dirs entry '${sources[$i]}' leaves the checkout."
    src="$(cd "$src" && pwd -P)"
    stage="$staged/$i"
    mkdir "$stage"
    if [[ -n "$config" ]]; then
      [[ -f "$src/$config" ]] || fail "there is no $config in '${sources[$i]}'."
      d="$(dirname "$src/$config")"
      under "$d" "$root" || fail "config '$config' leaves the checkout."
    fi
    # The config picks the host that gets the key, and docforge sends every
    # file it reads to that host: both are checked before it starts. The
    # check resolves the config once and prints the real path of the file
    # it read, and docforge gets that path as --config. It prints nothing
    # when the source directory holds none of docforge's four config names:
    # docforge then finds none either and runs on its defaults.
    cfg="$("$python" -I "$here/docforge/check_source.py" "$root" "$src" "$config" "$allow")" \
      || fail "the source directory '${sources[$i]}' is refused; docforge is not started."
    # An absolute --output-dir: docforge joins it to --repo-path, and an
    # absolute path wins, so nothing is written into the checkout and
    # output.dir of the config is never used.
    args=(--repo-path "$src" --output-dir "$stage")
    if [[ -n "$cfg" ]]; then
      [[ "$cfg" == "$root"/* && -f "$cfg" && ! -L "$cfg" ]] \
        || fail "the config of '${sources[$i]}' did not resolve to a file in the checkout; docforge is not started."
      args+=(--config "$cfg")
    elif [[ -n "$config" ]]; then
      fail "the config of '${sources[$i]}' did not resolve to a file in the checkout; docforge is not started."
    fi
    if [[ -n "$only" ]]; then args+=(--only "$only"); fi
    echo "docforge: ${sources[$i]} -> ${outputs[$i]}"
    # From the checkout root, as docforge's own action runs it: a prompt
    # path in the config is relative to it. The key is exported in the
    # subshell, so it is in no argument, and docforge/clean_exec.py starts
    # generate.py with PATH, HOME, LANG, GITHUB_ACTION_PATH and the key,
    # and no other entry: one bash cannot unset (a name with a dot) does
    # not get through.
    (
      cd "$root"
      export HOME="$home" LANG=C.UTF-8 GITHUB_ACTION_PATH="$docforge"
      unset -v LC_ALL
      if [[ -n "$key" ]]; then export DOCFORGE_API_KEY="$key"; fi
      exec "$python" -I "$here/docforge/clean_exec.py" "$docforge/generate.py" "${args[@]}" < /dev/null
    ) || fail "docforge failed for '${sources[$i]}'. Its messages are above: a missing or refused provider key, a provider it cannot reach and a config it cannot read all end here."
    i=$((i + 1))
  done

  check_staged "$staged"
  (cd "$work/tree" && tar -czf "$out/docs.tar.gz" docs) || fail "cannot pack the generated files."
  echo "Generated $total file(s) for ${#sources[@]} root(s)."
  output "files=$total"
}

do_check() {
  read_settings
  same_repository
  # The job's own token is scoped to the calling repository.
  [[ "$same" == 1 || "${TARGET_TOKEN_SET:-}" == true ]] \
    || fail "target_repository is $target_repo, another repository: the job's own token cannot write there. Pass the target_token secret."
  check_staged "${STAGED_DIR:-}"
  echo "The staged documentation holds $total file(s) for ${#sources[@]} root(s)."
  output "files=$total"
}

# wanted <rel>: it matches an include pattern (or there is none) and no
# exclude pattern. `*` also matches `/`.
wanted() {
  local rel="$1" pat keep=0
  if [[ "${#includes[@]}" == 0 ]]; then keep=1; fi
  for pat in ${includes[@]+"${includes[@]}"}; do
    # shellcheck disable=SC2053 # a glob on purpose
    if [[ "$rel" == $pat ]]; then keep=1; fi
  done
  for pat in ${excludes[@]+"${excludes[@]}"}; do
    # shellcheck disable=SC2053 # a glob on purpose
    if [[ "$rel" == $pat ]]; then keep=0; fi
  done
  [[ "$keep" == 1 ]]
}

do_apply() {
  local i f name rel dest part rest seg hit
  read_settings
  staged="${STAGED_DIR:-}"
  check_staged "$staged"
  target_checkout
  command -v git >/dev/null 2>&1 || fail "git is not on PATH."

  base="$(plain_git -C "$target" symbolic-ref -q --short HEAD || true)"
  [[ -n "$base" ]] || fail "the target checkout is not on a branch; set target_branch."
  [[ -z "$target_branch" || "$base" == "$target_branch" ]] \
    || fail "the target checkout is on '$base', not target_branch '$target_branch'."
  if [[ "$mode" == pr ]]; then
    [[ "$pr_branch" != "$base" ]] || fail "pr_branch '$pr_branch' is the branch the pull request would go to."
  fi

  hit=0
  i=0
  while [[ "$i" -lt "${#sources[@]}" ]]; do
    # Each segment of the output directory that exists is a real
    # directory: a symlink there would write outside the repository.
    part="$target"
    if [[ "${outputs[$i]}" != "." ]]; then
      rest="${outputs[$i]}"
      while :; do
        seg="${rest%%/*}"
        part="$part/$seg"
        if [[ -L "$part" || ( -e "$part" && ! -d "$part" ) ]]; then
          fail "output_dirs entry '${outputs[$i]}': '$seg' in the target repository is not a directory."
        fi
        [[ -d "$part" ]] || mkdir "$part"
        [[ "$rest" == */* ]] || break
        rest="${rest#*/}"
      done
    fi
    # check_staged left only plainly named, regular .md files here, so the
    # glob names every one of them.
    for f in "$staged/$i"/*.md; do
      [[ -f "$f" && ! -L "$f" ]] || fail "the staged documentation for root $i changed while it was applied."
      name="${f##*/}"
      if [[ "${outputs[$i]}" == "." ]]; then rel="$name"; else rel="${outputs[$i]}/$name"; fi
      if ! wanted "$rel"; then echo "left out: $rel"; continue; fi
      dest="$target/$rel"
      if [[ -L "$dest" || ( -e "$dest" && ! -f "$dest" ) ]]; then
        fail "'$rel' in the target repository is not a regular file; it is not overwritten."
      fi
      cat -- "$f" > "$dest"
      plain_git -C "$target" add -- "$rel" \
        || fail "git cannot add '$rel'. A path the target repository ignores is not published."
      hit=$((hit + 1))
    done
    i=$((i + 1))
  done
  [[ "$hit" -ge 1 ]] || fail "include and exclude leave none of the $total generated file(s) to publish."

  output "base=$base"
  if plain_git -C "$target" diff --cached --quiet; then
    echo "The documentation in the target repository is already current; nothing to publish."
    summary "### Documentation refresh" "" "No change: the $hit generated file(s) equal what \`$base\` holds."
    output "changed=false"
    output "files=0"
    return 0
  fi
  count="$(plain_git -C "$target" diff --cached --name-only | wc -l | tr -d ' ')"
  cur="$base"
  if [[ "$mode" == pr ]]; then
    plain_git -C "$target" checkout -q -B "$pr_branch" || fail "cannot create branch '$pr_branch'."
    cur="$pr_branch"
  fi
  GIT_AUTHOR_NAME="$user_name" GIT_AUTHOR_EMAIL="$user_email" \
  GIT_COMMITTER_NAME="$user_name" GIT_COMMITTER_EMAIL="$user_email" \
    plain_git -C "$target" commit -q -m "$message" || fail "git commit failed."
  sha="$(plain_git -C "$target" rev-parse --verify -q HEAD)"
  echo "Committed $count file(s) on '$cur' as $sha."
  output "changed=true"
  output "files=$count"
  output "branch=$cur"
  output "sha=$sha"
}

do_push() {
  local try
  read_settings
  target_checkout
  command -v git >/dev/null 2>&1 || fail "git is not on PATH."
  # git as the step configured it: the outbound hooks and the credential
  # are configuration in the environment.
  genv=(env GIT_TERMINAL_PROMPT=0 git -C "$target")
  cur="$("${genv[@]}" symbolic-ref -q --short HEAD || true)"
  [[ -n "$cur" ]] || fail "the target checkout is not on a branch."
  if [[ "$mode" == pr ]]; then
    [[ "$cur" == "$pr_branch" ]] || fail "the target checkout is on '$cur', not pr_branch '$pr_branch'; nothing was committed to push."
    # Each run rebuilds the branch from the base, so the push replaces it.
    # Only a branch this workflow made is replaced: never the default
    # branch, and never one whose head is somebody else's commit.
    list="$("${genv[@]}" ls-remote --symref origin HEAD "refs/heads/$pr_branch")" \
      || fail "cannot read the branches of the target repository. 403 or 404 means the token cannot read it."
    head_ref="$(awk '$1 == "ref:" && $3 == "HEAD" { sub("^refs/heads/", "", $2); print $2; exit }' <<< "$list")"
    [[ "$head_ref" != "$pr_branch" ]] \
      || fail "pr_branch '$pr_branch' is the default branch of the target repository; it is not replaced."
    old="$(awk -v r="refs/heads/$pr_branch" '$2 == r { print $1; exit }' <<< "$list")"
    if [[ -z "$old" ]]; then
      "${genv[@]}" push origin "HEAD:refs/heads/$pr_branch" \
        || fail "cannot push '$pr_branch'. 403 means the token cannot write to the repository; GH013 means a ruleset refuses the branch."
    else
      [[ "$old" =~ ^[0-9a-f]{40,64}$ ]] || fail "cannot read the head of '$pr_branch' on the remote."
      "${genv[@]}" fetch -q --depth 1 origin "$old" || fail "cannot fetch the head of '$pr_branch' from the remote."
      got="$("${genv[@]}" log -1 --format='%ae|%s' "$old" || true)"
      [[ "$got" == "$user_email|${message%%"$nl"*}" ]] \
        || fail "'$pr_branch' exists in the target repository and its head is not a commit of this workflow (commit_user_email and the first line of commit_message). It is not replaced: delete the branch or name another pr_branch."
      "${genv[@]}" push "--force-with-lease=refs/heads/$pr_branch:$old" origin "HEAD:refs/heads/$pr_branch" \
        || fail "cannot replace '$pr_branch'. It moved during the run, the token cannot write to the repository (403), or a ruleset refuses the push (GH013)."
    fi
  else
    [[ -z "$target_branch" || "$cur" == "$target_branch" ]] \
      || fail "the target checkout is on '$cur', not target_branch '$target_branch'."
    pushed=0
    for try in 1 2 3; do
      if "${genv[@]}" push origin "HEAD:refs/heads/$cur"; then pushed=1; break; fi
      [[ "$try" -lt 3 ]] || break
      # The branch moved in between: replay the commit on top of it.
      if ! GIT_COMMITTER_NAME="$user_name" GIT_COMMITTER_EMAIL="$user_email" \
          "${genv[@]}" pull -q --rebase origin "$cur"; then
        # A rebase that stopped is a conflict; anything else is the remote
        # refusing the fetch, and the push before it.
        if [[ -d "$target/.git/rebase-merge" || -d "$target/.git/rebase-apply" ]]; then
          "${genv[@]}" rebase --abort > /dev/null 2>&1 || true
          fail "'$cur' changed the same files while publishing; run again to generate on top of it."
        fi
        fail "cannot push '$cur', and cannot fetch it either. 403 or 404 means the token cannot reach the repository."
      fi
    done
    [[ "$pushed" == 1 ]] \
      || fail "cannot push '$cur' after 3 attempts. GH013 means a ruleset requires a pull request (use update_mode pr); 403 means the token cannot write to the repository."
  fi
  sha="$("${genv[@]}" rev-parse --verify -q HEAD)"
  echo "Pushed $sha to '$cur'."
  summary "### Documentation refresh" "" "Pushed \`$sha\` to \`$cur\`."
  output "pushed=true"
  output "sha=$sha"
}

case "${1:-}" in
  plan) do_plan ;;
  generate) do_generate ;;
  check) do_check ;;
  apply) do_apply ;;
  push) do_push ;;
  *) echo "usage: docs_refresh.sh plan|generate|check|apply|push (settings in the environment)" >&2; exit 2 ;;
esac
