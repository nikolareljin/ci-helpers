#!/usr/bin/env bash
# SCRIPT: docker_scan_oci.sh
# DESCRIPTION: Scan an OCI image layout, as `docker buildx build --output
#              type=oci,tar=false` writes it, with the Trivy binary
#              install_trivy.sh unpacked, before anything is pushed. Every
#              platform image in the layout is scanned: Trivy reads only the
#              first image of a layout, so each platform gets a layout of
#              its own, an index.json naming that one manifest beside a link
#              to the same blobs. An attestation manifest is skipped only
#              when its layers are all in-toto statements and it refers to
#              an image of the same index; else the layout is refused, as
#              it is when a manifest body is not the type its descriptor
#              names. The scan runs with --skip-db-update --offline-scan against the database install_trivy.sh
#              --download-db fetched, and reads no registry.
# USAGE: LAYOUT=dir TRIVY_PATH=/path/trivy CACHE_DIR=dir bash scripts/docker_scan_oci.sh
# ENVIRONMENT:
#   LAYOUT            The OCI layout directory (required).
#   TRIVY_PATH         The Trivy binary (required).
#   CACHE_DIR         Trivy's cache directory, holding the database (required).
#   SEVERITY          Severities reported, comma-separated (default
#                     CRITICAL,HIGH).
#   FAIL_ON_FINDINGS  true: a finding fails the scan. false: findings are
#                     printed and a warning is written (default true).
#   IGNORE_UNFIXED    true: findings with no fixed version are left out
#                     (default true).
#   GITHUB_OUTPUT     Receives platforms=<count scanned> and
#                     findings=<true|false>.
# EXIT CODES:
#   0  Every platform was scanned; no finding, or FAIL_ON_FINDINGS is false.
#   1  A finding with FAIL_ON_FINDINGS true; or Trivy failed, the layout is
#      not as described or holds no platform image, whatever the policy.
#   2  No python3, no Trivy binary, or a setting that is not valid.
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
unset -v args cache count descriptor fail_on findings found_code ignore_unfixed label layout list one rc
unset -v severity severity_re trivy work
unset -v LC_ALL

export LC_ALL=C

fail() { echo "::error::$*" >&2; exit 1; }
usage() { echo "::error::$*" >&2; exit 2; }

layout="${LAYOUT:-}"
trivy="${TRIVY_PATH:-}"
cache="${CACHE_DIR:-}"
severity="${SEVERITY:-CRITICAL,HIGH}"
fail_on="${FAIL_ON_FINDINGS:-true}"
ignore_unfixed="${IGNORE_UNFIXED:-true}"
# Trivy exits 1 for its own errors. A code of its own for findings keeps "the
# image has findings" apart from "the scan did not run".
found_code=10

command -v python3 >/dev/null 2>&1 || usage "python3 is not on PATH."
[[ -n "$trivy" && -f "$trivy" && -x "$trivy" ]] || usage "TRIVY_PATH '$trivy' is not an executable file; run install_trivy.sh --download-db first."
[[ -n "$cache" && -d "$cache" ]] || usage "CACHE_DIR '$cache' is not a directory."
severity_re='^(UNKNOWN|LOW|MEDIUM|HIGH|CRITICAL)(,(UNKNOWN|LOW|MEDIUM|HIGH|CRITICAL))*$'
[[ "$severity" =~ $severity_re ]] || usage "SEVERITY '$severity' is not a comma-separated list of UNKNOWN, LOW, MEDIUM, HIGH, CRITICAL."
case "$fail_on" in true|false) ;; *) usage "FAIL_ON_FINDINGS is '$fail_on', not true or false." ;; esac
case "$ignore_unfixed" in true|false) ;; *) usage "IGNORE_UNFIXED is '$ignore_unfixed', not true or false." ;; esac

[[ -n "$layout" && -d "$layout" && ! -L "$layout" ]] || fail "LAYOUT '$layout' is not a directory."
layout="$(cd "$layout" && pwd -P)"
[[ -d "$layout/blobs/sha256" && ! -L "$layout/blobs" && ! -L "$layout/blobs/sha256" ]] || fail "the layout has no blobs/sha256 directory."

work="$(mktemp -d)"
trap 'rm -rf -- "$work"' EXIT

# One line per platform image: "<os>/<arch>[/<variant>] <descriptor JSON>".
# The top index names one manifest (docker_push_oci.sh refuses any other
# layout): an image, or the index of a multi-platform build.
list="$work/platforms"
python3 -I - "$layout" > "$list" <<'PY' || fail "the layout's index is not usable."
import json, os, re, sys
root = sys.argv[1]
IMAGE = ("application/vnd.oci.image.manifest.v1+json", "application/vnd.docker.distribution.manifest.v2+json")
INDEX = ("application/vnd.oci.image.index.v1+json", "application/vnd.docker.distribution.manifest.list.v2+json")

def blob(desc):
    d = desc.get("digest", "") if isinstance(desc, dict) else ""
    if not isinstance(d, str) or not re.fullmatch(r"sha256:[0-9a-f]{64}", d):
        sys.exit("a manifest digest is not sha256:<64 hex>")
    p = os.path.join(root, "blobs", "sha256", d[7:])
    if not os.path.isfile(p) or os.path.islink(p):
        sys.exit(f"{d} is not in blobs/sha256")
    try:
        with open(p, encoding="utf-8") as f:
            return json.load(f)
    except (OSError, ValueError) as e:
        sys.exit(f"{d} is unreadable: {e}")

def manifest(desc, types):
    # The body must be what the descriptor says: skopeo pushes a manifest as
    # the type it reads, and an image body that also names manifests, or one
    # whose own mediaType is an index, would push images never scanned.
    body = blob(desc)
    t = desc.get("mediaType")
    if t not in types or not isinstance(body, dict) or body.get("mediaType", t) != t:
        sys.exit(f"a manifest of type {t!r} does not hold what its descriptor says")
    if t in IMAGE and "manifests" in body or t in INDEX and ("layers" in body or "config" in body):
        sys.exit(f"a manifest of type {t!r} holds fields of another type")
    return body

def word(v):
    return v if isinstance(v, str) and re.fullmatch(r"[A-Za-z0-9._-]{1,32}", v) else None

try:
    with open(os.path.join(root, "oci-layout"), encoding="utf-8") as f:
        if json.load(f).get("imageLayoutVersion") != "1.0.0":
            sys.exit("oci-layout is not imageLayoutVersion 1.0.0")
    with open(os.path.join(root, "index.json"), encoding="utf-8") as f:
        top = json.load(f)
except (OSError, ValueError, AttributeError) as e:
    sys.exit(f"oci-layout or index.json unreadable: {e}")
m = top.get("manifests") if isinstance(top, dict) else None
if not isinstance(m, list) or len(m) != 1 or not isinstance(m[0], dict):
    sys.exit("index.json does not name exactly one manifest")
first = blob(m[0])
kind = m[0].get("mediaType") or (first.get("mediaType") if isinstance(first, dict) else None)
if kind in IMAGE + INDEX:
    first = manifest(dict(m[0], mediaType=kind), IMAGE + INDEX)
out = []
atts = []
if kind in IMAGE:
    out.append(("image", m[0]))
elif kind in INDEX:
    children = first.get("manifests") if isinstance(first, dict) else None
    if not isinstance(children, list):
        sys.exit("the image index names no manifests")
    for c in children:
        if not isinstance(c, dict):
            sys.exit("the image index holds an entry that is not a descriptor")
        ann = c.get("annotations") if isinstance(c.get("annotations"), dict) else {}
        plat = c.get("platform") if isinstance(c.get("platform"), dict) else {}
        # buildx lists a provenance or SBOM attestation as a manifest of
        # platform unknown/unknown with this annotation. It is not an image.
        # The annotation alone is not trusted: the manifest must carry only
        # in-toto layers and refer to an image of this index, or it is an
        # image that would be pushed and never scanned.
        if ann.get("vnd.docker.reference.type") == "attestation-manifest":
            atts.append(c)
            continue
        # Without that annotation an unknown/unknown manifest is refused, not
        # skipped: skipped, it would be pushed and never scanned.
        if plat.get("os") == "unknown" and plat.get("architecture") == "unknown":
            sys.exit("the image index holds an unknown/unknown manifest that is not an attestation")
        if c.get("mediaType") not in IMAGE:
            sys.exit(f"the image index holds a manifest of type {c.get('mediaType')!r}")
        os_, arch, var = word(plat.get("os")), word(plat.get("architecture")), plat.get("variant")
        if not os_ or not arch or (var is not None and not word(var)):
            sys.exit("an image in the index has no usable platform")
        manifest(c, IMAGE)
        out.append(("/".join(x for x in (os_, arch, var) if x), c))
else:
    sys.exit(f"index.json names a manifest of type {kind!r}")
if not out:
    sys.exit("the layout holds no platform image to scan")
scanned = {d.get("digest") for _, d in out}
for c in atts:
    body = manifest(c, IMAGE)
    layers = body.get("layers") if isinstance(body, dict) else None
    if not isinstance(layers, list) or not layers or not all(
            isinstance(l, dict) and isinstance(l.get("mediaType"), str)
            and l["mediaType"].startswith("application/vnd.in-toto+") for l in layers):
        sys.exit("an attestation-manifest entry holds a layer that is not an in-toto statement")
    if c["annotations"].get("vnd.docker.reference.digest") not in scanned:
        sys.exit("an attestation-manifest entry refers to no image in the index")
for label, desc in out:
    keep = {k: desc[k] for k in ("mediaType", "digest", "size", "platform") if k in desc}
    keep.setdefault("mediaType", IMAGE[0])
    print(label, json.dumps(keep, separators=(",", ":"), sort_keys=True))
PY

args=(--scanners vuln --skip-db-update --offline-scan --format table --severity "$severity" --exit-code "$found_code")
if [[ "$ignore_unfixed" == true ]]; then args+=(--ignore-unfixed); fi

count=0
findings=false
while IFS=' ' read -r label descriptor; do
  [[ -n "$label" && -n "$descriptor" ]] || fail "the platform list is not readable."
  count=$((count + 1))
  one="$work/layout.$count"
  mkdir "$one"
  printf '{"imageLayoutVersion":"1.0.0"}' > "$one/oci-layout"
  printf '{"schemaVersion":2,"mediaType":"application/vnd.oci.image.index.v1+json","manifests":[%s]}' "$descriptor" > "$one/index.json"
  ln -s "$layout/blobs" "$one/blobs"
  echo "Scanning $label ($severity)"
  rc=0
  "$trivy" --cache-dir "$cache" --disable-telemetry --skip-version-check image "${args[@]}" --input "$one" < /dev/null || rc=$?
  if (( rc == found_code )); then
    findings=true
    echo "Findings in $label."
  elif (( rc != 0 )); then
    fail "Trivy exited $rc scanning $label: the scan did not finish, so nothing is pushed."
  fi
done < "$list"

(( count > 0 )) || fail "the layout holds no platform image to scan."
echo "Scanned $count platform image(s); findings: $findings"
if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
  printf 'platforms=%s\nfindings=%s\n' "$count" "$findings" >> "$GITHUB_OUTPUT"
fi
if [[ "$findings" == true ]]; then
  if [[ "$fail_on" == true ]]; then
    fail "the image has $severity findings; nothing is pushed. Fix them, or set fail_on_scan_findings: false to push with a warning."
  fi
  echo "::warning::the image has $severity findings; it is pushed because fail_on_scan_findings is false."
fi
