#!/bin/sh
# 通用工厂构建：按清单造出各生态的包，写 artifacts.json，跑自测。
#
# 造包在**工厂**（不签名）—— 私钥只在有钥匙的生态仓里，搬不动。
#
# 用法：
#   build-cli-packages.sh --name zhhz --manifest manifest.yml \\
#       --repo ljh-sh/zhhz --out cli/out --spec cli/test-spec.txt \\
#       --desc "Simplified/Traditional Chinese conversion"
#
# 依赖（都在本目录 tools/ 下，从母版仓复制）：
#   build-cli-deb.sh / build-cli-rpm.sh / build-apk.sh / build-pkg.sh
#   build_conda.py / fetch_binary.sh / make_artifacts.py
#   e2e/packages.sh（通用测试台）
set -eu

HERE="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"

NAME=""; MANIFEST=""; REPO=""; OUT=""; SPEC=""; DESC=""; VERSION=""
while [ $# -gt 0 ]; do
    case "$1" in
        --name) NAME="$2"; shift 2 ;;
        --manifest) MANIFEST="$2"; shift 2 ;;
        --repo) REPO="$2"; shift 2 ;;
        --out) OUT="$2"; shift 2 ;;
        --spec) SPEC="$2"; shift 2 ;;
        --desc) DESC="$2"; shift 2 ;;
        --version) VERSION="$2"; shift 2 ;;
        *) echo "不认识的参数：$1" >&2; exit 2 ;;
    esac
done
[ -n "$NAME" ] && [ -n "$MANIFEST" ] && [ -n "$REPO" ] && [ -n "$OUT" ] && [ -n "$SPEC" ] || {
    echo "用法：build-cli-packages.sh --name <包名> --manifest <清单> --repo <上游 owner/repo> --out <产物目录> --spec <断言文件> [--desc <描述>]" >&2
    exit 2
}
DESC="${DESC:-$NAME}"
OUT="$(cd "$(dirname "$OUT")" && pwd)/$(basename "$OUT")"
MANIFEST="$(cd "$(dirname "$MANIFEST")" && pwd)/$(basename "$MANIFEST")"
SPEC="$(cd "$(dirname "$SPEC")" && pwd)/$(basename "$SPEC")"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$OUT" "$WORK/assets"

BASE="https://github.com/${REPO}/releases/download/v${VERSION}"

echo "== $NAME $VERSION（上游：$REPO）"

# 1) 从清单里取资产（变体按生态挑：glibc 系要 gnu，apk 要 musl）
eval "$(python3 - "$MANIFEST" "$VERSION" <<'PYEOF'
import sys, yaml
m = yaml.safe_load(open(sys.argv[1]))
ver = sys.argv[2]
rel = next((r for r in m["releases"] if str(r["version"]).lstrip("v") == ver.lstrip("v")), None)
if rel is None:
    sys.exit("清单里没有这个版本：" + ver)

def variant(tree):
    parts = tree.split(".")
    return parts[2] if len(parts) > 2 else "any"

def pick(prefix, prefer):
    """在某个平台下按优先级挑一个变体。"""
    cands = [(variant(t), a) for t, a in rel["assets"].items()
             if ".".join(t.split(".")[:2]) == prefix]
    if not cands:
        return None
    for want in prefer:
        for v, a in cands:
            if v == want:
                return a
    return cands[0][1]

# 各生态 × 架构 ⇒ (资产, sha256)
plan = [
    ("DEB",  "amd64",  "linux.x64",  ["gnu", "any", "musl"]),
    ("DEB",  "arm64",  "linux.arm64", ["gnu", "any", "musl"]),
    ("RPM",  "x86_64", "linux.x64",  ["gnu", "any", "musl"]),
    ("RPM",  "aarch64","linux.arm64",["gnu", "any", "musl"]),
    ("APK",  "x86_64", "linux.x64",  ["musl", "gnu", "any"]),
    ("APK",  "aarch64","linux.arm64",["musl", "gnu", "any"]),
    ("PAC",  "x86_64", "linux.x64",  ["gnu", "any", "musl"]),
]
for eco, arch, prefix, prefer in plan:
    a = pick(prefix, prefer)
    if not a:
        continue
    key = f"{eco}_{arch}".upper()
    print(f"ASSET_{key}='{a['file']}'")
    print(f"SHA_{key}='{a['sha256']}'")
PYEOF
)"

if [ -z "$VERSION" ]; then
    VERSION="$(python3 - "$MANIFEST" <<'PYEOF'
import sys, yaml
print(yaml.safe_load(open(sys.argv[1]))["releases"][0]["version"])
PYEOF
)"
    BASE="https://github.com/${REPO}/releases/download/v${VERSION}"
fi

# 2) 取上游产物（核 sha256）
fetch() {
    name="$1"; sha="$2"
    dest="$WORK/assets/$name"
    [ -f "$dest" ] && return 0
    echo "-- fetch $name"
    for i in 1 2 3; do
        if curl -fsSL --http1.1 --retry 3 -o "$dest" "$BASE/$name"; then
            got="$(sha256sum "$dest" | cut -d' ' -f1)"
            [ "$got" = "$sha" ] || { echo "sha256 不符：$name" >&2; exit 1; }
            return 0
        fi
    done
    echo "下载失败：$name" >&2
    exit 1
}
for v in ASSET_DEB_AMD64 ASSET_DEB_ARM64 ASSET_RPM_X86_64 ASSET_RPM_AARCH64 \
         ASSET_APK_X86_64 ASSET_APK_AARCH64 ASSET_PAC_X86_64; do
    eval "n=\${$v:-}"; eval "s=\${SHA_${v#ASSET_}:-}"
    [ -n "$n" ] || continue
    fetch "$n" "$s"
done

# 3) 造包（每种格式在自己的容器里）
#    镜像用 mirror.gcr.io / quay.io —— Docker Hub 的匿名拉取有额度，
#    CI runner 的出口 IP 是共享的 ⇒ 常被限流。
DEB_IMG=mirror.gcr.io/library/debian:12
RPM_IMG=quay.io/fedora/fedora:41
APK_IMG=mirror.gcr.io/library/alpine:latest
PAC_IMG=quay.io/archlinux/archlinux:latest

# deb（需要 ar）
if [ -n "${ASSET_DEB_AMD64:-}" ]; then
docker run --rm --platform linux/amd64 \
    -v "$WORK:/w" -v "$OUT:/out" -v "$HERE:/tools:ro" \
    "$DEB_IMG" sh -c '
        apt-get update -qq >/dev/null 2>&1
        apt-get install -y -qq binutils xz-utils curl >/dev/null 2>&1
        sh /tools/build-cli-deb.sh '"$NAME"' '"$VERSION"' amd64 "file:///w/assets/'"$ASSET_DEB_AMD64"'" "'"$SHA_DEB_AMD64"'" /out "'"$DESC"'"
        chmod 644 /out/* 2>/dev/null || true
        sh /tools/build-cli-deb.sh '"$NAME"' '"$VERSION"' arm64 "file:///w/assets/'"$ASSET_DEB_ARM64"'" "'"$SHA_DEB_ARM64"'" /out "'"$DESC"'"
        chmod 644 /out/* 2>/dev/null || true
    '
fi

# rpm（需要 rpmbuild；aarch64 必须 arm64 容器 —— rpmbuild 不接受交叉）
if [ -n "${ASSET_RPM_X86_64:-}" ]; then
docker run --rm --platform linux/amd64 \
    -v "$WORK:/w" -v "$OUT:/out" -v "$HERE:/tools:ro" \
    "$RPM_IMG" sh -c '
        dnf install -y -q rpm-build curl >/dev/null 2>&1
        sh /tools/build-cli-rpm.sh '"$NAME"' '"$VERSION"' x86_64 "file:///w/assets/'"$ASSET_RPM_X86_64"'" "'"$SHA_RPM_X86_64"'" /out "'"$DESC"'"
        chmod 644 /out/* 2>/dev/null || true
    '
docker run --rm --platform linux/arm64 \
    -v "$WORK:/w" -v "$OUT:/out" -v "$HERE:/tools:ro" \
    "$RPM_IMG" sh -c '
        dnf install -y -q rpm-build curl >/dev/null 2>&1
        sh /tools/build-cli-rpm.sh '"$NAME"' '"$VERSION"' aarch64 "file:///w/assets/'"$ASSET_RPM_AARCH64"'" "'"$SHA_RPM_AARCH64"'" /out "'"$DESC"'"
        chmod 644 /out/* 2>/dev/null || true
    '
fi

# apk（需要 abuild；abuild 只构宿主架构 ⇒ aarch64 换 arm64 容器）
if [ -n "${ASSET_APK_X86_64:-}" ]; then
docker run --rm --platform linux/amd64 \
    -v "$WORK:/w" -v "$OUT:/out" -v "$HERE:/tools:ro" \
    "$APK_IMG" sh -c '
        apk add --no-cache abuild bash curl xz openssl build-base >/dev/null 2>&1
        export WORK=/tmp/abuild; mkdir -p "$WORK"
        sh /tools/build-apk.sh '"$NAME"' '"$VERSION"' x86_64 "file:///w/assets/'"$ASSET_APK_X86_64"'" "'"$SHA_APK_X86_64"'" /out
        chmod 644 /out/* 2>/dev/null || true
    '
docker run --rm --platform linux/arm64 \
    -v "$WORK:/w" -v "$OUT:/out" -v "$HERE:/tools:ro" \
    "$APK_IMG" sh -c '
        apk add --no-cache abuild bash curl xz openssl build-base >/dev/null 2>&1
        export WORK=/tmp/abuild; mkdir -p "$WORK"
        sh /tools/build-apk.sh '"$NAME"' '"$VERSION"' aarch64 "file:///w/assets/'"$ASSET_APK_AARCH64"'" "'"$SHA_APK_AARCH64"'" /out
        chmod 644 /out/* 2>/dev/null || true
    '
fi

# pacman（需要 repo-add）
if [ -n "${ASSET_PAC_X86_64:-}" ]; then
docker run --rm --platform linux/amd64 \
    -v "$WORK:/w" -v "$OUT:/out" -v "$HERE:/tools:ro" \
    "$PAC_IMG" sh -c '
        export WORK=/tmp/pacwork; mkdir -p "$WORK"
        sh /tools/build-pkg.sh '"$NAME"' '"$VERSION"' x86_64 "file:///w/assets/'"$ASSET_PAC_X86_64"'" "'"$SHA_PAC_X86_64"'" /out '"$NAME"'
        chmod 644 /out/* 2>/dev/null || true
    '
fi

# conda（封装上游二进制；纯 python 就够）
python3 "$HERE/build_conda.py" "$MANIFEST" --out-dir "$OUT/channel" \
    --base-url "$BASE" --asset-dir "$WORK/assets"

# conda 的资产名要带 subdir 前缀（release 里同名资产会互相覆盖）
for f in "$OUT"/channel/*/*.conda; do
    [ -e "$f" ] || continue
    sub="$(basename "$(dirname "$f")")"
    mv "$f" "$OUT/$sub-$(basename "$f")"
    rmdir "$OUT/channel/$sub" 2>/dev/null || true
done

# 3.5) 产物权限：容器里造出来的文件是 600 且属主是 root
#      ⇒ runner 上的普通用户读不了（apk/conda 那几条腿就是这么挂的）
chmod 644 "$OUT"/* 2>/dev/null || true

# 4) 自测（装上、跑起来、断言输出）—— 不过就不算造好
sh "$HERE/e2e/packages.sh" \
    --pkg "$NAME" --version "$VERSION" --out "$OUT" --spec "$SPEC"

# 5) 写一份「造了什么」
python3 "$HERE/make_artifacts.py" \
    --name "$NAME" --version "$VERSION" \
    --repo "${FACTORY_REPO:-x-cmd-pkgbuild/$NAME}" \
    --out-dir "$OUT"

echo
echo "产物："
ls -l "$OUT" | grep -v '^total'
