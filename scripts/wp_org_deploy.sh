#!/usr/bin/env bash
# SCRIPT: wp_org_deploy.sh
# DESCRIPTION: Commit a built WordPress plugin zip to its WordPress.org
#              Subversion repository with the `svn` client, in place of
#              10up/action-wordpress-plugin-deploy. The zip's files replace
#              /trunk, /trunk is copied to /tags/<version>, the files of
#              ASSETS_DIR replace /assets, and all of it is one commit.
#              Nothing is built here: the zip is the one a build job checked,
#              and its sha256 must be ZIP_SHA256.
#
#   SLUG          required; the plugin slug, [a-z0-9-]
#   VERSION       required; X.Y.Z, optionally with a pre-release suffix
#   PACKAGE_ZIP   required; the zip, holding one top-level directory <slug>/
#   ZIP_SHA256    required; the sha256 the zip had when it was checked
#   SVN_URL       the repository root; default
#                 https://plugins.svn.wordpress.org/<slug>. https only,
#                 or a file:// or loopback svn:// repository in a test
#   ASSETS_DIR    a directory of banners, icons and screenshots for /assets;
#                 empty or missing leaves /assets alone
#   ASSETS_ROOT   when set, ASSETS_DIR must resolve inside this directory
#   SVN_USERNAME  required; read from the environment only
#   SVN_PASSWORD  required; read from the environment only
#
#              The user name goes to svn through a `servers` file in a
#              private --config-dir and the password through
#              --password-from-stdin, so neither is a command-line argument.
#              Neither is printed: the output of the commit is shown with
#              both values replaced. Nothing is cached: the config directory
#              is removed on exit.
#
#              A /tags/<version> that already holds the zip's files is a
#              finished deploy: nothing is committed and /trunk is left
#              alone, so a rerun of an old release does not roll /trunk back.
#              A /tags/<version> with other files is refused.
#
#              Writes `deployed` (true|false) and `revision` to GITHUB_OUTPUT
#              when it is set.
# USAGE: env SLUG=my-plugin VERSION=1.2.3 PACKAGE_ZIP=build/my-plugin-1.2.3.zip \
#          ZIP_SHA256=<64 hex> SVN_USERNAME=... SVN_PASSWORD=... \
#          bash scripts/wp_org_deploy.sh
# EXIT: 0 deployed or already deployed, 1 refused or failed.
# ----------------------------------------------------
# Functions the caller exported, before the first command: one named as a
# command this script starts, or as `set`, would run in place of it. The
# assignment turns posix mode on, where `unset` is the builtin whatever
# functions exist. The loop runs with it off again: bash 3.2 in posix mode
# does not unset a name with a hyphen. Posix mode turns inherit_errexit on
# and leaves it on (bash 5.2 and later; 3.2 has no such option), so it is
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
unset -v assets cfg cr dir entries entry file got_sha line listing mime nl out pkg rc revision root slug
unset -v sync_from sync_to tab tmp url version want_sha wc zip

set +xv

fail() { echo "::error::wp_org_deploy: $*" >&2; exit 1; }

slug="${SLUG:-}"
version="${VERSION:-}"
zip="${PACKAGE_ZIP:-}"
want_sha="${ZIP_SHA256:-}"
assets="${ASSETS_DIR:-}"

[[ "$slug" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]] \
  || fail "SLUG must be a WordPress.org plugin slug (lower-case letters, digits and -)"
[[ "$version" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)*(-[0-9A-Za-z.]+)?$ ]] \
  || fail "VERSION must be a version such as 1.2.3 or 1.2.3-rc.1"
url="${SVN_URL:-https://plugins.svn.wordpress.org/${slug}}"
url="${url%/}"
case "$url" in
  https://*|svn://127.0.0.1:*|file:///*) ;;
  *) fail "SVN_URL must be an https:// URL" ;;
esac

# Before any network call: a deploy that cannot authenticate is refused
# while nothing has been read or written.
if [[ -z "${SVN_USERNAME:-}" || -z "${SVN_PASSWORD:-}" ]]; then
  fail "SVN_USERNAME and SVN_PASSWORD are not both set, and a commit to ${url} needs them. Pass both secrets to the workflow by name; with the environment input, they are that GitHub Environment's."
fi
nl=$'\n'; cr=$'\r'; tab=$'\t'
case "${SVN_USERNAME}${SVN_PASSWORD}" in
  *"$nl"*|*"$cr"*) fail "SVN_USERNAME or SVN_PASSWORD holds a line break" ;;
esac
# The user name is written to a Subversion config file as it is. White space
# at either end would be trimmed there, and %(name)s read as a reference.
case "$SVN_USERNAME" in
  " "*|*" "|"$tab"*|*"$tab") fail "SVN_USERNAME starts or ends with white space" ;;
  *"%("*) fail "SVN_USERNAME holds %(, which a Subversion config file cannot carry" ;;
esac

command -v svn >/dev/null 2>&1 || fail "the Subversion client (svn) is not on PATH"
command -v unzip >/dev/null 2>&1 || fail "unzip is not on PATH"
[[ -f "$zip" && ! -L "$zip" ]] || fail "PACKAGE_ZIP is not a file"
[[ "$want_sha" =~ ^[0-9a-f]{64}$ ]] || fail "ZIP_SHA256 is not a sha256"
if command -v sha256sum >/dev/null 2>&1; then
  got_sha="$(sha256sum < "$zip" | cut -d' ' -f1)"
else
  got_sha="$(shasum -a 256 < "$zip" | cut -d' ' -f1)"
fi
[[ "$got_sha" == "$want_sha" ]] \
  || fail "the zip is not the one that was checked: its sha256 differs from ZIP_SHA256"

tmp="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/wp-org-deploy.XXXXXX")"
chmod 700 "$tmp"
trap 'rm -rf -- "$tmp"' EXIT
cfg="$tmp/svn-config"; wc="$tmp/wc"; pkg="$tmp/pkg"
mkdir "$cfg" "$pkg"

# No credential store and no cache.
anonymous_config() {
  printf '[global]\nstore-passwords = no\nstore-plaintext-passwords = no\nstore-auth-creds = no\n' > "$cfg/servers"
  printf '[auth]\npassword-stores =\n' > "$cfg/config"
}
anonymous_config
svn_do() {
  svn --non-interactive --no-auth-cache --config-dir "$cfg" "$@"
}

# The zip: one top-level directory named for the slug, regular files only.
entries="$(unzip -Z1 "$zip")" || fail "the zip cannot be listed"
[[ -n "$entries" ]] || fail "the zip is empty"
while IFS= read -r entry; do
  case "$entry" in
    "$slug"/*) ;;
    *) fail "the zip holds an entry outside ${slug}/" ;;
  esac
  case "/${entry%/}/" in
    */../*|*/./*|*//*) fail "the zip holds an entry with a . or .. or empty path segment" ;;
  esac
done <<< "$entries"
unzip -q "$zip" -d "$pkg" || fail "the zip cannot be unpacked"
[[ -d "$pkg/$slug" ]] || fail "the zip has no ${slug}/ directory"
[[ -z "$(find "$pkg" ! -type f ! -type d -print)" ]] \
  || fail "the zip holds something other than files and directories"
# Both trees are copied into a working copy. A .svn entry there is working
# copy metadata svn would read: refused, in any case (a case-insensitive
# filesystem opens .SVN as .svn).
[[ -z "$(find "$pkg" -iname .svn -print)" ]] || fail "the zip holds a .svn entry"
[[ -n "$(find "$pkg/$slug" -type f -print | head -n 1)" ]] || fail "the zip holds no files"

if [[ -n "$assets" ]]; then
  if [[ ! -e "$assets" && ! -L "$assets" ]]; then
    echo "no assets directory in the repository; /assets is left alone"
    assets=""
  else
    [[ -d "$assets" && ! -L "$assets" ]] || fail "ASSETS_DIR is not a directory"
    if [[ -n "${ASSETS_ROOT:-}" ]]; then
      root="$(cd "$ASSETS_ROOT" && pwd -P)" || fail "ASSETS_ROOT is not a directory"
      case "$(cd "$assets" && pwd -P)/" in
        "$root"/*) ;;
        *) fail "ASSETS_DIR is outside the plugin's checkout" ;;
      esac
    fi
    [[ -z "$(find "$assets" ! -type f ! -type d -print)" ]] \
      || fail "ASSETS_DIR holds something other than files and directories"
    [[ -z "$(find "$assets" -iname .svn -print)" ]] || fail "ASSETS_DIR holds a .svn entry"
  fi
fi

echo "Checking out ${url}"
svn_do checkout --quiet --depth immediates "$url" "$wc" \
  || fail "cannot check out ${url}"
for dir in trunk tags; do
  if [[ ! -d "$wc/$dir" ]]; then svn_do mkdir --quiet "$wc/$dir"; fi
done
svn_do update --quiet --set-depth immediates "$wc/tags"

output() { if [[ -n "${GITHUB_OUTPUT:-}" ]]; then echo "$1" >> "$GITHUB_OUTPUT"; fi; }

if [[ -e "$wc/tags/$version" ]]; then
  svn_do update --quiet --set-depth infinity "$wc/tags/$version"
  if diff -r -q "$pkg/$slug" "$wc/tags/$version" >/dev/null 2>&1; then
    echo "::notice::${slug} ${version} is already on WordPress.org with these files; nothing was committed"
    output "deployed=false"; output "revision="
    exit 0
  fi
  fail "/tags/${version} already exists with other files. A released version is not replaced: release a new version."
fi

# Replace the versioned files of $sync_to with those of $sync_from, both set
# by the caller. The .svn directory of the working copy sits at its root,
# not in $sync_to.
replace_tree() {
  local dir="$sync_to" line listing
  find "$dir" -mindepth 1 -maxdepth 1 -exec rm -rf -- {} +
  cp -R "$sync_from/." "$dir/"
  # --no-ignore: svn's default global-ignores, and an svn:ignore property
  # in the repository, would leave a shipped *.so or *.a out of the commit.
  svn_do add --quiet --force --no-ignore "$dir"
  # Missing from disk: no longer shipped. Column 1 is the item's state and
  # the path starts at column 9. The trailing @ makes svn read a name such
  # as logo@2x.png whole, not as a path at revision "2x.png".
  listing="$(svn_do status "$dir")"
  while IFS= read -r line; do
    case "$line" in
      '!'*) svn_do rm --quiet --force "${line:8}@" ;;
    esac
  done <<< "$listing"
}

svn_do update --quiet --set-depth infinity "$wc/trunk"
sync_from="$pkg/$slug"; sync_to="$wc/trunk"
replace_tree

if [[ -n "$assets" ]]; then
  if [[ ! -d "$wc/assets" ]]; then svn_do mkdir --quiet "$wc/assets"; fi
  svn_do update --quiet --set-depth infinity "$wc/assets"
  sync_from="$assets"; sync_to="$wc/assets"
  replace_tree
  # WordPress.org serves an asset with the type svn holds for it; without
  # one a browser downloads the banner instead of showing it.
  while IFS= read -r file; do
    case "$file" in
      *.[pP][nN][gG]) mime=image/png ;;
      *.[jJ][pP][gG]|*.[jJ][pP][eE][gG]) mime=image/jpeg ;;
      *.[gG][iI][fF]) mime=image/gif ;;
      *.[sS][vV][gG]) mime=image/svg+xml ;;
      *) continue ;;
    esac
    # svn warns that an image type on a text-like file (an SVG) stops diff
    # and blame. That is the point; its other messages are shown.
    svn_do propset --quiet svn:mime-type "$mime" "$file@" 2> "$tmp/propset.err" \
      || { cat "$tmp/propset.err" >&2; fail "cannot set the mime type of an asset"; }
  done < <(find "$wc/assets" -type f -print)
fi

svn_do copy --quiet "$wc/trunk" "$wc/tags/$version"

echo "::group::Changes for ${slug} ${version}"
(cd "$wc" && svn_do status)
echo "::endgroup::"

# The user name in the private servers file, the password on stdin: neither
# is an argument, which any process of this user could read.
printf '[global]\nusername = %s\nstore-passwords = no\nstore-plaintext-passwords = no\nstore-auth-creds = no\n' \
  "$SVN_USERNAME" > "$cfg/servers"
rc=0
out="$(cd "$wc" && printf '%s\n' "$SVN_PASSWORD" | svn_do commit --password-from-stdin \
  -m "Release ${version}" . 2>&1)" || rc=$?
anonymous_config
# Read before the values are replaced: a short user name is part of
# "Committed revision".
revision="$(printf '%s\n' "$out" | sed -n 's/^Committed revision \([0-9][0-9]*\)\.$/\1/p' | tail -n 1)"
# Shown without either value, whatever the server or the client put there.
out="${out//"$SVN_PASSWORD"/***}"
out="${out//"$SVN_USERNAME"/***}"
printf '%s\n' "$out"
if [[ "$rc" != 0 ]]; then
  fail "the commit to ${url} failed. Check SVN_USERNAME and SVN_PASSWORD, and that the account may commit to ${slug}."
fi

# Read back from the server, not from the working copy.
svn_do info "${url}/tags/${version}" >/dev/null 2>&1 \
  || fail "the commit returned success but ${url}/tags/${version} is not there"

output "deployed=true"; output "revision=${revision}"
if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
  {
    echo "### WordPress.org deploy"
    echo
    echo "- Plugin: \`${slug}\`"
    echo "- Version: \`${version}\`, tagged as \`/tags/${version}\`"
    echo "- Revision: ${revision:-unknown}"
  } >> "$GITHUB_STEP_SUMMARY"
fi
echo "::notice::${slug} ${version} is deployed to WordPress.org (revision ${revision:-unknown})"
