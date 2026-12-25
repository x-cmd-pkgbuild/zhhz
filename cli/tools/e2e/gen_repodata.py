#!/usr/bin/env python3
"""扫频道目录，生成各 subdir 的索引。

产出（每个 subdir 一份）：
    repodata.json            标准索引
    repodata.json.zst        压缩索引（pixi / 新版 mamba 优先读）
    current_repodata.json    给老求解器（内网里较老的 conda）

包文件放哪儿由 --url-map 决定：
    不给  → 包就在索引旁边（相对路径）
    给了  → 包在 GitHub Release，索引里写绝对 URL（包不进 git 仓）

索引条目里的 name / version / build / depends 全部从包自己的
info/index.json 读 —— 不靠文件名猜（包名里带 '-' 时文件名会歧义）。

用法：
    python3 tools/gen_repodata.py --channel channel
    python3 tools/gen_repodata.py --channel channel --url-map release-map.json
"""

import argparse
import hashlib
import io
import json
import os
import sys
import tarfile
import zipfile

try:
    import zstandard
except ImportError:
    sys.exit("需要 zstandard：pip3 install zstandard")


def digests(path):
    md5 = hashlib.md5()
    sha = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            md5.update(chunk)
            sha.update(chunk)
    return md5.hexdigest(), sha.hexdigest()


def read_index_json(path):
    """从 .conda 里读出 info/index.json（包自己的元数据，最权威）。"""
    with zipfile.ZipFile(path) as zf:
        names = [n for n in zf.namelist() if n.startswith("info-") and n.endswith(".tar.zst")]
        if not names:
            return {}
        dctx = zstandard.ZstdDecompressor()
        raw = dctx.decompress(zf.read(names[0]))
        with tarfile.open(fileobj=io.BytesIO(raw)) as tf:
            for member in tf.getmembers():
                if member.name.endswith("info/index.json"):
                    return json.loads(tf.extractfile(member).read().decode())
    return {}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--channel", default="channel")
    ap.add_argument("--url-map", default=None, help="JSON: {子目录/文件名: 绝对 URL}")
    args = ap.parse_args()

    url_map = {}
    if args.url_map:
        with open(args.url_map, encoding="utf-8") as f:
            url_map = json.load(f)

    channel = os.path.abspath(args.channel)

    for subdir in sorted(os.listdir(channel)):
        subdir_path = os.path.join(channel, subdir)
        if not os.path.isdir(subdir_path):
            continue
        packages = {}
        for fn in sorted(os.listdir(subdir_path)):
            if not fn.endswith(".conda"):
                continue
            path = os.path.join(subdir_path, fn)
            md5, sha = digests(path)
            index = read_index_json(path)
            entry = {
                "build": index.get("build", "0"),
                "build_number": index.get("build_number", 0),
                "depends": index.get("depends", []),
                "constrains": index.get("constrains", []),
                "license": index.get("license", "Unknown"),
                "md5": md5,
                "name": index.get("name", fn.split("-")[0]),
                "sha256": sha,
                "size": os.path.getsize(path),
                "subdir": index.get("subdir", subdir),
                "timestamp": index.get("timestamp", 0),
                "version": index.get("version", "0"),
            }
            absolute = url_map.get(f"{subdir}/{fn}")
            if absolute:
                entry["url"] = absolute
            packages[fn] = entry

        repodata = {
            "info": {"subdir": subdir},
            "packages": {},
            "packages.conda": packages,
            "removed": [],
        }
        text = json.dumps(repodata, indent=2, sort_keys=True)
        with open(os.path.join(subdir_path, "repodata.json"), "w", encoding="utf-8") as f:
            f.write(text)
        with open(os.path.join(subdir_path, "current_repodata.json"), "w", encoding="utf-8") as f:
            f.write(text)
        cctx = zstandard.ZstdCompressor(level=19)
        with open(os.path.join(subdir_path, "repodata.json.zst"), "wb") as f:
            f.write(cctx.compress(text.encode()))
        print(f"{subdir}: {len(packages)} packages", file=sys.stderr)


if __name__ == "__main__":
    main()
