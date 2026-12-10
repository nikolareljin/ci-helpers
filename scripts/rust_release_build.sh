#!/usr/bin/env bash
# SCRIPT: rust_release_build.sh
# DESCRIPTION: Build Rust release binaries for multiple targets and collect them in an artifacts directory.
# USAGE: ./rust_release_build.sh --bin-name <name> [--artifact-dir <dir>] [--targets <list>] [--linux-gnu-aliases <list>]
# PARAMETERS:
#   --bin-name <name>           Required. Cargo binary name: letters, digits, _, then also . + -; no ..
#   --artifact-dir <dir>        Output directory for binaries (default: artifacts).
#   --targets <list>            Comma-delimited targets: windows,linux-gnu,linux-musl,macos (default: all).
#   --linux-gnu-aliases <list>  Comma-delimited extra Linux GNU artifact suffixes (e.g. deb,pacman,yum,redhat), same rule.
#   --install-deps              Install build dependencies via apt-get.
#   --apt-packages <list>       Space-delimited apt packages (default: build-essential mingw-w64 musl-tools).
#   -h, --help                  Show this help message.
# EXIT CODES:
#   0 ok; 1 a build or a binary is missing; 2 bad arguments or an invalid name.
# ----------------------------------------------------
# Functions the caller exported, before the first command: one named as a
# command this script starts, or as `set`, would run in place of it. The
# assignment turns posix mode on, where `unset` is the builtin whatever
# functions exist. The loop runs with it off again: bash 3.2 in posix mode
# does not unset a name with a hyphen. Posix mode turns inherit_errexit on
# and leaves it on (bash 4.4 and later; 3.2 has no such option), so it is
# turned off again.
POSIXLY_CORRECT=1
unset -f unset set compgen
unset -v POSIXLY_CORRECT fn
set -f; for fn in $(compgen -A function); do unset -f -- "$fn"; done
set +f; unset -v fn
shopt -u inherit_errexit 2>/dev/null || :
set -euo pipefail

# This script's own variables first: one the caller exported under the same
# name would stay exported and hand its value to every child.
unset -v alias alias_list apt_packages artifact_dir bin_name install_deps linux_gnu_aliases out_name src_path
unset -v target target_list targets valid_name
unset -v CARGO_TARGET_X86_64_APPLE_DARWIN_LINKER LC_ALL

bin_name=""
artifact_dir="artifacts"
targets="windows,linux-gnu,linux-musl,macos"
linux_gnu_aliases=""
install_deps=false
apt_packages="build-essential mingw-w64 musl-tools"

usage() {
  sed -n '1,40p' "$0"
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --bin-name|--artifact-dir|--targets|--linux-gnu-aliases|--apt-packages)
      if [[ $# -lt 2 ]]; then
        echo "$1 needs a value" >&2
        exit 2
      fi
      ;;
  esac
  case "$1" in
    --bin-name) bin_name="$2"; shift 2;;
    --artifact-dir) artifact_dir="$2"; shift 2;;
    --targets) targets="$2"; shift 2;;
    --linux-gnu-aliases) linux_gnu_aliases="$2"; shift 2;;
    --install-deps) install_deps=true; shift;;
    --apt-packages) apt_packages="$2"; shift 2;;
    -h|--help) usage; exit 0;;
    *) echo "Unknown argument: $1" >&2; usage; exit 2;;
  esac
done

if [ -z "$bin_name" ]; then
  echo "Missing required --bin-name" >&2
  usage
  exit 2
fi

# Both name files under the artifact directory: `--bin-name ../x` wrote outside it.
# LC_ALL=C: a bracket range follows the locale, and could admit a letter like e-acute.
plain_name() {
  local LC_ALL=C valid_name='^[A-Za-z0-9_][A-Za-z0-9._+-]*$'
  [[ "$1" =~ $valid_name && "$1" != *..* ]]
}
if ! plain_name "$bin_name"; then
  echo "Invalid --bin-name: $bin_name" >&2
  exit 2
fi
# $(...) drops trailing newlines: a YAML `|` block ends in one.
linux_gnu_aliases="$(printf '%s' "$linux_gnu_aliases")"
if [[ "$linux_gnu_aliases" == *$'\n'* ]]; then
  # read takes the first line only, so the rest would vanish unchecked.
  echo "Invalid --linux-gnu-aliases: more than one line" >&2
  exit 2
fi
if [ -n "$linux_gnu_aliases" ]; then
  IFS=',' read -r -a alias_list <<< "$linux_gnu_aliases"
  for alias in ${alias_list[@]+"${alias_list[@]}"}; do
    if ! plain_name "$alias"; then
      echo "Invalid --linux-gnu-aliases entry: $alias" >&2
      exit 2
    fi
  done
fi

if $install_deps; then
  apt_packages="$(printf '%s' "$apt_packages" | sed 's/^[[:space:]][[:space:]]*//; s/[[:space:]][[:space:]]*$//')"
  # Validate apt_packages: each token must start with an alphanumeric package-name character.
  if [[ ! "$apt_packages" =~ ^[[:alnum:]][[:alnum:].+_-]*([[:space:]]+[[:alnum:]][[:alnum:].+_-]*)*$ ]]; then
    echo "Invalid --apt-packages value: only package names separated by whitespace are allowed." >&2
    exit 2
  fi
  # shellcheck disable=SC2086  # word-splitting is intentional: apt-get takes multiple package args
  if command -v sudo >/dev/null 2>&1; then
    sudo apt-get update
    sudo apt-get install -y $apt_packages
  else
    apt-get update
    apt-get install -y $apt_packages
  fi
fi

mkdir -p -- "$artifact_dir"

IFS=',' read -r -a target_list <<< "$targets"

build_target() {
  local target="$1"
  local out_name="$2"
  local src_path="$3"

  if [ -f "$src_path" ]; then
    cp -- "$src_path" "$artifact_dir/$out_name"
  else
    echo "Binary not found at $src_path" >&2
    exit 1
  fi
}

cargo build --release

for target in "${target_list[@]}"; do
  case "$target" in
    windows)
      cargo build --release --target=x86_64-pc-windows-gnu
      build_target \
        "windows" \
        "${bin_name}-windows.exe" \
        "target/x86_64-pc-windows-gnu/release/${bin_name}.exe"
      ;;
    linux-gnu)
      cargo build --release --target=x86_64-unknown-linux-gnu
      build_target \
        "linux-gnu" \
        "${bin_name}-linux" \
        "target/x86_64-unknown-linux-gnu/release/${bin_name}"
      if [ -n "$linux_gnu_aliases" ]; then
        for alias in "${alias_list[@]}"; do
          cp -- "target/x86_64-unknown-linux-gnu/release/${bin_name}" "$artifact_dir/${bin_name}-${alias}"
        done
      fi
      ;;
    linux-musl)
      cargo build --release --target=x86_64-unknown-linux-musl
      build_target \
        "linux-musl" \
        "${bin_name}-musl" \
        "target/x86_64-unknown-linux-musl/release/${bin_name}"
      ;;
    macos)
      if command -v x86_64-apple-darwin-gcc >/dev/null 2>&1; then
        export CARGO_TARGET_X86_64_APPLE_DARWIN_LINKER=x86_64-apple-darwin-gcc
        cargo build --release --target=x86_64-apple-darwin
        build_target \
          "macos" \
          "${bin_name}-mac" \
          "target/x86_64-apple-darwin/release/${bin_name}"
      else
        echo "macOS cross-compiler not found, skipping macOS build."
      fi
      ;;
    *)
      echo "Unknown target: $target" >&2
      exit 2
      ;;
  esac
done

ls -al "$artifact_dir"
