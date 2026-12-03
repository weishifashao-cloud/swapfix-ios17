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
Conflicts: com.gavin.swapfix
Replaces: com.gavin.swapfix
Maintainer: weishi
Author: weishi
Installed-Size: {size}
Description: 为 iPhone SE 2 / iOS 17.3.1 重写的 swap 插件
 swapfile 上限与禁删、iPad 式整 App 换出、freezer 参数调优、
 后台 App 档位保护。所有内核地址运行时定位并交叉校验，
 定位不到或候选不唯一时只记录、不写入。
"""

POSTINST = """#!/bin/sh
PLIST=/var/jb/Library/LaunchDaemons/com.weishi.swapfixd.plist
LEGACY=/var/jb/Library/LaunchDaemons/com.gavin.swapfixd.plist

# 老包（com.gavin.swapfix）的守护进程如果还在跑，先停掉，避免两个进程抢同一批内核变量
if [ -f "$LEGACY" ]; then
  launchctl unload "$LEGACY" 2>/dev/null || true
  killall -9 swapfixd.native 2>/dev/null || true
  rm -f "$LEGACY"
fi
killall -9 swapfixd 2>/dev/null || true

if [ -x /var/jb/usr/bin/launchctl ]; then
  /var/jb/usr/bin/launchctl unload "$PLIST" 2>/dev/null || true
  /var/jb/usr/bin/launchctl load "$PLIST" 2>/dev/null || true
fi
launchctl unload "$PLIST" 2>/dev/null || true
launchctl load "$PLIST" 2>/dev/null || true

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


def build_data_tar(stage, exec_paths=()):
    buf = io.BytesIO()
    dirs_rel = []
    files_rel = []
    for root, dirs, files in os.walk(stage):
        dirs.sort()
        rel = os.path.relpath(root, stage)
        if rel != ".":
            dirs_rel.append(rel)
        for name in sorted(files):
            files_rel.append(os.path.relpath(os.path.join(root, name), stage))

    with tarfile.open(fileobj=buf, mode="w", format=tarfile.GNU_FORMAT) as tar:
        # 目录项必须先写：dpkg 不会替我们 mkdir -p
        for rel in sorted(dirs_rel, key=lambda p: (p.count(os.sep), p)):
            arc = "./" + rel.replace(os.sep, "/")
            # var/jb 可能是符号链接，别用目录项覆盖它
            if arc in ("./var", "./var/jb"):
                continue
            info = tarfile.TarInfo(arc)
            info.type = tarfile.DIRTYPE
            info.mode = 0o755
            info.uid = 0
            info.gid = 0
            info.uname = "root"
            info.gname = "wheel"
            info.mtime = 0
            tar.addfile(info)

        for rel in sorted(files_rel):
            full = os.path.join(stage, rel)
            arc = "./" + rel.replace(os.sep, "/")
            info = tar.gettarinfo(full, arcname=arc)
            info.mode = 0o755 if rel.replace(os.sep, "/") in exec_paths else 0o644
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
    ap.add_argument("--version", default="1.0.2")
    ap.add_argument("--arch", default="iphoneos-arm64e")
    ap.add_argument("--exec", default="", help="逗号分隔的相对路径，强制 0755（Windows 上重打包用）")
    args = ap.parse_args()

    total = 0
    for root, _dirs, files in os.walk(args.stage):
        for f in files:
            total += os.path.getsize(os.path.join(root, f))
    size_kb = max(1, total // 1024)

    control = build_control_tar(args.version, args.arch, size_kb)
    exec_paths = {x.strip() for x in args.exec.split(",") if x.strip()}
    data = build_data_tar(args.stage, exec_paths)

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
