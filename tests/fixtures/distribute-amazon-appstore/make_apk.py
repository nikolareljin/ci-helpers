#!/usr/bin/env python3
"""Write a minimal APK with a binary AndroidManifest.xml.

    python3 make_apk.py <out.apk> <package> <versionCode> [versionName] [how]

how: plain (default), utf8 (a UTF-8 string pool), stripped (attribute
names emptied, found by resource id only), text (a text manifest),
notmanifest (first element <application>), twice (an entry twice),
nomanifest, outside (an entry with a `..` segment), hexcode (versionCode
as TYPE_INT_HEX), strcode (versionCode as a string).
"""
import struct
import sys
import warnings
import zipfile

warnings.simplefilter("ignore")  # the duplicate member is a case


def pool(strings, utf8):
    offs, blob = [], b""
    for s in strings:
        offs.append(len(blob))
        if utf8:
            raw = s.encode("utf-8")
            blob += bytes([len(s), len(raw)]) + raw + b"\0"
        else:
            blob += struct.pack("<H", len(s)) + s.encode("utf-16-le") + b"\0\0"
    while len(blob) % 4:
        blob += b"\0"
    head = 28
    start = head + 4 * len(strings)
    body = b"".join(struct.pack("<I", o) for o in offs) + blob
    return struct.pack("<HHIIIIII", 0x0001, head, head + len(body), len(strings), 0,
                       0x100 if utf8 else 0, start, 0) + body


def axml(package, code, name, how):
    strings = ["versionCode", "versionName", "package", "manifest",
               "http://schemas.android.com/apk/res/android", package, name or "", str(code)]
    if how == "stripped":
        strings[0] = strings[1] = ""
    sp = pool(strings, how == "utf8")
    rm = struct.pack("<HHI", 0x0180, 8, 8 + 8) + struct.pack("<II", 0x0101021B, 0x0101021C)
    android = 4
    attrs = []
    ctype, cval, craw = 0x10, code, 0xFFFFFFFF
    if how == "hexcode":
        ctype = 0x11
    if how == "strcode":
        ctype, cval, craw = 0x03, 7, 7
    attrs.append(struct.pack("<IIIHBBI", android, 0, craw, 8, 0, ctype, cval))
    if name is not None:
        attrs.append(struct.pack("<IIIHBBI", android, 1, 6, 8, 0, 0x03, 6))
    attrs.append(struct.pack("<IIIHBBI", 0xFFFFFFFF, 2, 5, 8, 0, 0x03, 5))
    elem = 3 if how != "notmanifest" else 6
    ext = struct.pack("<IIHHHHHH", 0xFFFFFFFF, elem, 20, 20, len(attrs), 0, 0, 0) + b"".join(attrs)
    se = struct.pack("<HHIII", 0x0102, 16, 16 + len(ext), 1, 0xFFFFFFFF) + ext
    body = sp + rm + se
    return struct.pack("<HHI", 0x0003, 8, 8 + len(body)) + body


def main():
    out, package, code = sys.argv[1], sys.argv[2], int(sys.argv[3])
    name = sys.argv[4] if len(sys.argv) > 4 and sys.argv[4] != "-" else None
    how = sys.argv[5] if len(sys.argv) > 5 else "plain"
    manifest = axml(package, code, name, how)
    if how == "text":
        manifest = f'<manifest package="{package}" android:versionCode="{code}"/>'.encode()
    with zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED) as z:
        if how != "nomanifest":
            z.writestr("AndroidManifest.xml", manifest)
        z.writestr("classes.dex", b"dex\n035\0")
        if how == "twice":
            z.writestr("classes.dex", b"again")
        if how == "outside":
            z.writestr("lib/../../evil.so", b"x")


if __name__ == "__main__":
    main()
