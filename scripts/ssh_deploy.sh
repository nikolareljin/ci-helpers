#!/usr/bin/env bash
# SCRIPT: ssh_deploy.sh
# DESCRIPTION: The three steps of ssh-deploy.yml: pack a directory, check a
#              deploy before anything is sent, and send it with rsync over
#              SSH to a host whose key is pinned.
#
#   stage   Copy SOURCE_DIR without SYNC_EXCLUDES and pack it as
#           OUT_DIR/payload.tar.gz with one top-level directory, payload/.
#           Refused: a source outside SOURCE_ROOT, a device, fifo or socket,
#           a symlink that is absolute or holds `..`, a name with a control
#           character or a backslash, and a tree with no file.
#   plan    Check PAYLOAD_DIR, REMOTE_PATH and the other settings. No
#           secret is read and no connection is made.
#   tools   Install rsync and openssh-client with apt-get when ssh,
#           ssh-keygen or rsync is missing on a Linux host that has apt-get.
#           Reads no secret. Elsewhere a missing tool fails with its name.
#   deploy  The checks of plan, then: create REMOTE_PATH, rsync the files of
#           PAYLOAD_DIR into it, run POST_DEPLOY_COMMAND there.
#
#   SOURCE_DIR           stage: the directory to send
#   SOURCE_ROOT          stage: SOURCE_DIR must resolve inside this directory
#   OUT_DIR              stage: an existing directory for payload.tar.gz
#   SYNC_EXCLUDES        comma-separated rsync exclude patterns. stage leaves
#                        them out of the payload; deploy does not delete
#                        them on the remote
#   PAYLOAD_DIR          plan, deploy: the unpacked payload
#   REMOTE_PATH          plan, deploy: an absolute directory on the remote
#   SSH_PORT             default 22
#   SYNC_DELETE          true: delete remote files that are not in the
#                        payload (rsync --delete); default false
#   POST_DEPLOY_COMMAND  run on the remote in REMOTE_PATH after the copy, as
#                        `<shell> -ec '<command>'`: a failing line stops it
#   POST_DEPLOY_SHELL    sh (default) or bash
#   SSH_HOST             deploy: a host name or an IP address
#   SSH_USER             deploy: the remote account
#   SSH_KEY              deploy: a private key without a passphrase
#   SSH_KNOWN_HOSTS      deploy: known_hosts line(s) for SSH_HOST
#
#              The host key is pinned: ssh runs with StrictHostKeyChecking=yes
#              against SSH_KNOWN_HOSTS only, and an empty value is refused
#              before any connection. No option of this script turns that
#              off, and no host key is fetched at run time.
#              The key is written to a 0600 file in a 0700 directory that is
#              removed on exit, and is dropped from the environment before
#              ssh or rsync start. It is never an argument and never printed.
#              ssh reads no config file (-F /dev/null) and no agent.
#
#              rsync compares content (--checksum), so an unchanged file is
#              not sent again. A new file gets the remote account's umask;
#              the execute bit follows the payload. The mode of REMOTE_PATH
#              itself is left alone.
#
#              Writes `files` (and, for plan and deploy, `deployed`) to
#              GITHUB_OUTPUT when it is set.
# USAGE: env SOURCE_DIR=dist SOURCE_ROOT=. OUT_DIR=/tmp/out bash scripts/ssh_deploy.sh stage
#        env PAYLOAD_DIR=/tmp/in/payload REMOTE_PATH=/srv/app bash scripts/ssh_deploy.sh plan
#        env PAYLOAD_DIR=/tmp/in/payload REMOTE_PATH=/srv/app SSH_HOST=... SSH_USER=... \
#          SSH_KEY=... SSH_KNOWN_HOSTS=... bash scripts/ssh_deploy.sh deploy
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
# name would stay exported, a `local` included, and hand its value to ssh,
# rsync and every other child.
unset -v nl cr cleanup_dir excludes payload remote_path port sync_delete post_shell files home_check
unset -v list item src root out tree found seg rest host user known tmp target rtarget rc q opts rsync_opts
unset -v missing sudo
unset -v LC_ALL
export LC_ALL=C

fail() { echo "::error::ssh_deploy: $*" >&2; exit 1; }
output() { if [[ -n "${GITHUB_OUTPUT:-}" ]]; then echo "$1" >> "$GITHUB_OUTPUT"; fi; }

nl=$'\n'; cr=$'\r'
cleanup_dir=""
cleanup() { if [[ -n "$cleanup_dir" ]]; then rm -rf -- "$cleanup_dir"; fi; }
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

# excludes: the rsync --exclude arguments of SYNC_EXCLUDES, in $excludes.
excludes=()
read_excludes() {
  local list="${SYNC_EXCLUDES:-}" item
  excludes=()
  case "$list" in
    *[[:cntrl:]]*) fail "sync_excludes holds a control character; it is one line of comma-separated patterns" ;;
  esac
  while [[ -n "$list" ]]; do
    item="${list%%,*}"
    if [[ "$list" == *,* ]]; then list="${list#*,}"; else list=""; fi
    item="${item#"${item%%[![:space:]]*}"}"
    item="${item%"${item##*[![:space:]]}"}"
    [[ -n "$item" ]] || continue
    excludes+=("--exclude=$item")
  done
}

count_files() { find "$1" -type f -print | wc -l | tr -d ' '; }

stage() {
  local src root out tree found files
  [[ -n "${SOURCE_DIR:-}" && -n "${SOURCE_ROOT:-}" && -n "${OUT_DIR:-}" ]] \
    || fail "stage needs SOURCE_DIR, SOURCE_ROOT and OUT_DIR"
  [[ -d "$SOURCE_DIR" ]] || fail "source_dir is not a directory in the checkout. A directory the build makes must exist after build_command."
  src="$(cd "$SOURCE_DIR" && pwd -P)" || fail "source_dir cannot be read"
  root="$(cd "$SOURCE_ROOT" && pwd -P)" || fail "SOURCE_ROOT is not a directory"
  case "$src/" in
    "$root"/*) ;;
    *) fail "source_dir resolves outside the checkout" ;;
  esac
  [[ -d "$OUT_DIR" && ! -L "$OUT_DIR" ]] || fail "OUT_DIR is not a directory"
  out="$(cd "$OUT_DIR" && pwd -P)"
  case "$out/" in
    "$src"/*) fail "OUT_DIR is inside source_dir" ;;
  esac
  command -v rsync >/dev/null 2>&1 || fail "rsync is not on PATH"
  read_excludes
  tree="$(mktemp -d "$out/tree.XXXXXX")"
  cleanup_dir="$tree"
  mkdir "$tree/payload"
  # The library's own checkouts are never part of a deploy.
  rsync -a --exclude=/.ci-helpers-scripts --exclude=/.ci-helpers-publication \
    ${excludes[@]+"${excludes[@]}"} -- "$src/" "$tree/payload/" \
    || fail "cannot copy source_dir"
  found="$(find "$tree/payload" ! -type f ! -type d ! -type l -print | head -n 1)"
  [[ -z "$found" ]] || fail "'${found#"$tree/payload/"}' is a device, fifo or socket. Leave it out with sync_excludes."
  found="$(find "$tree/payload" \( -name '*[[:cntrl:]]*' -o -name '*\\*' \) -print | head -n 1 | tr -d '[:cntrl:]')"
  [[ -z "$found" ]] || fail "a name under source_dir holds a control character or a backslash ('${found#"$tree/payload/"}'). Leave it out with sync_excludes."
  while IFS= read -r found; do
    case "/$(readlink "$found")/" in
      //*|*/../*) fail "the symlink '${found#"$tree/payload/"}' is absolute or holds '..'. Only a relative link that points down is sent: leave it out with sync_excludes." ;;
    esac
  done < <(find "$tree/payload" -type l -print)
  files="$(count_files "$tree/payload")"
  [[ "$files" != 0 ]] || fail "source_dir holds no file after sync_excludes; nothing to deploy"
  (cd "$tree" && COPYFILE_DISABLE=1 tar -czf "$out/payload.tar.gz" payload) \
    || fail "cannot pack the payload"
  output "files=$files"
  echo "Packed $files file(s) for the deploy job."
}

# The settings a dry run can check. Sets payload, remote_path, port, files.
check_settings() {
  local seg rest
  payload="${PAYLOAD_DIR:-}"
  remote_path="${REMOTE_PATH:-}"
  port="${SSH_PORT:-22}"
  sync_delete="${SYNC_DELETE:-false}"
  post_shell="${POST_DEPLOY_SHELL:-sh}"

  [[ -n "$payload" && -d "$payload" && ! -L "$payload" ]] || fail "PAYLOAD_DIR is not a directory"
  [[ -z "$(find "$payload" ! -type f ! -type d ! -type l -print | head -n 1)" ]] \
    || fail "the payload holds something other than files, directories and symlinks"
  files="$(count_files "$payload")"
  # With sync_delete an empty payload would empty remote_path.
  [[ "$files" != 0 ]] || fail "the payload holds no file; nothing to deploy"

  [[ -n "$remote_path" ]] || fail "remote_path is empty"
  case "$remote_path" in
    *[[:cntrl:]]*) fail "remote_path holds a line break or another control character" ;;
    /*) ;;
    *) fail "remote_path must be an absolute path such as /srv/app (no ~ and no relative path)" ;;
  esac
  while [[ "$remote_path" == */ && "$remote_path" != / ]]; do remote_path="${remote_path%/}"; done
  rest="${remote_path#/}"
  [[ -n "$rest" ]] || fail "remote_path is /; a deploy never targets the root directory"
  [[ "$rest" == */* ]] \
    || fail "remote_path '$remote_path' is a top-level directory; deploy into a directory below it, such as $remote_path/app"
  while [[ -n "$rest" ]]; do
    seg="${rest%%/*}"
    if [[ "$rest" == */* ]]; then rest="${rest#*/}"; else rest=""; fi
    case "$seg" in
      ""|.|..) fail "remote_path holds an empty, . or .. segment" ;;
    esac
  done
  case "$remote_path" in
    /boot/*|/dev/*|/proc/*|/sys/*|/run/*)
      fail "remote_path '$remote_path' is under a system directory (/boot, /dev, /proc, /sys, /run)" ;;
    /etc/ssh|/etc/ssh/*|/*/.ssh|/*/.ssh/*)
      fail "remote_path '$remote_path' is an SSH configuration directory" ;;
    /usr/bin|/usr/sbin|/usr/lib|/usr/lib32|/usr/lib64|/usr/libexec|/usr/include|/usr/share|/usr/local|/var/lib|/var/log|/var/spool|/var/cache|/var/run|/var/tmp)
      fail "remote_path '$remote_path' is a shared system directory; deploy into a directory below it" ;;
  esac
  # A home directory holds .ssh/authorized_keys: with sync_delete the deploy
  # would remove the key it logged in with.
  if [[ "$remote_path" =~ ^/(home|Users)/[^/]+$ ]]; then
    fail "remote_path '$remote_path' is a home directory; deploy into a directory below it, such as $remote_path/app"
  fi

  if [[ ! "$port" =~ ^[1-9][0-9]{0,4}$ ]] || (( port > 65535 )); then
    fail "ssh_port must be a number from 1 to 65535"
  fi
  case "$sync_delete" in
    true|false) ;;
    *) fail "sync_delete must be true or false" ;;
  esac
  case "$post_shell" in
    sh|bash) ;;
    *) fail "post_deploy_shell must be sh or bash" ;;
  esac
  read_excludes
}

describe() {
  echo "remote_path: $remote_path"
  echo "files: $files"
  echo "sync_delete: $sync_delete"
  echo "sync_excludes: ${SYNC_EXCLUDES:-}"
  if [[ -n "${POST_DEPLOY_COMMAND:-}" ]]; then
    echo "post_deploy_command: set, run with $post_shell -e"
  else
    echo "post_deploy_command: none"
  fi
}

summary() { if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then printf '%s\n' "$@" >> "$GITHUB_STEP_SUMMARY"; fi; }

plan() {
  check_settings
  describe
  output "files=$files"
  output "deployed=false"
  summary "### SSH deploy" "" "- Remote path: \`$remote_path\`" "- Files in the payload: $files" \
    "- Delete remote files not in the payload: $sync_delete" "" "Checked. This step sent nothing."
}

# Run on the host with remote_path as $1: create it, then exit 97 when it
# resolves to the account's home directory or to a directory above it.
# shellcheck disable=SC2016  # expanded on the host
home_check='set -e; mkdir -p -- "$1"; r=$(cd -- "$1" && pwd -P); h=$(cd 2>/dev/null && pwd -P) || h=; [ -z "$h" ] || case "$h/" in "${r%/}"/*) exit 97 ;; esac'

# One argument for the remote account's shell.
quote_remote() { printf "'%s'" "${1//\'/\'\\\'\'}"; }

deploy() {
  local host user known tmp target rtarget rc q opts rsync_opts
  check_settings

  host="${SSH_HOST:-}"; user="${SSH_USER:-}"; known="${SSH_KNOWN_HOSTS:-}"
  # A pasted secret often ends with a line break.
  host="${host//$cr/}"; host="${host%"$nl"}"
  user="${user//$cr/}"; user="${user%"$nl"}"
  if [[ -z "$host" || -z "$user" || -z "${SSH_KEY:-}" ]]; then
    fail "ssh_host, ssh_user and ssh_key are not all set. Pass each secret to the workflow by name; with the environment input, they are that GitHub Environment's."
  fi
  # Before any connection, and with no way around it.
  if [[ -z "${known//[[:space:]]/}" ]]; then
    fail "ssh_known_hosts is empty. Pass the known_hosts line(s) of the host, from 'ssh-keyscan -t ed25519 <host>' run once and compared with the fingerprint the host prints for /etc/ssh/ssh_host_ed25519_key.pub. A host key is never accepted on first use."
  fi
  # No value echoed: the host and the user are secrets.
  if [[ "$host" == *:* ]]; then
    [[ "$host" =~ ^[0-9A-Fa-f:.]{2,45}$ ]] || fail "ssh_host is not a host name or an IP address"
  else
    [[ ${#host} -le 253 && "$host" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] \
      || fail "ssh_host is not a host name or an IP address (letters, digits, . and -; no user@ and no port)"
  fi
  [[ "$user" =~ ^[A-Za-z0-9_][A-Za-z0-9._-]{0,63}$ ]] \
    || fail "ssh_user is not an account name (letters, digits, . _ and -)"
  for q in ssh ssh-keygen rsync; do
    command -v "$q" >/dev/null 2>&1 || fail "$q is not on PATH; the deploy job needs OpenSSH and rsync"
  done

  umask 077
  tmp="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/ssh-deploy.XXXXXX")"
  cleanup_dir="$tmp"
  chmod 700 "$tmp"

  printf '%s\n' "${known//$cr/}" > "$tmp/known_hosts"
  grep -Eq '^(@[a-z-]+[[:space:]]+)?[^#[:space:]][^[:space:]]*[[:space:]]+[a-z0-9@.-]+[[:space:]]+[A-Za-z0-9+/]+=*([[:space:]]|$)' "$tmp/known_hosts" \
    || fail "ssh_known_hosts holds no host key line ('<host> <key type> <key>')"

  printf '%s\n' "${SSH_KEY//$cr/}" > "$tmp/key"
  chmod 600 "$tmp/key"
  # Not in the environment of ssh, rsync or anything they start.
  unset SSH_KEY
  ssh-keygen -y -P '' -f "$tmp/key" >/dev/null 2>&1 \
    || fail "ssh_key is not a private key OpenSSH can read without a passphrase"

  # ssh and rsync run from the private directory and name the two files
  # relative to it, so no option holds a character rsync -e would split on.
  cd "$tmp"
  opts=(-F /dev/null -T -i ./key -p "$port"
    -o IdentitiesOnly=yes -o IdentityAgent=none -o BatchMode=yes
    -o StrictHostKeyChecking=yes -o UserKnownHostsFile=./known_hosts
    -o GlobalKnownHostsFile=/dev/null -o UpdateHostKeys=no
    -o PasswordAuthentication=no
    -o ForwardAgent=no -o ClearAllForwardings=yes
    -o ConnectTimeout=30 -o ServerAliveInterval=30 -o ServerAliveCountMax=4)
  target="${user}@${host}"
  if [[ "$host" == *:* ]]; then rtarget="${user}@[${host}]"; else rtarget="$target"; fi
  q="$(quote_remote "$remote_path")"

  describe
  rc=0
  # The name checks above miss a home directory elsewhere (www-data's is
  # /var/www) or reached through a symlink: compare the resolved paths there.
  ssh "${opts[@]}" -- "$target" "sh -c $(quote_remote "$home_check") sh $q" < /dev/null || rc=$?
  if [[ "$rc" == 255 ]]; then
    fail "cannot open the SSH connection. ssh_known_hosts must hold the key the host presents, under the name or address in ssh_host, and the account must accept ssh_key. Nothing was sent."
  fi
  if [[ "$rc" == 97 ]]; then
    fail "remote_path '$remote_path' is the home directory of ssh_user on the host, or holds it; it holds .ssh/authorized_keys. Deploy into a directory below it. Nothing was sent."
  fi
  [[ "$rc" == 0 ]] || fail "cannot create remote_path on the host (mkdir -p exited $rc). Nothing was sent."

  rsync_opts=(--recursive --links --checksum --compress --executability --itemize-changes --protect-args)
  if [[ "$sync_delete" == true ]]; then rsync_opts+=(--delete); fi
  echo "::group::Changes in $remote_path"
  rc=0
  rsync "${rsync_opts[@]}" ${excludes[@]+"${excludes[@]}"} -e "ssh ${opts[*]}" \
    -- "$payload/" "${rtarget}:${remote_path}/" || rc=$?
  echo "::endgroup::"
  [[ "$rc" == 0 ]] || fail "rsync exited $rc (the host needs rsync too). remote_path may hold part of the payload."

  if [[ -n "${POST_DEPLOY_COMMAND:-}" ]]; then
    echo "::group::post_deploy_command"
    rc=0
    ssh "${opts[@]}" -- "$target" "cd -- $q && exec $post_shell -ec $(quote_remote "$POST_DEPLOY_COMMAND")" < /dev/null || rc=$?
    echo "::endgroup::"
    [[ "$rc" == 0 ]] || fail "the files are on the host, and post_deploy_command exited $rc"
  fi

  output "files=$files"
  output "deployed=true"
  summary "" "Deployed $files file(s) to \`$remote_path\`."
  echo "::notice::Deployed $files file(s) to $remote_path"
}

tools() {
  local q missing=()
  for q in ssh ssh-keygen rsync; do
    command -v "$q" >/dev/null 2>&1 || missing+=("$q")
  done
  if [[ ${#missing[@]} == 0 ]]; then echo "ssh, ssh-keygen and rsync are installed."; return 0; fi
  if [[ "$(uname -s)" != Linux ]] || ! command -v apt-get >/dev/null 2>&1; then
    fail "${missing[*]} not on PATH and no apt-get to install it; the deploy runner needs OpenSSH and rsync"
  fi
  local sudo=()
  if [[ "$(id -u)" != 0 ]]; then
    command -v sudo >/dev/null 2>&1 || fail "${missing[*]} not on PATH, and apt-get needs root but there is no sudo"
    sudo=(sudo -n)
  fi
  echo "Installing rsync and openssh-client (missing: ${missing[*]})."
  "${sudo[@]}" env DEBIAN_FRONTEND=noninteractive apt-get update -q < /dev/null \
    || fail "apt-get update failed; cannot install ${missing[*]}"
  "${sudo[@]}" env DEBIAN_FRONTEND=noninteractive apt-get install -y -q --no-install-recommends rsync openssh-client < /dev/null \
    || fail "apt-get install rsync openssh-client failed"
  for q in ssh ssh-keygen rsync; do
    command -v "$q" >/dev/null 2>&1 || fail "$q is still not on PATH after apt-get install"
  done
}

case "${1:-}" in
  tools) tools ;;
  stage) stage ;;
  plan) plan ;;
  deploy) deploy ;;
  *) echo "usage: ssh_deploy.sh stage|plan|tools|deploy" >&2; exit 2 ;;
esac
