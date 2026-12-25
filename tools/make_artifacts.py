#!/usr/bin/env python3
"""工厂侧的工具：造完包，写一份 `artifacts.json`（造了什么）。

这份文件是**一手事实** —— 中转层（x-cmd/pkgbuild）据此汇总。
格式与架构由这里给出，不靠文件名反推（反推猜错一次就是一次 404）。

用法（工厂的 build 流程里最后一步）：
    python3 tools/make_artifacts.py \\
        --name spinip --version 0.5.0 \\
        --repo x-cmd-pkgbuild/spinip \\
        --out-dir out

产出 out/artifacts.json，随 release 一起发布。
"""

import argparse
import hashlib
import json
import os
import pathlib
import re
import subprocess
import sys

SUFFIX_FORMAT = [
    (".deb", "deb"),
    (".rpm", "rpm"),
    (".apk", "apk"),
    (".conda", "conda"),
    (".pkg.tar.zst", "pacman"),
]

# 资产名 → 架构（各家生态的叫法不同，这里保留资产自己的叫法）
ARCH_PATTERNS = [
    ("deb", re.compile(r"_([a-z0-9_]+)\.deb$")),
    ("rpm", re.compile(r"[.-]([a-z0-9_]+)\.rpm$")),
    ("apk", re.compile(r"-r0-([a-z0-9_]+)\.apk$")),
    ("pacman", re.compile(r"-([a-z0-9_]+)\.pkg\.tar\.zst$")),
]

CONDA_SUBDIRS = ("linux-64", "linux-aarch64", "osx-64", "osx-arm64", "win-64", "win-arm64", "noarch")


def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def classify(fn):
    fmt = None
    for suffix, f in SUFFIX_FORMAT:
        if fn.endswith(suffix):
            fmt = f
            break
    if fmt is None:
        return None, None
    if fmt == "conda":
        sub = next((s for s in CONDA_SUBDIRS if fn.startswith(s + "-")), None)
        return fmt, sub
    arch = None
    for f, pat in ARCH_PATTERNS:
        if f == fmt:
            m = pat.search(fn)
            if m:
                arch = m.group(1)
            break
    return fmt, arch


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--name", required=True)
    ap.add_argument("--version", required=True)
    ap.add_argument("--repo", required=True, help="owner/repo")
    ap.add_argument("--out-dir", required=True, help="包所在目录")
    ap.add_argument("--out", default=None, help="输出（默认 <out-dir>/artifacts.json）")
    args = ap.parse_args()

    out_dir = pathlib.Path(args.out_dir)
    tag = f"{args.name}-{args.version}"
    base = f"https://github.com/{args.repo}/releases/download/{tag}/"

    assets = []
    for p in sorted(out_dir.iterdir()):
        if not p.is_file() or p.name == "artifacts.json":
            continue
        fmt, arch = classify(p.name)
        if fmt is None:
            continue
        assets.append({
            "file": p.name,
            "format": fmt,
            "arch": arch,
            "sha256": sha256_file(p),
            "size": p.stat().st_size,
            "download": base + p.name,
        })

    if not assets:
        sys.exit(f"{out_dir} 里没有认得的包（认得：{', '.join(s for s, _ in SUFFIX_FORMAT)}）")

    doc = {
        "name": args.name,
        "version": args.version,
        "tag": tag,
        "assets": assets,
    }
    out = pathlib.Path(args.out) if args.out else out_dir / "artifacts.json"
    out.write_text(json.dumps(doc, indent=2, ensure_ascii=False) + "\n")
    print(f"写出 {out}（{len(assets)} 个资产）")
    for a in assets:
        print(f"  {a['format']:<7} {str(a['arch']):<12} {a['file']}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
