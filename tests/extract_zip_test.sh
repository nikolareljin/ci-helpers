#!/usr/bin/env bash
# SCRIPT: extract_zip_test.sh
# DESCRIPTION: scripts/install_gitleaks.sh installs the Windows binary from
#              a fixture zip with unzip off PATH (windows-11-arm ships none),
#              writes only gitleaks.exe, and still refuses a wrong digest.
#              scripts/extract_zip.sh, with each reader found here, extracts
#              one entry or a tree, and refuses a traversing entry name, a
#              pattern or a leading "-" as an entry, a missing entry, a
#              name given twice, and a symlink out of the destination,
#              also through another symlink. With no reader at all it
#              fails with a message.
#              curl and uname are stubs; nothing is downloaded.
# USAGE: bash tests/extract_zip_test.sh
# ----------------------------------------------------
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
fail=0
ok() { echo "ok   $*"; }
bad() { echo "FAIL $*"; fail=1; }
command -v python3 >/dev/null 2>&1 || { echo "FAIL python3 is needed to build the fixtures"; exit 1; }

# Every program on PATH except unzip, the readers under test, and tar.
mkdir "$work/nounzip"
IFS=: read -r -a dirs <<< "$PATH"
for d in "${dirs[@]}"; do
  [[ -d "$d" ]] || continue
  for f in "$d"/*; do
    n="${f##*/}"
    case "$n" in unzip|bsdtar|tar|python|python3*) continue ;; esac
    [[ -x "$f" && ! -e "$work/nounzip/$n" ]] && ln -s "$f" "$work/nounzip/$n"
  done
done
ln -s "$(command -v python3)" "$work/nounzip/python3"
mkdir "$work/noreader"
for f in "$work"/nounzip/*; do [[ "${f##*/}" == python3 ]] || ln -s "$(readlink "$f")" "$work/noreader/${f##*/}"; done
PATH="$work/nounzip" command -v unzip >/dev/null 2>&1 && bad "premise: unzip still on the test PATH"

# Fixtures.
python3 -I - "$work" <<'PY'
import sys, zipfile, os
w = sys.argv[1]
def add(z, name, data, mode=0o644, link=False):
    i = zipfile.ZipInfo(name)
    i.external_attr = ((0o120000 if link else 0o100000) | mode) << 16
    z.writestr(i, data)
with zipfile.ZipFile(os.path.join(w, "gitleaks.zip"), "w") as z:
    add(z, "gitleaks.exe", "#!/bin/sh\necho fake gitleaks\n", 0o755)
    add(z, "README.md", "readme\n")
with zipfile.ZipFile(os.path.join(w, "tree.zip"), "w") as z:
    add(z, "sdk/bin/tool", "#!/bin/sh\necho tool\n", 0o755)
    add(z, "sdk/lib/a.txt", "a\n")
    add(z, "sdk/link", "bin/tool", 0o777, link=True)
with zipfile.ZipFile(os.path.join(w, "dotdot.zip"), "w") as z:
    add(z, "../evil", "x\n")
with zipfile.ZipFile(os.path.join(w, "abs.zip"), "w") as z:
    add(z, "/tmp/evil", "x\n")
with zipfile.ZipFile(os.path.join(w, "badlink.zip"), "w") as z:
    add(z, "out", "../../outside", 0o777, link=True)
with zipfile.ZipFile(os.path.join(w, "abslink.zip"), "w") as z:
    add(z, "d/out", "/etc", 0o777, link=True)
# Each link alone stays inside; l1 through d leaves.
with zipfile.ZipFile(os.path.join(w, "chain.zip"), "w") as z:
    add(z, "l1", "d/..", 0o777, link=True)
    add(z, "d", ".", 0o777, link=True)
import warnings; warnings.simplefilter("ignore")
with zipfile.ZipFile(os.path.join(w, "dup.zip"), "w") as z:
    add(z, "gitleaks.exe", "one\n")
    add(z, "gitleaks.exe", "two\n")
PY

# install_gitleaks.sh on a stub Windows runner, no unzip on PATH.
mkdir "$work/stubs"
cat > "$work/stubs/curl" <<'SH'
#!/bin/sh
out=""
while [ $# -gt 0 ]; do case "$1" in -o) out="$2"; shift 2 ;; *) shift ;; esac; done
cp "$FAKE" "$out"
SH
# shellcheck disable=SC2016 # $1 belongs to the stub
printf '#!/bin/sh\ncase "$1" in -s) echo MINGW64_NT-10.0 ;; -m) echo x86_64 ;; esac\n' > "$work/stubs/uname"
chmod +x "$work/stubs/curl" "$work/stubs/uname"
sha="$(python3 -c 'import hashlib, sys; print(hashlib.sha256(open(sys.argv[1], "rb").read()).hexdigest())' "$work/gitleaks.zip")"
install() {  # $1 = digest
  mkdir -p "$work/rt"; : > "$work/out"
  env PATH="$work/stubs:$work/nounzip" FAKE="$work/gitleaks.zip" RUNNER_TEMP="$work/rt" \
    GITHUB_OUTPUT="$work/out" GITLEAKS_VERSION=v0.0.1 GITLEAKS_SHA256="$1" \
    bash "$root/scripts/install_gitleaks.sh" > "$work/install.log" 2>&1
}
if install "$sha"; then
  gl="$(sed -n 's/^gl_bin=//p' "$work/out")"
  if [[ -f "$gl" && "$(cat "$gl")" == *"fake gitleaks"* ]]; then ok "install_gitleaks.sh installs gitleaks.exe from a zip without unzip"; else bad "gl_bin '$gl' is not the fixture binary"; fi
  [[ ! -e "$(dirname "$gl")/README.md" ]] && ok "only gitleaks.exe is written" || bad "README.md was extracted beside the binary"
else
  bad "install_gitleaks.sh failed without unzip:"; sed 's/^/     | /' "$work/install.log"
fi
if install "$(printf '%064d' 0)"; then bad "install_gitleaks.sh accepted a wrong digest"
elif grep -q "Checksum mismatch" "$work/install.log"; then ok "a wrong digest is still refused"
else bad "wrong digest failed for another reason:"; sed 's/^/     | /' "$work/install.log"; fi

# extract_zip.sh with each reader this machine has.
readers=(python)
unzip -v 2>/dev/null | grep -q Info-ZIP && readers+=(unzip)
for t in bsdtar tar; do
  if command -v "$t" >/dev/null 2>&1 && "$t" --version 2>/dev/null | grep -q bsdtar; then readers+=(bsdtar); break; fi
done
ez="$root/scripts/extract_zip.sh"
for tool in "${readers[@]}"; do
  d="$work/x-$tool"; mkdir -p "$d"
  if EXTRACT_ZIP_TOOL="$tool" bash "$ez" member "$work/gitleaks.zip" gitleaks.exe "$d/one" 2>/dev/null && grep -q "fake gitleaks" "$d/one"; then ok "$tool: member"; else bad "$tool: member"; fi
  if EXTRACT_ZIP_TOOL="$tool" bash "$ez" tree "$work/tree.zip" "$d/t" 2>/dev/null && [[ -x "$d/t/sdk/bin/tool" && -f "$d/t/sdk/lib/a.txt" && -L "$d/t/sdk/link" ]]; then ok "$tool: tree keeps the mode and the symlink"; else bad "$tool: tree"; fi
  [[ "$(EXTRACT_ZIP_TOOL="$tool" bash "$ez" list "$work/tree.zip" 2>/dev/null | sort | tr '\n' ' ')" == "sdk/bin/tool sdk/lib/a.txt sdk/link " ]] && ok "$tool: list" || bad "$tool: list"
  for z in dotdot abs; do
    if EXTRACT_ZIP_TOOL="$tool" bash "$ez" tree "$work/$z.zip" "$d/$z" 2>/dev/null; then bad "$tool: $z.zip extracted"; else ok "$tool: $z.zip refused"; fi
  done
  [[ ! -e "$work/evil" && ! -e "$d/evil" ]] || bad "$tool: a file landed outside the destination"
  if EXTRACT_ZIP_TOOL="$tool" bash "$ez" member "$work/gitleaks.zip" 'gitleaks*' "$d/p" 2>/dev/null; then bad "$tool: a pattern was taken as an entry"; else ok "$tool: a pattern as entry is refused"; fi
  if EXTRACT_ZIP_TOOL="$tool" bash "$ez" member "$work/gitleaks.zip" missing.exe "$d/m" 2>/dev/null; then bad "$tool: a missing entry passed"; else ok "$tool: a missing entry fails"; fi
  if EXTRACT_ZIP_TOOL="$tool" bash "$ez" tree "$work/badlink.zip" "$work/bl-$tool/in" 2>/dev/null; then bad "$tool: a symlink out of the destination passed"; else ok "$tool: a symlink out of the destination is refused"; fi
  if EXTRACT_ZIP_TOOL="$tool" bash "$ez" tree "$work/abslink.zip" "$work/al-$tool/in" 2>/dev/null; then bad "$tool: an absolute symlink passed"; else ok "$tool: an absolute symlink is refused"; fi
  if EXTRACT_ZIP_TOOL="$tool" bash "$ez" tree "$work/chain.zip" "$work/ch-$tool/in" 2>/dev/null; then bad "$tool: a symlink out through another symlink passed"; else ok "$tool: a symlink out through another symlink is refused"; fi
  if EXTRACT_ZIP_TOOL="$tool" bash "$ez" tree "$work/badlink.zip" "$work/ts-$tool/in/" 2>/dev/null; then bad "$tool: a symlink out passed with <dest-dir>/"; else ok "$tool: a symlink out is refused with <dest-dir>/"; fi
  if EXTRACT_ZIP_TOOL="$tool" bash "$ez" member "$work/dup.zip" gitleaks.exe "$d/dup" 2>/dev/null; then bad "$tool: a duplicate entry name passed"; else ok "$tool: a duplicate entry name is refused"; fi
  if EXTRACT_ZIP_TOOL="$tool" bash "$ez" member "$work/gitleaks.zip" -x "$d/dash" 2>/dev/null; then bad "$tool: an entry starting with - passed"; else ok "$tool: an entry starting with - is refused"; fi
done

# The fallback order, and no reader at all.
mkdir -p "$work/fb"
if PATH="$work/nounzip" bash "$root/scripts/extract_zip.sh" member "$work/gitleaks.zip" gitleaks.exe "$work/fb/one" 2>/dev/null; then ok "no unzip: falls back"; else bad "no unzip: no fallback"; fi
# An unzip that is not Info-ZIP (BusyBox has no -Z1) is passed over.
mkdir -p "$work/bbunzip"; cp -P "$work"/nounzip/* "$work/bbunzip/"
printf '#!/bin/sh\necho "BusyBox v1.36.1 multi-call binary."\nexit 1\n' > "$work/bbunzip/unzip"; chmod +x "$work/bbunzip/unzip"
if PATH="$work/bbunzip" bash "$root/scripts/extract_zip.sh" member "$work/gitleaks.zip" gitleaks.exe "$work/fb/bb" 2>/dev/null && grep -q "fake gitleaks" "$work/fb/bb"; then ok "a BusyBox unzip: falls back"; else bad "a BusyBox unzip was used"; fi
rc=0; PATH="$work/noreader" bash "$root/scripts/extract_zip.sh" list "$work/gitleaks.zip" > /dev/null 2> "$work/none.err" || rc=$?
if [[ "$rc" == 2 ]] && grep -q "no zip reader" "$work/none.err"; then ok "no reader: exit 2 with a message"; else bad "no reader: rc=$rc $(cat "$work/none.err")"; fi

[[ "$fail" == 0 ]] && echo "extract_zip_test: passed" || { echo "extract_zip_test: FAILED"; exit 1; }
