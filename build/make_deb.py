#!/usr/bin/env python3
"""把 stage 目录打成 .deb（不依赖 dpkg-deb，纯标准库）。"""

import argparse
import gzip
import io
import os
import tarfile
import time

CONTROL = """Package: com.weishi.swapfix
Name: SwapFix (iOS 17)
Version: {version}
Architecture: {arch}
Section: Tweaks
Priority: optional
Depends: firmware (>= 15.0), preferenceloader
Maintainer: weishi
Author: weishi
Installed-Size: {size}
Description: 为 iPhone SE 2 / iOS 17.3.1 重写的 swap 插件
 swapfile 上限与禁删、iPad 式整 App 换出、freezer 参数调优、
 后台 App 档位保护。所有内核地址运行时定位并交叉校验，
 定位不到或候选不唯一时只记录、不写入。
"""

POSTINST = """#!/bin/sh
set -e
PLIST=/var/jb/Library/LaunchDaemons/com.weishi.swapfixd.plist
if [ -x /var/jb/usr/bin/launchctl ]; then
  /var/jb/usr/bin/launchctl unload "$PLIST" 2>/dev/null || true
  /var/jb/usr/bin/launchctl load "$PLIST" 2>/dev/null || true
else
  launchctl unload "$PLIST" 2>/dev/null || true
  launchctl load "$PLIST" 2>/dev/null || true
fi
killall -9 swapfixd 2>/dev/null || true
exit 0
"""

PRERM = """#!/bin/sh
PLIST=/var/jb/Library/LaunchDaemons/com.weishi.swapfixd.plist
if [ -x /var/jb/usr/bin/launchctl ]; then
  /var/jb/usr/bin/launchctl unload "$PLIST" 2>/dev/null || true
else
  launchctl unload "$PLIST" 2>/dev/null || true
fi
killall -9 swapfixd 2>/dev/null || true
exit 0
"""


def add_bytes(tar, name, data, mode=0o644):
    info = tarfile.TarInfo(name)
    info.size = len(data)
    info.mode = mode
    info.uid = 0
    info.gid = 0
    info.uname = "root"
    info.gname = "wheel"
    info.mtime = 0
    tar.addfile(info, io.BytesIO(data))


def gz(data):
    buf = io.BytesIO()
    with gzip.GzipFile(fileobj=buf, mode="wb", mtime=0, compresslevel=9) as f:
        f.write(data)
    return buf.getvalue()


def build_control_tar(version, arch, size):
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w", format=tarfile.GNU_FORMAT) as tar:
        add_bytes(tar, "./control", CONTROL.format(version=version, arch=arch, size=size).encode())
        add_bytes(tar, "./postinst", POSTINST.encode(), 0o755)
        add_bytes(tar, "./prerm", PRERM.encode(), 0o755)
    return gz(buf.getvalue())


def build_data_tar(stage):
    buf = io.BytesIO()
    entries = []
    for root, dirs, files in os.walk(stage):
        dirs.sort()
        for name in sorted(files):
            full = os.path.join(root, name)
            rel = os.path.relpath(full, stage)
            entries.append(rel)
    with tarfile.open(fileobj=buf, mode="w", format=tarfile.GNU_FORMAT) as tar:
        for rel in entries:
            full = os.path.join(stage, rel)
            arc = "./" + rel.replace(os.sep, "/")
            info = tar.gettarinfo(full, arcname=arc)
            info.uid = 0
            info.gid = 0
            info.uname = "root"
            info.gname = "wheel"
            info.mtime = 0
            with open(full, "rb") as f:
                tar.addfile(info, f)
    return gz(buf.getvalue())


def ar_member(name, data):
    hdr = "{:<16}{:<12}{:<6}{:<6}{:<8}{:<10}`\n".format(
        name, int(time.time()), 0, 0, "100644", len(data)
    )
    out = hdr.encode("ascii") + data
    if len(data) % 2:
        out += b"\n"
    return out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--stage", required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--version", default="1.0.1")
    ap.add_argument("--arch", default="iphoneos-arm64e")
    args = ap.parse_args()

    total = 0
    for root, _dirs, files in os.walk(args.stage):
        for f in files:
            total += os.path.getsize(os.path.join(root, f))
    size_kb = max(1, total // 1024)

    control = build_control_tar(args.version, args.arch, size_kb)
    data = build_data_tar(args.stage)

    deb = b"!<arch>\n"
    deb += ar_member("debian-binary", b"2.0\n")
    deb += ar_member("control.tar.gz", control)
    deb += ar_member("data.tar.gz", data)

    os.makedirs(args.out, exist_ok=True)
    path = os.path.join(args.out, "com.weishi.swapfix_{}_{}.deb".format(args.version, args.arch))
    with open(path, "wb") as f:
        f.write(deb)
    print("wrote", path, len(deb), "bytes")


if __name__ == "__main__":
    main()
