#!/usr/bin/env bash
# SCRIPT: netlify_deploy.sh
# DESCRIPTION: The steps of netlify-deploy.yml: pack the built site, check
#              a deploy before anything is sent, and send the files to the
#              Netlify API (scripts/netlify_api.py).
#
#   stage   Check PROJECT_DIR (scripts/netlify_site_check.py project), copy
#           SOURCE_DIR without PAYLOAD_EXCLUDES and pack it as
#           OUT_DIR/payload.tar.gz with one top-level directory, payload/.
#           Never packed: a name that starts with a dot other than
#           .well-known (.git, .env, .netlify), and __MACOSX. A symlink is
#           packed as the file or directory it points at. Refused: a
#           source outside SOURCE_ROOT, a device, fifo or socket, a symlink
#           that is absolute, holds `..`, points at nothing or points at a
#           directory it is in, a name with
#           a control character or a backslash, and what plan refuses in
#           the payload.
#   plan    Check PAYLOAD_DIR (scripts/netlify_site_check.py check) and the
#           settings. No secret is read and Netlify is not contacted.
#   deploy  The checks of plan, then the deploy.
#
#   SOURCE_DIR         stage: the directory that is deployed (publish_dir)
#   PROJECT_DIR        stage: the project directory (netlify.toml is here)
#   SOURCE_ROOT        stage: both must resolve inside this directory
#   OUT_DIR            stage: an existing directory for payload.tar.gz
#   PAYLOAD_EXCLUDES   stage: comma-separated rsync exclude patterns
#   PAYLOAD_DIR        plan, deploy: the unpacked payload
#   DEPLOY_SITE_ID     plan, deploy: the Netlify site ID
#   DEPLOY_PRODUCTION  plan, deploy: true publishes the deploy as the site,
#                      false makes a draft deploy with its own URL.
#                      Default true
#                      None of these is named NETLIFY_*.
#   NETLIFY_AUTH_TOKEN deploy: the token
#
#              No Netlify CLI runs, and no npm package: the deploy is the
#              file digest API, spoken by scripts/netlify_api.py with the
#              Python standard library. Netlify builds nothing, nothing of
#              the payload runs on the runner, and no netlify.toml,
#              function, edge function or plugin is read, bundled or sent.
#              The token reaches that one process as NETLIFY_AUTH_TOKEN in
#              its environment only. It is never an argument, never printed
#              and never written to a file. The process starts with no
#              environment but the few variables set here, a PATH that
#              holds no program, a private HOME that is removed on exit,
#              and nothing on stdin.
#
#              Writes `files` (and, for plan and deploy, `deployed`, `url`
#              and `deploy_id`) to GITHUB_OUTPUT when it is set.
# USAGE: env SOURCE_DIR=dist PROJECT_DIR=. SOURCE_ROOT=. OUT_DIR=/tmp/out bash scripts/netlify_deploy.sh stage
#        env PAYLOAD_DIR=/tmp/in/payload DEPLOY_SITE_ID=<uuid> bash scripts/netlify_deploy.sh plan
#        env PAYLOAD_DIR=/tmp/in/payload DEPLOY_SITE_ID=<uuid> NETLIFY_AUTH_TOKEN=... \
#          bash scripts/netlify_deploy.sh deploy
# EXIT: 0 done, 1 refused or failed, 2 usage.
# ----------------------------------------------------
# Functions the caller exported, before the first command: one named rsync,
# curl or set would run in place of it. The assignment turns posix mode on,
# where `unset` is the builtin whatever functions exist. The loop runs with
# it off again: bash 3.2 in posix mode does not unset a name with a hyphen
# (ssh-keygen).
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
export LC_ALL=C

# This script's own variables first: one the caller exported under the same
# name would stay exported and hand its value to rsync, tar and python3.
# run_api starts netlify_api.py from an emptied environment.
unset -v here nl cr token api_origin api_script api_home py site_id production target payload files bytes cleanup_dir here_v
unset -v candidate src root project out tree found list item pypath tomlpy checked excludes tmp rc url deploy_id uploaded

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
fail() { echo "::error::netlify_deploy: $*" >&2; exit 1; }
output() { if [[ -n "${GITHUB_OUTPUT:-}" ]]; then echo "$1" >> "$GITHUB_OUTPUT"; fi; }
summary() { if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then printf '%s\n' "$@" >> "$GITHUB_STEP_SUMMARY"; fi; }

nl=$'\n'; cr=$'\r'
# Out of the environment before anything starts: only the one process that
# talks to the API gets it back. The names are the ones Netlify's own tools
# read a login or an address from.
token="${NETLIFY_AUTH_TOKEN:-}"
unset NETLIFY_AUTH_TOKEN NETLIFY_API_URL NETLIFY_SITE_ID NETLIFY_ACCOUNT_ID
# The Netlify API. No variable and no input changes it.
api_origin="https://api.netlify.com"
api_script="$here/netlify_api.py"
cleanup_dir=""
cleanup() { if [[ -n "$cleanup_dir" ]]; then rm -rf -- "$cleanup_dir"; fi; }
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

# /usr/bin/python3 where there is one: the deploy job's PATH is not
# trusted to name it.
python_bin() {
  if [[ -x /usr/bin/python3 ]]; then echo /usr/bin/python3; return; fi
  [[ "${1:-}" != system ]] || fail "/usr/bin/python3 is missing; the deploy runner needs Python 3.8 or later to check and send the payload"
  command -v python3 || fail "python3 is not on PATH; the build runner needs Python 3.8 or later to check the site"
}

# A Python that reads TOML (3.11), for a project with a netlify.toml: the
# one a python_version step put on PATH, then the system's.
toml_python() {
  local candidate
  for candidate in "$(command -v python3 || true)" /usr/bin/python3; do
    if [[ -n "$candidate" && -x "$candidate" ]] && "$candidate" -I -c 'import tomllib' 2> /dev/null; then
      echo "$candidate"; return
    fi
  done
  fail "the project has a netlify.toml, and reading it takes Python 3.11 or later on the build runner (python_version sets one up)"
}

# Sets production and target.
read_target() {
  production="${DEPLOY_PRODUCTION:-true}"
  case "$production" in
    true) target=production ;;
    false) target=draft ;;
    *) fail "production must be true or false" ;;
  esac
}

stage() {
  local src root project out tree found list item pypath tomlpy checked
  local -a excludes=()
  [[ -n "${SOURCE_DIR:-}" && -n "${PROJECT_DIR:-}" && -n "${SOURCE_ROOT:-}" && -n "${OUT_DIR:-}" ]] \
    || fail "stage needs SOURCE_DIR, PROJECT_DIR, SOURCE_ROOT and OUT_DIR"
  root="$(cd "$SOURCE_ROOT" && pwd -P)" || fail "SOURCE_ROOT is not a directory"
  [[ -d "$PROJECT_DIR" ]] || fail "working_directory is not a directory in the checkout"
  project="$(cd "$PROJECT_DIR" && pwd -P)" || fail "working_directory cannot be read"
  case "$project/" in
    "$root"/*) ;;
    *) fail "working_directory resolves outside the checkout" ;;
  esac
  [[ -d "$SOURCE_DIR" ]] \
    || fail "publish_dir is not a directory in working_directory. The build makes it: build_command, or files that are committed."
  src="$(cd "$SOURCE_DIR" && pwd -P)" || fail "publish_dir cannot be read"
  case "$src/" in
    "$root"/*) ;;
    *) fail "publish_dir resolves outside the checkout" ;;
  esac
  [[ -d "$OUT_DIR" && ! -L "$OUT_DIR" ]] || fail "OUT_DIR is not a directory"
  out="$(cd "$OUT_DIR" && pwd -P)"
  case "$out/" in
    "$src"/*) fail "OUT_DIR is inside publish_dir" ;;
  esac
  command -v rsync >/dev/null 2>&1 || fail "rsync is not on PATH; the build runner needs rsync to pack the site"
  command -v tar >/dev/null 2>&1 || fail "tar is not on PATH; the build runner needs tar to pack the site"
  pypath="$(python_bin)"

  # What this deploy cannot carry is refused here, where the project is.
  if [[ -e "$project/netlify.toml" || -L "$project/netlify.toml" ]]; then
    tomlpy="$(toml_python)"
    "$tomlpy" -I "$here/netlify_site_check.py" project "$project" \
      || fail "the project was refused (above); nothing was packed"
  else
    "$pypath" -I "$here/netlify_site_check.py" project "$project" \
      || fail "the project was refused (above); nothing was packed"
  fi

  list="${PAYLOAD_EXCLUDES:-}"
  case "$list" in
    *[[:cntrl:]]*) fail "payload_excludes holds a control character; it is one line of comma-separated patterns" ;;
  esac
  while [[ -n "$list" ]]; do
    item="${list%%,*}"
    if [[ "$list" == *,* ]]; then list="${list#*,}"; else list=""; fi
    item="${item#"${item%%[![:space:]]*}"}"
    item="${item%"${item##*[![:space:]]}"}"
    [[ -n "$item" ]] || continue
    excludes+=("--exclude=$item")
  done

  tree="$(mktemp -d "$out/tree.XXXXXX")"
  cleanup_dir="$tree"
  mkdir "$tree/links" "$tree/payload"
  # First match wins. The caller's excludes first, so one of them can leave
  # .well-known out; then every other name that starts with a dot (.git,
  # .env, the library's own checkouts) and __MACOSX, at any depth.
  rsync -a ${excludes[@]+"${excludes[@]}"} --include=.well-known --exclude='.*' --exclude='__MACOSX*' \
    -- "$src/" "$tree/links/" \
    || fail "cannot copy publish_dir"

  found="$(find "$tree/links" ! -type f ! -type d ! -type l -print | head -n 1)"
  [[ -z "$found" ]] || fail "'${found#"$tree/links/"}' is a device, fifo or socket. Leave it out with payload_excludes."
  found="$(find "$tree/links" \( -name '*[[:cntrl:]]*' -o -name '*\\*' \) -print | head -n 1 | tr -d '[:cntrl:]')"
  [[ -z "$found" ]] || fail "a name in publish_dir holds a control character or a backslash ('${found#"$tree/links/"}'). Leave it out with payload_excludes."
  while IFS= read -r found; do
    case "/$(readlink "$found")/" in
      //*|*/../*) fail "the symlink '${found#"$tree/links/"}' is absolute or holds '..'. Only a relative link that points down is followed: leave it out with payload_excludes." ;;
    esac
  done < <(find "$tree/links" -type l -print)
  # Netlify takes files. A link is sent as what it points at, copied here,
  # in the job with no token; a link to something left out points at nothing.
  rsync -aL -- "$tree/links/" "$tree/payload/" \
    || fail "a symlink in publish_dir points at nothing that is packed, or at a directory it is in. Leave it out with payload_excludes."
  rm -rf -- "$tree/links"
  # What the deploy job refuses, refused here first.
  checked="$("$pypath" -I "$here/netlify_site_check.py" check "$tree/payload")" \
    || fail "the site was refused (above); nothing was packed"
  files="$(sed -n 's/^files=//p' <<< "$checked" | tail -n 1)"
  (cd "$tree" && COPYFILE_DISABLE=1 tar -czf "$out/payload.tar.gz" payload) \
    || fail "cannot pack the payload"
  output "files=$files"
  echo "Packed $files file(s) for the deploy job."
}

# The settings a dry run can check. Sets payload, site_id, production,
# target, files, bytes and py.
check_settings() {
  local checked
  payload="${PAYLOAD_DIR:-}"
  [[ -n "$payload" && -d "$payload" && ! -L "$payload" ]] || fail "PAYLOAD_DIR is not a directory"
  payload="$(cd "$payload" && pwd -P)"
  site_id="${DEPLOY_SITE_ID:-}"
  [[ -n "$site_id" ]] || fail "site_id is empty; it is the site's ID (Project ID) in its settings on Netlify"
  [[ "$site_id" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]] \
    || fail "site_id is not a Netlify site ID (lowercase hex in five groups, such as 01234567-89ab-cdef-0123-456789abcdef). A site name is not taken."
  read_target
  py="$(python_bin system)"
  checked="$("$py" -I "$here/netlify_site_check.py" check "$payload")" \
    || fail "the payload was refused (above); nothing was sent"
  files="$(sed -n 's/^files=//p' <<< "$checked" | tail -n 1)"
  bytes="$(sed -n 's/^bytes=//p' <<< "$checked" | tail -n 1)"
  [[ "$files" =~ ^[0-9]+$ && "$bytes" =~ ^[0-9]+$ ]] || fail "the payload check reported no file count"
}

describe() {
  echo "site: $site_id"
  echo "target: $target"
  echo "files: $files"
  echo "bytes: $bytes"
}

plan() {
  check_settings
  describe
  output "files=$files"
  output "deployed=false"
  output "url="
  output "deploy_id="
  summary "### Netlify deploy" "" "- Site: \`$site_id\`" "- Target: $target" "- Files in the payload: $files" \
    "" "Checked. This step sent nothing."
}

# A private directory for the one process with the token: its HOME, its
# temp files, and an empty directory that is its whole PATH. Sets api_home.
private_home() {
  local tmp
  umask 077
  tmp="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/netlify-deploy.XXXXXX")"
  cleanup_dir="$tmp"
  chmod 700 "$tmp"
  mkdir "$tmp/home" "$tmp/home/bin" "$tmp/home/tmp"
  api_home="$tmp/home"
}

# run_api <stdout file>
# scripts/netlify_api.py with nothing of this shell's environment. The
# environment is built here, not by env(1), so the token is in no argument
# list. Every exported name goes first, and only the positional parameter
# and the variables unset at the top of this script are read after that: a
# name the caller exported cannot stand in for one of them.
run_api() {
  (
    for here_v in $(compgen -e); do unset "$here_v" 2>/dev/null || true; done
    # An exported function travels in the environment too.
    while read -r _ _ here_v; do unset -f "$here_v" 2>/dev/null || true; done < <(declare -Fx)
    unset here_v
    export PATH="$api_home/bin" HOME="$api_home" TMPDIR="$api_home/tmp" LANG=C.UTF-8
    export NETLIFY_AUTH_TOKEN="$token"
    cd "$api_home"
    exec "$py" -I "$api_script" deploy "$api_origin" "$site_id" "$target" "$payload" < /dev/null > "$1"
  )
}

deploy() {
  local rc url deploy_id uploaded
  check_settings

  # A pasted secret often ends with a line break.
  token="${token//$cr/}"; token="${token%"$nl"}"
  [[ -n "${token//[[:space:]]/}" ]] \
    || fail "netlify_auth_token is not set. Pass the secret to the workflow by name; with the environment input, it is that GitHub Environment's. Create one under User settings, Applications, Personal access tokens on Netlify."
  case "$token" in
    *[![:graph:]]*) fail "netlify_auth_token holds white space, a control character or a character that is not ASCII; it is one word" ;;
  esac
  private_home

  describe
  echo "::group::Netlify deploy"
  rc=0
  run_api "$api_home/stdout" || rc=$?
  echo "::endgroup::"
  unset token
  if [[ "$rc" != 0 ]]; then
    # The last created= line of the process: maybe from the moment the
    # create is sent, false or true once an answer says which.
    case "$(sed -n 's/^created=//p' "$api_home/stdout" | tail -n 1)" in
      maybe) fail "the deploy failed (above): the request that creates it got no clear answer and is not sent again. A deploy may have been created, and nothing cancelled it: the site's Deploys page on Netlify shows it." ;;
      true) fail "the deploy failed (above) after it was created. It was asked to cancel, and the lines above say what Netlify answered: the site's Deploys page on Netlify shows the deploy." ;;
      *) fail "the deploy failed (above). No deploy was created." ;;
    esac
  fi

  deploy_id="$(sed -n 's/^deploy_id=//p' "$api_home/stdout" | tail -n 1)"
  url="$(sed -n 's/^url=//p' "$api_home/stdout" | tail -n 1)"
  uploaded="$(sed -n 's/^uploaded=//p' "$api_home/stdout" | tail -n 1)"
  [[ "$deploy_id" =~ ^[A-Za-z0-9]{1,64}$ ]] || fail "the deploy reported no deploy ID"
  [[ "$url" =~ ^https://[A-Za-z0-9.-]+$ ]] || url=""
  [[ "$uploaded" =~ ^[0-9]+$ ]] || uploaded=0
  output "files=$files"
  output "deployed=true"
  output "url=$url"
  output "deploy_id=$deploy_id"
  summary "" "Deployed \`$site_id\` ($target), deploy \`$deploy_id\`: $files file(s), $uploaded uploaded.${url:+ $url}"
  echo "::notice::Deployed $site_id to Netlify ($target), deploy $deploy_id${url:+: $url}"
}

case "${1:-}" in
  stage) stage ;;
  plan) plan ;;
  deploy) deploy ;;
  *) echo "usage: netlify_deploy.sh stage|plan|deploy" >&2; exit 2 ;;
esac
