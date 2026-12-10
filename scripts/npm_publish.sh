#!/usr/bin/env bash
# SCRIPT: npm_publish.sh
# DESCRIPTION: The library steps of npm-publish.yml: describe the tarball
#              `npm pack` made, check a publish before anything is sent,
#              and publish that tarball, as it is, to an npm registry.
#
#   stage    Read the one *.tgz in OUT_DIR: its package/package.json gives
#            the name and the version. Refused: no tarball or more than one,
#            a member outside package/, a member twice, a link, a package
#            marked private, a version with build metadata (+...), and a
#            name or version npm would not publish. Writes name, version,
#            tarball and sha256 to GITHUB_OUTPUT.
#   plan     Check TARBALL against EXPECT_SHA256, EXPECT_NAME and
#            EXPECT_VERSION, then the settings, then ask the registry
#            whether the version exists. No secret is read. With DRY_RUN
#            true it also runs `npm publish --dry-run` on the tarball.
#            Writes node (the node binary the publish step runs) and
#            npm_version to GITHUB_OUTPUT.
#   publish  The checks of plan, the same question asked again with the
#            credential, then `npm publish <tarball> --ignore-scripts`.
#            Afterwards the registry's integrity for the version must be
#            the tarball's sha512. Writes published=true.
#
#   OUT_DIR          stage: the directory `npm pack` wrote into
#   TARBALL          plan, publish: the tarball to publish
#   EXPECT_SHA256    plan, publish: its sha256, as stage reported it
#   EXPECT_NAME      plan, publish: the package name, as stage reported it
#   EXPECT_VERSION   plan, publish: the version, as stage reported it
#   REGISTRY_URL     default https://registry.npmjs.org/. https only, except
#                    http on 127.0.0.1 or localhost
#   DIST_TAG         default latest. A prerelease version needs another tag
#   ACCESS           empty (npm's default), public or restricted
#   PROVENANCE       true: --provenance (registry.npmjs.org only, needs the
#                    job's OIDC token). Default true
#   DRY_RUN          plan: true runs `npm publish --dry-run`
#   NODE_BIN         publish: the node binary plan reported. plan: node on
#                    PATH when empty
#   NPM_TOKEN        publish: a registry token. Empty: npm trusted
#                    publishing over the job's OIDC token (npm 11.5.1 or
#                    later, and a trusted publisher set on the package)
#
#              The token is never written to a file or an argument: the
#              private npmrc holds the text ${NPM_TOKEN}, which npm reads
#              from its own environment. The npmrc, cache and working
#              directory are a 0700 directory removed on exit, so no
#              .npmrc of the caller's is read.
# USAGE: env OUT_DIR=/tmp/out bash scripts/npm_publish.sh stage
#        env TARBALL=... EXPECT_SHA256=... EXPECT_NAME=... EXPECT_VERSION=... \
#          bash scripts/npm_publish.sh plan
#        env TARBALL=... EXPECT_SHA256=... EXPECT_NAME=... EXPECT_VERSION=... \
#          NODE_BIN=... [NPM_TOKEN=...] bash scripts/npm_publish.sh publish
# EXIT: 0 done, 1 refused or failed, 2 usage.
# ----------------------------------------------------
# Functions the caller exported, before the first command: one named
# python3, sha256sum or set would run in place of it. The assignment turns
# posix mode on, where `unset` is the builtin whatever functions exist. The
# loop runs with it off again: bash 3.2 in posix mode does not unset a name
# with a hyphen. Posix mode turns inherit_errexit on and leaves it on (bash
# 4.4 and later; 3.2 has no such option), so it is turned off again.
POSIXLY_CORRECT=1
unset -f unset set compgen
unset -v POSIXLY_CORRECT fn
set -f; for fn in $(compgen -A function); do unset -f -- "$fn"; done
set +f; unset -v fn
shopt -u inherit_errexit 2>/dev/null || :
set -euo pipefail
set +xv

# This script's own variables first: one the caller exported under the same
# name would stay exported, a `local` included, and hand its value to npm.
unset -v here cleanup_dir found info name version sha registry tag access provenance npm_cli npm_version
unset -v node home rc log a b want got i auth_key try args
unset -v LC_ALL
export LC_ALL=C

fail() { echo "::error::npm_publish: $*" >&2; exit 1; }
output() { if [[ -n "${GITHUB_OUTPUT:-}" ]]; then echo "$1" >> "$GITHUB_OUTPUT"; fi; }

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
cleanup_dir=""
cleanup() { if [[ -n "$cleanup_dir" ]]; then rm -rf -- "$cleanup_dir"; fi; }
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum -- "$1" | cut -d' ' -f1
  else shasum -a 256 -- "$1" | cut -d' ' -f1; fi
}

# The name and version inside a tarball, as `name<TAB>version`, or a
# refusal (scripts/npm_package_info.py).
package_info() {
  python3 -I "$here/npm_package_info.py" "$1"
}

stage() {
  local found=() info
  [[ -n "${OUT_DIR:-}" && -d "$OUT_DIR" && ! -L "$OUT_DIR" ]] || fail "OUT_DIR is not a directory"
  while IFS= read -r info; do found+=("$info"); done < <(find "$OUT_DIR" -mindepth 1 -maxdepth 1 -print)
  [[ ${#found[@]} == 1 ]] || fail "npm pack should leave one tarball in OUT_DIR; found ${#found[@]} entries"
  [[ "${found[0]}" == *.tgz && -f "${found[0]}" && ! -L "${found[0]}" ]] || fail "OUT_DIR holds '${found[0]##*/}', not a tarball"
  info="$(package_info "${found[0]}")" || fail "the tarball npm pack made is refused (above)"
  name="${info%%$'\t'*}"; version="${info#*$'\t'}"
  sha="$(sha256_of "${found[0]}")"
  output "name=$name"
  output "version=$version"
  output "tarball=${found[0]##*/}"
  output "sha256=$sha"
  echo "Packed $name@$version (${found[0]##*/}, sha256 $sha)."
}

# The settings and the tarball. Sets name, version, registry, tag, access,
# provenance, node, npm_cli, npm_version.
check_settings() {
  local info a b rc
  registry="${REGISTRY_URL:-https://registry.npmjs.org/}"
  tag="${DIST_TAG:-latest}"
  access="${ACCESS:-}"
  provenance="${PROVENANCE:-true}"
  [[ -n "${TARBALL:-}" && -f "$TARBALL" && ! -L "$TARBALL" ]] || fail "TARBALL is not a file"
  [[ "${EXPECT_SHA256:-}" =~ ^[0-9a-f]{64}$ ]] || fail "EXPECT_SHA256 is not a sha256"
  [[ "$(sha256_of "$TARBALL")" == "$EXPECT_SHA256" ]] || fail "the tarball is not the one the pack job made: its sha256 differs"
  info="$(package_info "$TARBALL")" || fail "the tarball is refused (above)"
  name="${info%%$'\t'*}"; version="${info#*$'\t'}"
  [[ "$name" == "${EXPECT_NAME:-}" && "$version" == "${EXPECT_VERSION:-}" ]] \
    || fail "the tarball holds $name@$version; the pack job reported ${EXPECT_NAME:-}@${EXPECT_VERSION:-}"

  # A tag npm could read as a version or a range is refused by npm too.
  [[ "$tag" =~ ^[A-Za-z][A-Za-z0-9._-]{0,63}$ ]] || fail "dist_tag '$tag' must start with a letter and hold only letters, digits, '.', '_' and '-'"
  if [[ "${version%%+*}" == *-* && "$tag" == latest ]]; then
    fail "$version is a prerelease; publish it under another dist_tag (next, beta) so 'latest' does not move to it"
  fi
  case "$access" in
    ""|public|restricted) ;;
    *) fail "access must be public, restricted or empty; got '$access'" ;;
  esac
  case "$provenance" in true|false) ;; *) fail "provenance must be true or false" ;; esac
  case "$registry" in
    *[[:cntrl:]]*|*[[:space:]]*|*'@'*|*'?'*|*'#'*) fail "registry_url holds a space, a control character, '@', '?' or '#'" ;;
    https://[A-Za-z0-9]*) ;;
    http://127.0.0.1:*|http://127.0.0.1/*|http://localhost:*|http://localhost/*) ;;
    *) fail "registry_url must be https:// (http only on 127.0.0.1 or localhost); got '$registry'" ;;
  esac
  [[ "$registry" == */ ]] || registry="$registry/"
  if [[ "$provenance" == true && "$registry" != https://registry.npmjs.org/ ]]; then
    fail "provenance is supported on registry.npmjs.org only; set provenance: false for $registry"
  fi

  node="${NODE_BIN:-}"
  if [[ -z "$node" ]]; then node="$(command -v node 2>/dev/null)" || fail "node is not on PATH; set node_version"; fi
  case "$node" in /*) ;; *) fail "NODE_BIN must be an absolute path" ;; esac
  [[ -x "$node" && -f "$node" ]] || fail "NODE_BIN '$node' is not an executable file"
  node="$(cd "$(dirname "$node")" && pwd -P)/$(basename "$node")"
  # npm next to that node: the layout of the official builds (setup-node,
  # nvm), then the Debian package's.
  npm_cli=""
  for a in "$(dirname "$node")/../lib/node_modules/npm/bin/npm-cli.js" /usr/share/nodejs/npm/bin/npm-cli.js; do
    if [[ -f "$a" ]]; then npm_cli="$a"; break; fi
  done
  [[ -n "$npm_cli" ]] || fail "no npm next to $node"
  npm_version="$(npm_run --version)" || fail "npm --version failed"
  [[ "$npm_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+ ]] || fail "npm reports version '$npm_version'"
  # npm refuses a tag that is a semver range (v1, vv1, x) only inside
  # `npm publish`, so its own semver is asked here, before the secret step.
  rc=0
  "$node" -e 'const s = require(require.resolve("semver", {paths: [process.argv[1]]}));
process.exit(s.validRange(process.argv[2]) === null ? 0 : 3)' "$(dirname "$npm_cli")" "$tag" || rc=$?
  case "$rc" in
    0) ;;
    3) fail "dist_tag '$tag' reads as a version or a range; npm refuses it" ;;
    *) fail "npm's semver next to $npm_cli cannot be loaded to check dist_tag" ;;
  esac
}

# npm from the checked node, in the private directory, with no npmrc but
# the private one. `home` is that directory.
npm_run() {
  ( cd "$home" && HOME="$home" NPM_CONFIG_USERCONFIG="$home/npmrc" NPM_CONFIG_GLOBALCONFIG="$home/global-npmrc" \
      NPM_CONFIG_CACHE="$home/cache" NPM_CONFIG_UPDATE_NOTIFIER=false NPM_CONFIG_FUND=false NPM_CONFIG_AUDIT=false \
      "$node" "$npm_cli" "$@" )
}

private_home() {
  home="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/npm-publish.XXXXXX")"
  cleanup_dir="$home"
  chmod 700 "$home"
  : > "$home/npmrc"; : > "$home/global-npmrc"
  mkdir "$home/cache"
}

# 0 when name@version is on the registry, 1 when it is not, 2 when the
# registry wants a credential to answer (a private registry, a restricted
# package), a failure when it gives no clear answer. `npm view` exits 0
# with no output for a version the package does not have, and E404 for a
# package that does not exist.
version_exists() {
  local log rc=0
  log="$(npm_run view "$name@$version" version --registry "$registry" 2>&1)" || rc=$?
  if [[ "$rc" == 0 ]]; then
    [[ "$(printf '%s\n' "$log" | tail -n 1)" == "$version" ]] && return 0
    [[ -z "$log" ]] && return 1
    fail "npm view $name@$version printed something unexpected: $(printf '%s' "$log" | tail -n 3)"
  fi
  if printf '%s\n' "$log" | grep -q -E 'E404|404 Not Found'; then return 1; fi
  if printf '%s\n' "$log" | grep -q -E 'E401|E403|401 Unauthorized|403 Forbidden'; then return 2; fi
  fail "the registry gave no clear answer for $name@$version: $(printf '%s' "$log" | tail -n 3)"
}

# refuse_existing <without-credential-ok>: plan asks without a credential
# and may be told to log in; the publish step then asks again with it.
refuse_existing() {
  local rc=0
  version_exists || rc=$?
  case "$rc" in
    0) fail "$name@$version is already on $registry. A version is published once; bump the version in package.json" ;;
    2) if [[ "${1:-}" == without-credential-ok ]]; then
         echo "::notice::npm_publish: $registry wants a credential to list $name; the publish step checks the version with it."
       else
         fail "$registry refused to list $name with this credential, so whether $name@$version exists is unknown"
       fi ;;
  esac
}

plan() {
  local args
  private_home
  check_settings
  output "node=$node"
  output "npm_version=$npm_version"
  refuse_existing without-credential-ok
  if [[ "${DRY_RUN:-false}" == true ]]; then
    args=(publish "$TARBALL" --dry-run --ignore-scripts --tag "$tag" --registry "$registry")
    [[ -z "$access" ]] || args+=(--access "$access")
    npm_run "${args[@]}" || fail "npm publish --dry-run failed"
  fi
  echo "Would publish $name@$version to $registry under '$tag' with npm $npm_version (provenance: $provenance)."
}

publish() {
  local args auth_key want got i try
  private_home
  check_settings
  if [[ -n "${NPM_TOKEN:-}" ]]; then
    case "$NPM_TOKEN" in *[[:space:]]*|*[[:cntrl:]]*) fail "npm_token holds whitespace" ;; esac
    auth_key="//${registry#*://}"
    # The text ${NPM_TOKEN}, not its value: npm reads it from its environment.
    # shellcheck disable=SC2016
    printf '%s:_authToken=${NPM_TOKEN}\n' "$auth_key" > "$home/npmrc"
    echo "Publishing with npm_token."
  else
    [[ -n "${ACTIONS_ID_TOKEN_REQUEST_URL:-}" && -n "${ACTIONS_ID_TOKEN_REQUEST_TOKEN:-}" ]] \
      || fail "no npm_token and no OIDC token: the calling job must grant 'id-token: write' for trusted publishing, or pass npm_token"
    IFS=. read -r a b i <<< "$npm_version"
    i="${i%%[!0-9]*}"
    if (( a < 11 || (a == 11 && b < 5) || (a == 11 && b == 5 && i < 1) )); then
      fail "npm $npm_version cannot use trusted publishing (11.5.1 or later); set node_version to 24 or pass npm_token"
    fi
    echo "Publishing with npm trusted publishing (no token)."
  fi
  refuse_existing
  args=(publish "$TARBALL" --ignore-scripts --tag "$tag" --registry "$registry")
  [[ -z "$access" ]] || args+=(--access "$access")
  if [[ "$provenance" == true ]]; then args+=(--provenance); fi
  npm_run "${args[@]}" || fail "npm publish $name@$version failed (above). E403 with 'cannot publish over' means the version appeared since the check"
  output "published=true"
  # What the registry now serves for this version must be these bytes.
  want="sha512-$(python3 -I -c 'import base64,hashlib,sys; print(base64.b64encode(hashlib.sha512(open(sys.argv[1],"rb").read()).digest()).decode())' "$TARBALL")"
  got=""
  for try in 1 2 3 4 5 6; do
    got="$(npm_run view "$name@$version" dist.integrity --registry "$registry" 2>/dev/null | tail -n 1)" || got=""
    [[ -z "$got" ]] || break
    [[ "$try" == 6 ]] || sleep 5
  done
  if [[ -z "$got" ]]; then
    echo "::warning::npm_publish: $name@$version was published, and the registry does not list it yet; its integrity was not compared."
  elif [[ "$got" != "$want" ]]; then
    fail "the registry's integrity for $name@$version is $got; the tarball's is $want"
  fi
  echo "Published $name@$version to $registry under '$tag'."
}

case "${1:-}" in
  stage) stage ;;
  plan) plan ;;
  publish) publish ;;
  *) echo "usage: npm_publish.sh stage|plan|publish" >&2; exit 2 ;;
esac
