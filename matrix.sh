#!/bin/sh
# 按矩阵编 zhhz 的全套产物，并按**角色**落盘。
#
# 产物布局（2026-12-21 定案：各宿主独立目录、独立处理）：
#   bin/            上游 CLI（zhhz）
#   lib/            实现层：我们的能力实现（core）+ 上游那份库（zhhz 的 cdylib）
#   include/        头文件（我们的 xpkg ABI）
#   lib.<宿主>/     每宿主一份入口（文件名按该宿主的规矩，见 build.sh 的表）
#
# 矩阵：macos arm64/x64 · linux arm64/x64 · windows x64
# —— 全在 ruzi 容器里编，一台 Linux 搞定，不用 mac runner。
set -eu

HERE="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
cd "$HERE"

# **版本目录**（版本平铺）：sourcecode / capability.json / core / test 在里面；
# build.sh / matrix.sh / deps 与版本无关 ⇒ 在仓根。
XPKG_VERSION="${XPKG_VERSION:-1.0.0-dev}"
VDIR="$HERE/$XPKG_VERSION"

# —— 共享件（xpkg）：ABI 头 / runtime / 宿主模板 / 胶水生成器 ——
XPKG="${XPKG:-$HOME/.x-repo/github.com/x-cmd-pkgbuild/xpkg}"
[ -d "$XPKG" ] || { echo "缺 x-cmd-pkgbuild/xpkg（$XPKG）—— clone 到那儿，或设 XPKG"; exit 1; }

# —— 共享构建库（goruzi）：镜像 / epoch / 矩阵 / 打包 / 清单 ——
GORUZI="${GORUZI:-$HOME/.x-repo/github.com/goruzi/build}"
[ -d "$GORUZI" ] || { echo "缺 goruzi/build（$GORUZI）—— clone 到那儿，或设 GORUZI"; exit 1; }
# shellcheck source=/dev/null
. "$GORUZI/lib/common.sh"
# shellcheck source=/dev/null
. "$GORUZI/lib/package.sh"
IMAGE="$GORUZI_IMAGE"
SOURCE_DATE_EPOCH="$GORUZI_EPOCH"
DOCKER_PLATFORM="$(goruzi_docker_platform)"

# —— 胶水：**宿主入口是模板**，按能力描述生成（换能力时宿主那层不用改）——
python3 "$XPKG/tools/gen_glue.py" "$VDIR/capability.json" "$VDIR/glue"

CAPNAME=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["name"])' "$VDIR/capability.json")
CORENAME=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["core"]["name"])' "$VDIR/capability.json")

goruzi_default_matrix | while IFS='|' read -r RT ZT NAME OS ARCH BUILD; do
    [ -n "$RT" ] || continue
    # **只编某几个 tree**（CI 用）
    if [ -n "${XPKG_TREES:-}" ]; then
        case " $XPKG_TREES " in
            *" $NAME "*) ;;
            *) continue ;;
        esac
    fi
    echo "==> $NAME ($RT)"

    case "$ZT" in
        *darwin*|*macos*) CORE="lib$CORENAME.dylib"; CEXT=".dylib"; UPLIB="libzhhz.dylib"; CLI="zhhz" ;;
        *windows*)       CORE="$CORENAME.dll";      CEXT=".dll";  UPLIB="zhhz.dll";    CLI="zhhz.exe" ;;
        *)               CORE="lib$CORENAME.so";    CEXT=".so";   UPLIB="libzhhz.so";  CLI="zhhz" ;;
    esac

    sh "$HERE/build.sh" "$RT" "$ZT" zhhz >/dev/null 2>&1 || {
        echo "   ✗ 编不过"; exit 1; }

    D="$VDIR/dist/$NAME"
    rm -rf "$D"
    mkdir -p "$D/bin" "$D/lib" "$D/include"

    # 上游 CLI（bin/）
    cp "$VDIR/out/cli" "$D/bin/$CLI" 2>/dev/null || true

    # 实现层：上游那份库（社区的代码）+ 我们的能力实现（core）
    cp "$VDIR/out/upstream$CEXT" "$D/lib/$UPLIB" 2>/dev/null || true
    cp "$VDIR/out/core$CEXT" "$D/lib/$CORE" 2>/dev/null || true

    # 头文件：我们的 xpkg ABI
    cp "$XPKG/shim/xpkg_core.h" "$D/include/xpkg.h"

    # 每宿主一份入口（各自目录；文件名由 build.sh 按宿主与平台定）
    for h in shell sqlite duckdb python node lua; do
        [ -d "$VDIR/out/lib.$h" ] || continue
        mkdir -p "$D/lib.$h"
        for f in "$VDIR/out/lib.$h"/*; do
            # Windows 会顺带产出 .pdb（调试符号）与 .lib（导入库）—— 不进包
            case "$f" in *.pdb|*.lib|*.exp) continue ;; esac
            [ -f "$f" ] && cp "$f" "$D/lib.$h/"
        done
    done

    # —— macOS：shell 那份**再放一个名字** ——
    # zsh 找模块的后缀是编译期定死的（DL_EXT）：系统的要 .so，brew 的要 .bundle
    # ⇒ 两个名字都放（硬链 ⇒ 磁盘一份、tar 一份）
    case "$NAME" in
        darwin.*)
            if [ -f "$D/lib.shell/zhhz.so" ]; then
                ln -f "$D/lib.shell/zhhz.so" "$D/lib.shell/zhhz.bundle"
            fi ;;
    esac

    # 包里的说明（跟产物一起发）
    cp "$HERE/README.md" "$D/README.md"

    # 打包：每个平台一个 tar.xz（名字 = tree 名）—— **确定性**（共享库做）
    goruzi_package "$VDIR/dist" "$NAME"

    echo "--- $NAME"
    find "$D" -type f | sed "s|$D/||" | sort
done

# —— 清单（照 x-cmd pkg 那套格式 + xpkg 的字段）——
python3 "$GORUZI/tools/gen_manifest.py" \
    --spec "$VDIR/capability.json" --dist-root "$VDIR/dist" \
    --platform darwin.arm64.0:darwin:arm64:0 \
    --platform darwin.x64.0:darwin:x64:0 \
    --platform linux.arm64.0:linux:arm64:0 \
    --platform linux.x64.0:linux:x64:0 \
    --platform win.x64.0:win:x64:0 \
    --toolchain "$VDIR/out/toolchain.txt" --out-meta "$VDIR/meta.tt.json" \
    --out-version "$VDIR/version.tt.json"
