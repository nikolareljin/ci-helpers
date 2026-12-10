#!/usr/bin/env python3
"""The name and version inside an npm tarball, for scripts/npm_publish.sh.

    python3 -I scripts/npm_package_info.py <package.tgz>

Prints `name<TAB>version`. Exit 1 with the reason on stderr for a tarball
npm-publish.yml refuses: a member outside package/, a member twice, a link
or other special file, no package/package.json, `private: true`, a version
with build metadata, or a name or version npm would not publish. The tarball
is only read; nothing is extracted.
"""
import json, re, sys, tarfile
path = sys.argv[1]
try:
    tf = tarfile.open(path, "r:gz")
    members = tf.getmembers()
except Exception as e:
    print(f"the tarball cannot be read: {e}", file=sys.stderr); sys.exit(1)
manifest = None
seen = set()
for m in members:
    n = m.name
    # Two members of one name: which one npm reads is not this script's choice.
    if n.rstrip("/") in seen:
        print(f"the tarball holds '{n}' twice", file=sys.stderr); sys.exit(1)
    seen.add(n.rstrip("/"))
    if not (n == "package" or n.startswith("package/")) or ".." in n.split("/") or "\\" in n:
        print(f"the tarball holds '{n}', outside package/", file=sys.stderr); sys.exit(1)
    if not (m.isfile() or m.isdir()):
        print(f"the tarball holds '{n}', which is not a file or a directory", file=sys.stderr); sys.exit(1)
    if n == "package/package.json":
        manifest = m
if manifest is None:
    print("the tarball has no package/package.json", file=sys.stderr); sys.exit(1)
try:
    pkg = json.load(tf.extractfile(manifest))
except Exception as e:
    print(f"package/package.json is not JSON: {e}", file=sys.stderr); sys.exit(1)
if not isinstance(pkg, dict):
    print("package/package.json is not an object", file=sys.stderr); sys.exit(1)
if pkg.get("private") is True:
    print("package.json says private: true; npm refuses to publish it", file=sys.stderr); sys.exit(1)
name, version = pkg.get("name"), pkg.get("version")
if not isinstance(name, str) or len(name) > 214 or not re.fullmatch(r"(@[a-z0-9][a-z0-9._~-]*/)?[a-z0-9][a-z0-9._~-]*", name):
    print(f"package name {name!r} is not one npm publishes", file=sys.stderr); sys.exit(1)
if not isinstance(version, str) or not re.fullmatch(r"(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-[0-9A-Za-z.-]+)?(\+[0-9A-Za-z.-]+)?", version):
    print(f"version {version!r} is not a semantic version", file=sys.stderr); sys.exit(1)
if "+" in version:
    # The registry drops it: 1.0.0+b is stored, and later asked for, as 1.0.0.
    print(f"version {version!r} has build metadata; the registry drops it, so publish {version.split('+')[0]!r}", file=sys.stderr); sys.exit(1)
print(f"{name}\t{version}")
