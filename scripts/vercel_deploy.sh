#!/usr/bin/env bash
# SCRIPT: vercel_deploy.sh
# DESCRIPTION: The steps of vercel-deploy.yml: run `vercel build`, pack the
#              build output, check a deploy before anything is sent, and
#              run `vercel deploy --prebuilt` with the pinned CLI.
#
#   build   Run `vercel build` in the current directory (build job, no
#           token). Without a .vercel/project.json it writes one that
#           names the project and holds no settings: the build takes its
#           settings from vercel.json.
#   stage   Copy SOURCE_DIR without PAYLOAD_EXCLUDES and pack it as
#           OUT_DIR/payload.tar.gz with one top-level directory, payload/.
#           Always packed: .vercel/output and every file a function's
#           filePathMap names. Never packed: a .git at the root, and anything in .vercel
#           but output, routes.json and vercel.json. Refused: a source
#           outside SOURCE_ROOT, a tree without .vercel/output, a device,
#           fifo or socket, a symlink that is absolute or holds `..`, a
#           name with a control character or a backslash, and what plan
#           refuses in the payload.
#   plan    Check PAYLOAD_DIR (scripts/vercel_output_check.py), the
#           settings and the CLI binary. No secret is read and Vercel is
#           not contacted.
#   deploy  The checks of plan, then `vercel deploy --prebuilt` in
#           PAYLOAD_DIR.
#
#   SOURCE_DIR         stage: the project directory (.vercel/output is in it)
#   SOURCE_ROOT        stage: SOURCE_DIR must resolve inside this directory
#   OUT_DIR            stage: an existing directory for payload.tar.gz
#   PAYLOAD_EXCLUDES   stage: comma-separated rsync exclude patterns
#   DEPLOY_PRODUCTION  build, stage, plan, deploy: true is the production
#                      target (`--prod`), false is preview. Default true
#   PAYLOAD_DIR        plan, deploy: the unpacked payload
#   DEPLOY_PROJECT_ID  build, plan, deploy: the Vercel project ID
#   DEPLOY_ORG_ID      build, plan, deploy: the team (or user) ID that owns it
#                      None of these is named VERCEL_*: the CLI reads
#                      settings from variables with that prefix.
#   VC_BIN             build, plan, deploy: the binary install_vercel.sh
#                      unpacked (an absolute path)
#   VC_VERSION         build, plan, deploy: the version that binary must report
#   VERCEL_TOKEN       deploy: the token
#
#              Nothing is built on Vercel (`--prebuilt`) and nothing of the
#              payload runs on the runner. The CLI is started with
#              `--local-config`, so it never compiles or runs a vercel.ts
#              and never loads a .env; with a PATH that holds no program,
#              so it starts neither git nor Node; with no environment but
#              the few variables set here; and with nothing on stdin, so it
#              answers no question (`--yes` is never passed).
#              The token reaches the CLI as VERCEL_TOKEN in its environment
#              only. It is never an argument, never printed and never
#              written to a file by this script. The CLI runs with a
#              private HOME and global config directory that are removed on
#              exit, with its telemetry and its update check off.
#
#              Writes `files` (and, for plan and deploy, `deployed` and
#              `url`) to GITHUB_OUTPUT when it is set.
# USAGE: env VC_BIN=/tmp/vercel VC_VERSION=X.Y.Z DEPLOY_PROJECT_ID=prj_x \
#          DEPLOY_ORG_ID=team_x bash scripts/vercel_deploy.sh build
#        env SOURCE_DIR=. SOURCE_ROOT=. OUT_DIR=/tmp/out bash scripts/vercel_deploy.sh stage
#        env PAYLOAD_DIR=/tmp/in/payload DEPLOY_PROJECT_ID=prj_x DEPLOY_ORG_ID=team_x \
#          VC_BIN=/tmp/vercel VC_VERSION=X.Y.Z bash scripts/vercel_deploy.sh plan
#        env PAYLOAD_DIR=/tmp/in/payload DEPLOY_PROJECT_ID=prj_x DEPLOY_ORG_ID=team_x \
#          VC_BIN=/tmp/vercel VC_VERSION=X.Y.Z VERCEL_TOKEN=... bash scripts/vercel_deploy.sh deploy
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

# This script's own variables first: one the caller exported under the same
# name would stay exported and hand its value to rsync, python3 and
# `vercel build`. run_cli starts the CLI from an emptied environment.
unset -v here nl cr token vc want cli_home project_id org_id production target payload files local_config cleanup_dir here_v
unset -v tmp got rc args src root out tree found list item py excludes checked url config
unset -v LC_ALL NO_UPDATE_NOTIFIER VERCEL_ORG_ID VERCEL_PROJECT_ID VERCEL_TELEMETRY_DISABLED
export LC_ALL=C

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
fail() { echo "::error::vercel_deploy: $*" >&2; exit 1; }
output() { if [[ -n "${GITHUB_OUTPUT:-}" ]]; then echo "$1" >> "$GITHUB_OUTPUT"; fi; }
summary() { if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then printf '%s\n' "$@" >> "$GITHUB_STEP_SUMMARY"; fi; }

nl=$'\n'; cr=$'\r'
# Out of the environment before anything starts: only the one
# `vercel deploy` call gets it back. The names are the ones the CLI reads a
# login from.
token="${VERCEL_TOKEN:-}"
unset VERCEL_TOKEN VERCEL_AUTH_TOKEN VERCEL_OIDC_TOKEN
project_id=""; org_id=""
cleanup_dir=""
cleanup() { if [[ -n "$cleanup_dir" ]]; then rm -rf -- "$cleanup_dir"; fi; }
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

count_files() { find "$1" -type f -print | wc -l | tr -d ' '; }

# /usr/bin/python3 where there is one: the deploy job's PATH is not
# trusted to name it.
python_bin() {
  if [[ -x /usr/bin/python3 ]]; then echo /usr/bin/python3; return; fi
  [[ "${1:-}" != system ]] || fail "/usr/bin/python3 is missing; the deploy runner needs Python 3.8 or later to check the payload"
  command -v python3 || fail "python3 is not on PATH; the build runner needs Python 3.8 or later to check the build output"
}

# Sets vc and want: the binary and the version it must report.
read_cli() {
  vc="${VC_BIN:-}"
  want="${VC_VERSION:-}"
  [[ "$vc" == /* && -f "$vc" && ! -L "$vc" && -x "$vc" ]] \
    || fail "VC_BIN is not the Vercel CLI binary; scripts/install_vercel.sh installs the pinned release"
  [[ "$want" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "VC_VERSION is not a release version"
}

# Sets production and target.
read_target() {
  production="${DEPLOY_PRODUCTION:-true}"
  case "$production" in
    true) target=production ;;
    false) target=preview ;;
    *) fail "production must be true or false" ;;
  esac
}

# Sets project_id, org_id, production and target.
read_project() {
  project_id="${DEPLOY_PROJECT_ID:-}"
  org_id="${DEPLOY_ORG_ID:-}"
  [[ -n "$project_id" ]] || fail "project_id is empty; it is the Project ID in the project's settings on Vercel"
  [[ "$project_id" =~ ^[A-Za-z0-9_]{1,64}$ ]] \
    || fail "project_id is not a Vercel project ID (letters, digits and _, such as prj_...)"
  [[ -n "$org_id" ]] || fail "org_id is empty; it is the Team ID (or the user ID of a personal account) that owns the project"
  [[ "$org_id" =~ ^[A-Za-z0-9_]{1,64}$ ]] \
    || fail "org_id is not a Vercel team or user ID (letters, digits and _, such as team_...)"
  read_target
}

# A private directory for the CLI: its HOME, its global config, its temp
# files, and an empty directory that is its whole PATH. Sets cli_home.
private_home() {
  local tmp
  umask 077
  tmp="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/vercel-deploy.XXXXXX")"
  cleanup_dir="$tmp"
  chmod 700 "$tmp"
  mkdir "$tmp/home" "$tmp/home/bin" "$tmp/home/tmp" "$tmp/home/global"
  cli_home="$tmp/home"
}

# run_cli <stdout file> <token: yes|no> <directory> <argument>...
# The CLI with nothing of this shell's environment. The environment is
# built here, not by env(1), so the token is in no argument list. Every
# exported name goes first, and only positional parameters and the
# variables unset at the top of this script are read after that: a name
# the caller exported cannot stand in for one of them.
run_cli() {
  (
    for here_v in $(compgen -e); do unset "$here_v" 2>/dev/null || true; done
    # An exported function travels in the environment too.
    while read -r _ _ here_v; do unset -f "$here_v" 2>/dev/null || true; done < <(declare -Fx)
    unset here_v
    export PATH="$cli_home/bin" HOME="$cli_home" TMPDIR="$cli_home/tmp" LANG=C.UTF-8 CI=1 NO_COLOR=1
    export XDG_CONFIG_HOME="$cli_home/xdg/config" XDG_DATA_HOME="$cli_home/xdg/data"
    export XDG_CACHE_HOME="$cli_home/xdg/cache" XDG_STATE_HOME="$cli_home/xdg/state"
    export VERCEL_TELEMETRY_DISABLED=1 NO_UPDATE_NOTIFIER=1
    if [[ "$2" == yes ]]; then
      export VERCEL_TOKEN="$token" VERCEL_ORG_ID="$org_id" VERCEL_PROJECT_ID="$project_id"
    fi
    cd "$3"
    exec "$vc" "${@:4}" < /dev/null > "$1"
  )
}

# The binary starts and is the pinned version. Needs read_cli and private_home.
check_cli() {
  local got
  run_cli "$cli_home/version" no "$cli_home" --version 2> /dev/null \
    || fail "the Vercel CLI binary does not start on this runner ('vercel --version' failed)"
  got="$(head -n 1 "$cli_home/version" | tr -d '[:space:]')"
  [[ "$got" == "$want" ]] || fail "the Vercel CLI binary is not the pinned $want"
}

build() {
  local rc
  local -a args
  read_cli
  read_project
  private_home
  check_cli
  # No settings are pulled: that takes the token. The build reads
  # vercel.json; a project.json already in the tree is the caller's.
  if [[ ! -e .vercel/project.json && ! -L .vercel/project.json ]]; then
    [[ ! -L .vercel ]] || fail ".vercel is a symlink"
    mkdir -p .vercel
    printf '{"projectId":"%s","orgId":"%s","settings":{}}\n' "$project_id" "$org_id" > .vercel/project.json
  fi
  args=(build)
  if [[ "$production" == true ]]; then args+=(--prod); fi
  echo "::group::vercel build"
  rc=0
  # The step's own environment and PATH: this is the caller's build.
  VERCEL_TELEMETRY_DISABLED=1 NO_UPDATE_NOTIFIER=1 "$vc" "${args[@]}" < /dev/null || rc=$?
  echo "::endgroup::"
  [[ "$rc" == 0 ]] || fail "vercel build exited $rc"
  [[ -f .vercel/output/config.json ]] || fail "vercel build left no .vercel/output/config.json"
}

stage() {
  local src root out tree found files list item py
  local -a excludes=()
  [[ -n "${SOURCE_DIR:-}" && -n "${SOURCE_ROOT:-}" && -n "${OUT_DIR:-}" ]] \
    || fail "stage needs SOURCE_DIR, SOURCE_ROOT and OUT_DIR"
  [[ -d "$SOURCE_DIR" ]] || fail "working_directory is not a directory in the checkout"
  src="$(cd "$SOURCE_DIR" && pwd -P)" || fail "working_directory cannot be read"
  root="$(cd "$SOURCE_ROOT" && pwd -P)" || fail "SOURCE_ROOT is not a directory"
  case "$src/" in
    "$root"/*) ;;
    *) fail "working_directory resolves outside the checkout" ;;
  esac
  [[ -d "$OUT_DIR" && ! -L "$OUT_DIR" ]] || fail "OUT_DIR is not a directory"
  out="$(cd "$OUT_DIR" && pwd -P)"
  case "$out/" in
    "$src"/*) fail "OUT_DIR is inside the project directory" ;;
  esac
  command -v rsync >/dev/null 2>&1 || fail "rsync is not on PATH; the build runner needs rsync to pack the build output"
  command -v tar >/dev/null 2>&1 || fail "tar is not on PATH; the build runner needs tar to pack the build output"
  py="$(python_bin)"
  read_target
  [[ -d "$src/.vercel/output" && ! -L "$src/.vercel" && ! -L "$src/.vercel/output" ]] \
    || fail "there is no .vercel/output in working_directory. The build makes it: \`vercel build\` (vercel_build), or a build_command that writes the Build Output API."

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
  mkdir "$tree/payload"
  # First match wins. The library's own checkouts and .git are never part
  # of a deploy; of .vercel only the build output, routes.json and a
  # compiled vercel.json are, and no exclude of the caller's trims them.
  rsync -a --exclude=/.ci-helpers-scripts --exclude=/.ci-helpers-publication --exclude=/.git \
    --include=/.vercel/ --include=/.vercel/output/ --include='/.vercel/output/**' --include=/.vercel/routes.json \
    --include=/.vercel/vercel.json --exclude='/.vercel/*' \
    ${excludes[@]+"${excludes[@]}"} -- "$src/" "$tree/payload/" \
    || fail "cannot copy the project directory"
  # A file a function maps (filePathMap) is deployed with it, so it is
  # packed whatever payload_excludes says, as a file: a link on the way to
  # it (node_modules of pnpm) is followed here, in the job with no token.
  "$py" -I "$here/vercel_output_check.py" refs "$src" "$tree/payload" > "$tree/refs" \
    || fail "cannot read the build output"
  if [[ -s "$tree/refs" ]]; then
    rsync -aL --from0 --files-from="$tree/refs" -- "$src/" "$tree/payload/" \
      || fail "cannot copy the files the functions map (filePathMap)"
  fi
  rm -f -- "$tree/refs"

  found="$(find "$tree/payload" ! -type f ! -type d ! -type l -print | head -n 1)"
  [[ -z "$found" ]] || fail "'${found#"$tree/payload/"}' is a device, fifo or socket. Leave it out with payload_excludes."
  found="$(find "$tree/payload" \( -name '*[[:cntrl:]]*' -o -name '*\\*' \) -print | head -n 1 | tr -d '[:cntrl:]')"
  [[ -z "$found" ]] || fail "a name in the project directory holds a control character or a backslash ('${found#"$tree/payload/"}'). Leave it out with payload_excludes."
  while IFS= read -r found; do
    case "/$(readlink "$found")/" in
      //*|*/../*) fail "the symlink '${found#"$tree/payload/"}' is absolute or holds '..'. Only a relative link that points down is sent: leave it out with payload_excludes." ;;
    esac
  done < <(find "$tree/payload" -type l -print)
  # What the deploy job refuses, refused here first.
  "$py" -I "$here/vercel_output_check.py" check "$tree/payload" "$target" > /dev/null \
    || fail "the build output was refused (above); nothing was packed"
  files="$(count_files "$tree/payload")"
  (cd "$tree" && COPYFILE_DISABLE=1 tar -czf "$out/payload.tar.gz" payload) \
    || fail "cannot pack the payload"
  output "files=$files"
  echo "Packed $files file(s) for the deploy job."
}

# The settings a dry run can check. Sets payload, project_id, org_id,
# production, target, files, local_config, vc, want and cli_home.
check_settings() {
  local py checked
  payload="${PAYLOAD_DIR:-}"
  [[ -n "$payload" && -d "$payload" && ! -L "$payload" ]] || fail "PAYLOAD_DIR is not a directory"
  payload="$(cd "$payload" && pwd -P)"
  read_project
  # The payload is the caller's, and the CLI reads it with the token.
  py="$(python_bin system)"
  checked="$("$py" -I "$here/vercel_output_check.py" check "$payload" "$target")" \
    || fail "the payload was refused (above); nothing was sent"
  local_config="$(sed -n 's/^local_config=//p' <<< "$checked" | tail -n 1)"
  files="$(count_files "$payload")"
  read_cli
  private_home
  check_cli
}

describe() {
  echo "project: $project_id"
  echo "org: $org_id"
  echo "target: $target"
  echo "files: $files"
  echo "config: ${local_config:-none}"
  echo "vercel: $want"
}

plan() {
  check_settings
  describe
  output "files=$files"
  output "deployed=false"
  output "url="
  summary "### Vercel deploy" "" "- Project: \`$project_id\`" "- Target: $target" "- Files in the payload: $files" \
    "- Vercel CLI: $want" "" "Checked. This step sent nothing."
}

deploy() {
  local rc url config
  local -a args
  check_settings

  # A pasted secret often ends with a line break.
  token="${token//$cr/}"; token="${token%"$nl"}"
  [[ -n "${token//[[:space:]]/}" ]] \
    || fail "vercel_token is not set. Pass the secret to the workflow by name; with the environment input, it is that GitHub Environment's. Create one under Account Settings, Tokens, scoped to the team that owns the project."
  case "$token" in
    *[[:cntrl:]]*|*[[:space:]]*) fail "vercel_token holds white space or a control character; it is one word" ;;
  esac

  # Always a config named here: without --local-config the CLI looks for
  # one itself, and compiles and runs a vercel.ts it finds.
  if [[ -n "$local_config" ]]; then
    config="$payload/$local_config"
  else
    config="$cli_home/vercel.json"
    printf '{}\n' > "$config"
  fi
  args=(deploy --prebuilt)
  if [[ "$production" == true ]]; then args+=(--prod); fi
  args+=(--global-config "$cli_home/global" --local-config "$config")

  describe
  echo "::group::vercel deploy --prebuilt"
  rc=0
  run_cli "$cli_home/stdout" yes "$payload" "${args[@]}" || rc=$?
  echo "::endgroup::"
  unset token
  [[ "$rc" == 0 ]] || fail "vercel deploy exited $rc. A deployment may have been created: the project's Deployments page on Vercel shows it."

  # The CLI prints the deployment URL, and nothing else, on stdout.
  url="$(head -n 1 "$cli_home/stdout" | tr -d '[:space:]')"
  [[ "$url" =~ ^https://[A-Za-z0-9.-]+$ ]] || url=""
  output "files=$files"
  output "deployed=true"
  output "url=$url"
  summary "" "Deployed \`$project_id\` ($target) with the Vercel CLI $want.${url:+ $url}"
  echo "::notice::Deployed $project_id to Vercel ($target)${url:+: $url}"
}

case "${1:-}" in
  build) build ;;
  stage) stage ;;
  plan) plan ;;
  deploy) deploy ;;
  *) echo "usage: vercel_deploy.sh build|stage|plan|deploy" >&2; exit 2 ;;
esac
