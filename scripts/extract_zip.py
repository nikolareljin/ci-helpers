#!/usr/bin/env python3
"""The Python reader for extract_zip.sh, which checks its arguments.

    python3 -I extract_zip.py list   <zip>
    python3 -I extract_zip.py member <zip> <entry> <out-file>
    python3 -I extract_zip.py tree   <zip> <dest-dir>

Refuses an absolute name, a drive letter, a backslash or a .. segment in
any entry, a write outside <dest-dir>, and a symlink that points out of it.
Keeps mode bits and symlinks, which ZipFile.extractall drops.
"""
import os, stat, sys, zipfile
mode, zpath = sys.argv[1], sys.argv[2]
def bad(name):
    return (name.startswith("/") or "\\" in name or (len(name) > 1 and name[1] == ":")
            or ".." in name.rstrip("/").split("/"))
with zipfile.ZipFile(zpath) as z:
    infos = z.infolist()
    for i in infos:
        if bad(i.filename):
            sys.exit("unsafe entry name in the archive: " + repr(i.filename))
    if mode == "list":
        # Bytes and "\n": text mode on Windows would end each line in "\r\n".
        sys.stdout.buffer.write(b"".join(i.filename.encode() + b"\n" for i in infos))
    elif mode == "member":
        data = z.read(z.getinfo(sys.argv[3]))
        with open(sys.argv[4], "wb") as f:
            f.write(data)
    else:
        root = os.path.realpath(sys.argv[3])
        def inside(p):
            return p == root or p.startswith(root + os.sep)
        for i in infos:
            target = os.path.join(root, *[p for p in i.filename.split("/") if p])
            if not inside(os.path.realpath(os.path.dirname(target))):
                sys.exit("entry leaves the destination: " + repr(i.filename))
            m = i.external_attr >> 16
            if i.is_dir():
                os.makedirs(target, exist_ok=True)
                continue
            os.makedirs(os.path.dirname(target), exist_ok=True)
            if os.path.lexists(target):
                os.remove(target)
            if stat.S_ISLNK(m):
                link = z.read(i).decode()
                if os.path.isabs(link) or not inside(os.path.realpath(os.path.join(os.path.dirname(target), link))):
                    sys.exit("symlink leaves the destination: " + repr(i.filename))
                os.symlink(link, target)
                continue
            with z.open(i) as src, open(target, "wb") as f:
                while True:
                    chunk = src.read(1 << 20)
                    if not chunk:
                        break
                    f.write(chunk)
            if m & 0o777:
                os.chmod(target, m & 0o777)
