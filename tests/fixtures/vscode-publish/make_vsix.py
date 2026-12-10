#!/usr/bin/env python3
"""Pack this fixture as a .vsix, in the layout `vsce package` writes.

    python3 make_vsix.py <out-dir>

The self-test's package_command. A real extension runs its own vsce here
(`npx --no-install vsce package --out "$VSIX_OUT/"`); the fixture has no
node_modules, so the two files the registries read are written directly.
"""
import json
import sys
import zipfile

pkg = json.load(open("package.json"))
manifest = (
    '<?xml version="1.0" encoding="utf-8"?>\n'
    '<PackageManifest Version="2.0.0" xmlns="http://schemas.microsoft.com/developer/vsx-schema/2011">\n'
    f'  <Metadata><Identity Language="en-US" Id="{pkg["name"]}" Version="{pkg["version"]}"'
    f' Publisher="{pkg["publisher"]}" /><DisplayName>{pkg["displayName"]}</DisplayName></Metadata>\n'
    '</PackageManifest>\n')
out = f'{sys.argv[1]}/{pkg["name"]}-{pkg["version"]}.vsix'
with zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED) as z:
    z.writestr("extension.vsixmanifest", manifest)
    z.writestr("[Content_Types].xml", '<?xml version="1.0" encoding="utf-8"?><Types/>\n')
    for name in ("package.json", "extension.js", "README.md", "LICENSE", "BUILD"):
        z.write(name, f"extension/{name}")
print(out)
