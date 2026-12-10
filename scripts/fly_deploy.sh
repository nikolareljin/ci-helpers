#!/usr/bin/env bash
# SCRIPT: fly_deploy.sh
# DESCRIPTION: The three steps of fly-deploy.yml: pack the app directory,
#              check a deploy before anything is sent, and run
#              `flyctl deploy` on it with the pinned flyctl.
#
#   stage   Copy SOURCE_DIR without PAYLOAD_EXCLUDES and pack it as
#           OUT_DIR/payload.tar.gz with one top-level directory, payload/.
#           Refused: a source outside SOURCE_ROOT, a device, fifo or socket,
#           a symlink that is absolute or holds `..`, a name with a control
#           character or a backslash, and a tree without DEPLOY_CONFIG.
#   plan    Check PAYLOAD_DIR, the settings, the config file
#           (scripts/fly_config_check.py: TOML, and every local file it
#           names is inside the payload) and the flyctl binary. No secret
#           is read and Fly.io is not contacted.
#   deploy  The checks of plan, then `flyctl deploy` in PAYLOAD_DIR.
#
#   SOURCE_DIR        stage: the app directory (fly.toml, the Dockerfile)
#   SOURCE_ROOT       stage: SOURCE_DIR must resolve inside this directory
#   OUT_DIR           stage: an existing directory for payload.tar.gz
#   PAYLOAD_EXCLUDES  stage: comma-separated rsync exclude patterns
#   CONFIG_SHA256     stage: the sha256 the config file had before
#                     build_command ran; a config that differs is refused
#   PAYLOAD_DIR       plan, deploy: the unpacked payload
#   DEPLOY_APP        plan, deploy: the Fly.io app (lower-case letters,
#                     digits and -)
#   DEPLOY_CONFIG     the config file, relative to the app directory;
#                     default fly.toml
#   DEPLOY_IMAGE      a prebuilt image to deploy (`--image`). Empty: Fly.io
#                     builds the payload on a remote builder
#   DEPLOY_STRATEGY   rolling, immediate, canary or bluegreen. Empty: the
#                     strategy in the config file
#                     None of these four is named FLY_*: flyctl reads
#                     settings from variables with that prefix.
#   FLYCTL            plan, deploy: the flyctl binary install_flyctl.sh
#                     unpacked (an absolute path)
#   FLYCTL_VERSION    plan, deploy: the version that binary must report
#   FLY_API_TOKEN     deploy: the token, e.g. from `fly tokens create deploy`
#
#              The build always runs on Fly.io (`--remote-only`): no Docker
#              and no code from the payload runs on the runner. flyctl
#              answers no question (`--yes` is never passed), so a deploy
#              that would replace a Machine with a volume stops.
#              The token reaches flyctl as FLY_API_TOKEN in its environment
#              only. It is never an argument, never printed and never
#              written to a file by this script. flyctl runs with a private
#              HOME that is removed on exit, with its update check and its
#              metrics off.
#
#              Writes `files` (and, for plan and deploy, `deployed`) to
#              GITHUB_OUTPUT when it is set.
# USAGE: env SOURCE_DIR=. SOURCE_ROOT=. OUT_DIR=/tmp/out bash scripts/fly_deploy.sh stage
#        env PAYLOAD_DIR=/tmp/in/payload DEPLOY_APP=my-app FLYCTL=/tmp/flyctl \
#          FLYCTL_VERSION=X.Y.Z bash scripts/fly_deploy.sh plan
#        env PAYLOAD_DIR=/tmp/in/payload DEPLOY_APP=my-app FLYCTL=/tmp/flyctl \
#          FLYCTL_VERSION=X.Y.Z FLY_API_TOKEN=... bash scripts/fly_deploy.sh deploy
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
# name would stay exported, a `local` included, and hand its value to every
# child: `token` to the version check and the agent stop.
unset -v here nl cr token cleanup_dir fly_home flyctl config payload app image strategy files
unset -v rest seg src root out tree found list item excludes got want tmp rc args
unset -v LC_ALL
export LC_ALL=C

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
fail() { echo "::error::fly_deploy: $*" >&2; exit 1; }
output() { if [[ -n "${GITHUB_OUTPUT:-}" ]]; then echo "$1" >> "$GITHUB_OUTPUT"; fi; }
summary() { if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then printf '%s\n' "$@" >> "$GITHUB_STEP_SUMMARY"; fi; }

nl=$'\n'; cr=$'\r'
# Out of the environment before anything starts: only the one flyctl deploy
# call gets it back. The version check and the agent stop run without it.
token="${FLY_API_TOKEN:-}"
unset FLY_API_TOKEN FLY_ACCESS_TOKEN
cleanup_dir=""
fly_home=""
flyctl=""
cleanup() {
  # flyctl may leave its agent running; it holds the home directory open.
  if [[ -n "$fly_home" && -S "$fly_home/.fly/fly-agent.sock" ]]; then
    HOME="$fly_home" FLY_NO_UPDATE_CHECK=1 "$flyctl" agent stop > /dev/null 2>&1 < /dev/null || true
  fi
  if [[ -n "$cleanup_dir" ]]; then rm -rf -- "$cleanup_dir"; fi
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

count_files() { find "$1" -type f -print | wc -l | tr -d ' '; }

# Sets config: DEPLOY_CONFIG as a relative path with no `.` or `..` segment.
read_config() {
  local rest seg
  config="${DEPLOY_CONFIG:-fly.toml}"
  case "$config" in
    *[[:cntrl:]]*) fail "config holds a line break or another control character" ;;
    /*|-*) fail "config must be a path relative to the app directory, such as fly.toml" ;;
  esac
  rest="$config"
  while [[ -n "$rest" ]]; do
    seg="${rest%%/*}"
    if [[ "$rest" == */* ]]; then rest="${rest#*/}"; else rest=""; fi
    case "$seg" in
      ""|.|..) fail "config '$config' holds an empty, . or .. segment" ;;
    esac
  done
}

# config_in <dir>: the config file is a regular file there, not a link.
config_in() {
  [[ -f "$1/$config" && ! -L "$1/$config" ]] \
    || fail "there is no $config in the app directory (working_directory). flyctl deploys an existing app from its config file: run 'fly launch' once and commit the file, or name it with the config input."
}

stage() {
  local src root out tree found files list item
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
    "$src"/*) fail "OUT_DIR is inside the app directory" ;;
  esac
  command -v rsync >/dev/null 2>&1 || fail "rsync is not on PATH; the build runner needs rsync to pack the app directory"
  command -v tar >/dev/null 2>&1 || fail "tar is not on PATH; the build runner needs tar to pack the app directory"
  read_config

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
  # The library's own checkouts are never part of a deploy.
  rsync -a --exclude=/.ci-helpers-scripts --exclude=/.ci-helpers-publication \
    ${excludes[@]+"${excludes[@]}"} -- "$src/" "$tree/payload/" \
    || fail "cannot copy the app directory"
  found="$(find "$tree/payload" ! -type f ! -type d ! -type l -print | head -n 1)"
  [[ -z "$found" ]] || fail "'${found#"$tree/payload/"}' is a device, fifo or socket. Leave it out with payload_excludes."
  found="$(find "$tree/payload" \( -name '*[[:cntrl:]]*' -o -name '*\\*' \) -print | head -n 1 | tr -d '[:cntrl:]')"
  [[ -z "$found" ]] || fail "a name in the app directory holds a control character or a backslash ('${found#"$tree/payload/"}'). Leave it out with payload_excludes."
  while IFS= read -r found; do
    case "/$(readlink "$found")/" in
      //*|*/../*) fail "the symlink '${found#"$tree/payload/"}' is absolute or holds '..'. Only a relative link that points down is sent: leave it out with payload_excludes." ;;
    esac
  done < <(find "$tree/payload" -type l -print)
  config_in "$tree/payload"
  # CONFIG_SHA256: the config as it was checked out. A build_command that
  # rewrites it would deploy a config that is in no commit.
  if [[ -n "${CONFIG_SHA256:-}" ]]; then
    if command -v sha256sum >/dev/null 2>&1; then
      found="$(sha256sum < "$tree/payload/$config" | cut -d' ' -f1)"
    else
      found="$(shasum -a 256 < "$tree/payload/$config" | cut -d' ' -f1)"
    fi
    [[ "$found" == "$CONFIG_SHA256" ]] \
      || fail "$config changed after the checkout: build_command wrote it. The config that is deployed is the one in the commit; keep build_command off it."
  fi
  files="$(count_files "$tree/payload")"
  (cd "$tree" && COPYFILE_DISABLE=1 tar -czf "$out/payload.tar.gz" payload) \
    || fail "cannot pack the payload"
  output "files=$files"
  echo "Packed $files file(s) for the deploy job."
}

# The settings a dry run can check. Sets payload, app, config, image,
# strategy, files, flyctl and fly_home.
check_settings() {
  local got want tmp
  payload="${PAYLOAD_DIR:-}"
  app="${DEPLOY_APP:-}"
  image="${DEPLOY_IMAGE:-}"
  strategy="${DEPLOY_STRATEGY:-}"

  [[ -n "$payload" && -d "$payload" && ! -L "$payload" ]] || fail "PAYLOAD_DIR is not a directory"
  [[ -z "$(find "$payload" ! -type f ! -type d ! -type l -print | head -n 1)" ]] \
    || fail "the payload holds something other than files, directories and symlinks"
  read_config
  config_in "$payload"
  # The config is the caller's, and flyctl reads it with the token: every
  # local file it names must be inside the payload.
  [[ -x /usr/bin/python3 ]] || fail "/usr/bin/python3 is missing; the deploy runner needs Python 3.11 or later to check the config"
  /usr/bin/python3 -I "$here/fly_config_check.py" "$payload" "$config" \
    || fail "the config was refused (above); nothing was sent"
  files="$(count_files "$payload")"

  [[ -n "$app" ]] || fail "app is empty; name the Fly.io app to deploy"
  [[ ${#app} -le 63 && "$app" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]] \
    || fail "app is not a Fly.io app name (lower-case letters, digits and -, at most 63 characters, no - at either end)"
  if [[ -n "$image" ]]; then
    [[ ${#image} -le 512 && "$image" =~ ^[A-Za-z0-9][A-Za-z0-9._/:@-]*$ ]] \
      || fail "image is not an image reference such as registry.fly.io/my-app:v1 or ghcr.io/owner/app@sha256:<digest>"
  fi
  case "$strategy" in
    ""|rolling|immediate|canary|bluegreen) ;;
    *) fail "strategy must be empty, rolling, immediate, canary or bluegreen" ;;
  esac

  flyctl="${FLYCTL:-}"
  want="${FLYCTL_VERSION:-}"
  [[ "$flyctl" == /* && -f "$flyctl" && ! -L "$flyctl" && -x "$flyctl" ]] \
    || fail "FLYCTL is not the flyctl binary; scripts/install_flyctl.sh installs the pinned release"
  [[ "$want" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "FLYCTL_VERSION is not a release version"

  umask 077
  tmp="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/fly-deploy.XXXXXX")"
  cleanup_dir="$tmp"
  chmod 700 "$tmp"
  mkdir "$tmp/home"
  fly_home="$tmp/home"
  got="$(HOME="$fly_home" FLY_NO_UPDATE_CHECK=1 FLY_SEND_METRICS=false NO_COLOR=1 "$flyctl" version 2>&1 < /dev/null)" || fail "the flyctl binary does not start on this runner ('flyctl version' failed)"
  case "$got" in
    "flyctl v$want "*) ;;
    *) fail "the flyctl binary is not the pinned $want" ;;
  esac
}

describe() {
  echo "app: $app"
  echo "config: $config"
  echo "files: $files"
  if [[ -n "$image" ]]; then echo "image: $image"; else echo "image: built by Fly.io from the payload (--remote-only)"; fi
  echo "strategy: ${strategy:-from $config}"
  echo "flyctl: $FLYCTL_VERSION"
}

plan() {
  check_settings
  describe
  output "files=$files"
  output "deployed=false"
  summary "### Fly.io deploy" "" "- App: \`$app\`" "- Config: \`$config\`" "- Files in the payload: $files" \
    "- flyctl: $FLYCTL_VERSION" "" "Checked. This step sent nothing."
}

deploy() {
  local rc
  local -a args
  check_settings

  # A pasted secret often ends with a line break.
  token="${token//$cr/}"; token="${token%"$nl"}"
  [[ -n "${token//[[:space:]]/}" ]] \
    || fail "fly_api_token is not set. Pass the secret to the workflow by name; with the environment input, it is that GitHub Environment's. Create one for a single app with 'fly tokens create deploy --app <app>'."
  case "$token" in
    *[[:cntrl:]]*) fail "fly_api_token holds a line break or another control character; it is one line" ;;
  esac

  args=(deploy --app "$app" --config "./$config" --remote-only)
  if [[ -n "$image" ]]; then args+=(--image "$image"); fi
  if [[ -n "$strategy" ]]; then args+=(--strategy "$strategy"); fi

  describe
  cd "$payload"
  echo "::group::flyctl deploy"
  rc=0
  # The private home, no update check, no metrics, nothing on stdin.
  HOME="$fly_home" FLY_NO_UPDATE_CHECK=1 FLY_SEND_METRICS=false NO_COLOR=1 FLY_API_TOKEN="$token" \
    "$flyctl" "${args[@]}" < /dev/null || rc=$?
  echo "::endgroup::"
  unset token
  [[ "$rc" == 0 ]] || fail "flyctl deploy exited $rc. The app may be partly updated: 'fly status --app $app' shows its Machines."

  output "files=$files"
  output "deployed=true"
  summary "" "Deployed \`$app\` with flyctl $FLYCTL_VERSION."
  echo "::notice::Deployed $app to Fly.io"
}

case "${1:-}" in
  stage) stage ;;
  plan) plan ;;
  deploy) deploy ;;
  *) echo "usage: fly_deploy.sh stage|plan|deploy" >&2; exit 2 ;;
esac
