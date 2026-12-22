#!/bin/sh
# 编 zhhz 的**全套产物**（按矩阵）：
#   core/    能力实现（薄壳）：C（薄壳走 zhhz 的 C ABI）
#   lib/     上游那份库（zhhz 的 cdylib）
#   lib.*/   **每个宿主一份入口**（bash / zsh / sqlite / duckdb / python / node / lua）
#   bin/     上游自己的 CLI（zhhz）
#
# **在 ruzi 镜像里编**（Rust 1.100.1 · zig 0.17.1 · cargo-zigbuild）——
# 一台 Linux 编出所有平台。
#
# **宿主入口不手写**：胶水由 $XPKG/tools/gen_glue.py 按 capability.json 生成；
# 宿主那一层是模板（$XPKG/shim/runtime/host_*.c），换能力时一个字都不用改。
#
# 用法：
#   build.sh <rust 三元组> <zig 目标> [名字]
#   例：build.sh aarch64-apple-darwin aarch64-macos zhhz
set -eu

HERE="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
XPKG_VERSION="${XPKG_VERSION:-1.0.0-dev}"
VDIR="$HERE/$XPKG_VERSION"
TARGET="${1:?usage: build.sh <rust triple> <zig target> [name]}"
ZIGTARGET="${2:?usage: build.sh <rust triple> <zig target> [name]}"
NAME="${3:-zhhz}"

# —— 共享件（xpkg）：ABI 头 / 通用 runtime / 宿主入口模板 ——
XPKG="${XPKG:-$HOME/.x-repo/github.com/x-cmd-pkgbuild/xpkg}"
[ -d "$XPKG" ] || { echo "缺 x-cmd-pkgbuild/xpkg（$XPKG）—— clone 到那儿，或设 XPKG"; exit 1; }

# —— 共享构建库（goruzi）：镜像 / epoch / 缓存卷 ——
GORUZI="${GORUZI:-$HOME/.x-repo/github.com/goruzi/build}"
[ -d "$GORUZI" ] || { echo "缺 goruzi/build（$GORUZI）—— clone 到那儿，或设 GORUZI"; exit 1; }
# shellcheck source=/dev/null
. "$GORUZI/lib/common.sh"
IMAGE="$GORUZI_IMAGE"
SOURCE_DATE_EPOCH="$GORUZI_EPOCH"
PROJECT="${RUZI_PROJECT:-$HERE}"
DOCKER_PLATFORM="$(goruzi_docker_platform)"

# core 的名字（cargo 的规矩：unix 带 lib 前缀，Windows 不带）
CORENAME=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["core"]["name"])' "$VDIR/capability.json")
case "$ZIGTARGET" in
    *darwin*|*macos*) CORE_FILE="lib$CORENAME.dylib"; CEXT=".dylib"; UPLIB="libzhhz.dylib"; CLI="zhhz"; CLI_EXT="" ;;
    *windows*)       CORE_FILE="$CORENAME.dll";     CEXT=".dll";  UPLIB="zhhz.dll";    CLI="zhhz.exe"; CLI_EXT=".exe" ;;
    *)               CORE_FILE="lib$CORENAME.so";   CEXT=".so";   UPLIB="libzhhz.so";  CLI="zhhz"; CLI_EXT="" ;;
esac
PKGVER=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["version"])' "$VDIR/capability.json")
NODE_VER="${NODE_VER:-v22.24.0}"

# duckdb 的元数据尾要写平台串（2.0 硬匹配）
DUCK_VER="${DUCK_VER:-v1.5.6}"
case "$ZIGTARGET" in
    aarch64-linux-gnu)  DUCK_PLATFORM="linux_arm64" ;;
    x86_64-linux-gnu)   DUCK_PLATFORM="linux_amd64" ;;
    aarch64-macos)      DUCK_PLATFORM="osx_arm64" ;;
    x86_64-macos)       DUCK_PLATFORM="osx_amd64" ;;
    x86_64-windows-gnu) DUCK_PLATFORM="windows_amd64" ;;
    *)                  DUCK_PLATFORM="" ;;
esac

# —— 容器内的路径（源码挂在 /src，共享件挂在 /xpkg）——
SQLITE_INC="/src/deps/sqlite-amalgamation-3490200"
DUCKDB_INC="/src/deps"

# macOS 的 dylib 允许未定义符号（zsh 那两个弱符号）⇒ 要 dynamic_lookup
UNDEF=""
case "$ZIGTARGET" in *darwin*|*macos*) UNDEF="-undefined dynamic_lookup" ;; esac

# Linux 上 dladdr/dlopen 在 libdl 里（glibc 2.34 之前）⇒ 显式链上
DLFLAGS=""
case "$ZIGTARGET" in *linux*) DLFLAGS="-ldl" ;; esac

# —— 构建时给 runtime 的两个名字（避免运行时猜）——
#   upstream：上游那份库的文件名（各平台不同：libzhhz.so / libzhhz.dylib / zhhz.dll）
#   core：我们那份能力实现的文件名（libx_zhhz.so / …dylib / x_zhhz.dll）
mkdir -p "$VDIR/out"
printf '#define XPKG_UPSTREAM_LIB_NAME "%s"\n' "$UPLIB" > "$VDIR/out/xpkg_upstream.h"
printf '#define XPKG_CORE_FILE_NAME "%s"\n' "$CORE_FILE" > "$VDIR/out/xpkg_core.h"

# —— 容器里跑的脚本（宿主写好再挂进去 ⇒ 没有引号地狱）——
cat > "$VDIR/out/build-container.sh" <<'CONTAINER_EOF'
#!/bin/sh
set -eu
cd /src

UNDEF=""
case "$ZIGTARGET" in *darwin*|*macos*) UNDEF="-undefined dynamic_lookup" ;; esac
DLFLAGS=""
case "$ZIGTARGET" in *linux*) DLFLAGS="-ldl" ;; esac

# —— 上游那份库（zhhz 的 cdylib）——
#
# **profile 用 release-capi**：`panic = "unwind"` —— release 是 panic=abort，
# 而 FFI 边界上 Rust 一 panic 就是 **abort 整个宿主进程**（sqlite/python/bash 一起死）。
# 零改动上游：只是多了一个 profile（见 sourcecode/Cargo.toml）。
rustup target add "$TARGET" >/dev/null 2>&1 || true
( cd "$XPKG_VERSION/sourcecode" && \
  RUSTFLAGS="--remap-path-prefix=/src/$XPKG_VERSION=/xpkg" \
  cargo zigbuild --profile release-capi --target "$TARGET" )
cp "/src/$XPKG_VERSION/sourcecode/target/$TARGET/release-capi/$UPSTREAM_LIB" "/src/$XPKG_VERSION/out/upstream$CEXT"

# —— CLI（上游自己的）——
( cd "$XPKG_VERSION/sourcecode" && \
  RUSTFLAGS="--remap-path-prefix=/src/$XPKG_VERSION=/xpkg" \
  cargo zigbuild --release --target "$TARGET" --bin zhhz )
cp "/src/$XPKG_VERSION/sourcecode/target/$TARGET/release/zhhz$CLI_EXT" "/src/$XPKG_VERSION/out/cli"

# —— core（能力实现：C 薄壳）——
zig cc -shared -fPIC -Os -target "$ZIGTARGET" $UNDEF $DLFLAGS \
    -I /xpkg/shim -o "/src/$XPKG_VERSION/out/core$CEXT" /src/$XPKG_VERSION/core/c/src/core.c

# —— node 的头文件（只要头）——
if [ -n "$NODE_VER" ]; then
    curl -sSL -o /tmp/node-headers.tar.gz \
        "https://nodejs.org/dist/$NODE_VER/node-$NODE_VER-headers.tar.gz" || true
    mkdir -p /tmp/nodehdr
    tar xzf /tmp/node-headers.tar.gz -C /tmp/nodehdr --strip-components=1 2>/dev/null || true
fi

# —— **每个宿主一份入口** ——
# 文件名 = 基准名（defs 里的 XPKG_FILE_<HOST>）+ 平台后缀
HOSTS="shell sqlite duckdb python node lua"
for h in $HOSTS; do
    case "$h" in
        # shell 那份是 bash + zsh 合出来的 ⇒ 文件名基准取 defs 里的 BASH
        shell) key="BASH"; src="$NAME.bash.c" ;;
        *)     key=$(printf '%s' "$h" | tr 'a-z' 'A-Z'); src="$NAME.$h.c" ;;
    esac
    base=$(grep -m1 "define XPKG_FILE_$key " "/src/$XPKG_VERSION/glue/$NAME"_defs.h | tr -d '"' | awk '{print $NF}')
    [ -n "$base" ] || { echo "no XPKG_FILE_$key in defs"; exit 1; }

    # Windows 上不编 lua —— 未定义符号过不了 PE 链接
    case "$ZIGTARGET:$h" in
        *windows*:lua)
            echo "   跳过 ${h}（Windows：未定义符号过不了 PE 链接）"; continue ;;
    esac

    case "$h" in
        node)   ext=".node" ;;
        duckdb) ext=".duckdb_extension" ;;
        python)
            case "$ZIGTARGET" in
                *windows*) ext=".pyd" ;;
                *)         base="$base.abi3"; ext=".so" ;;
            esac ;;
        sqlite)
            case "$ZIGTARGET" in
                *darwin*|*macos*) ext=".dylib" ;;
                *windows*)       ext=".dll" ;;
                *)               ext=".so" ;;
            esac ;;
        shell)
            case "$ZIGTARGET" in *windows*) ext=".dll" ;; *) ext=".so" ;; esac ;;
        *)  ext=".so" ;;   # lua
    esac

    outdir="/src/$XPKG_VERSION/out/lib.$h"
    mkdir -p "$outdir"

    incs="-I /xpkg/shim -I /src/$XPKG_VERSION/glue -I /src/$XPKG_VERSION/out"
    defs=""
    case "$h" in
        sqlite) incs="$incs -I $SQLITE_INC" ;;
        duckdb) incs="$incs -I $DUCKDB_INC" ;;
        node)   incs="$incs -I /tmp/nodehdr/include/node" ;;
    esac
    case "$h" in
        # shell：unix 上两段都编（bash + zsh）；Windows 上 zsh 编不出来 ⇒ 只留 bash 段
        shell)
            case "$ZIGTARGET" in *windows*) defs="-DNO_ZSH" ;; *) defs="" ;; esac ;;
        node) defs="-DNAPI_VERSION=8" ;;
    esac

    echo "   编 $h → $outdir/$base$ext"
    # shellcheck disable=SC2086
    zig cc -shared -fPIC -Os -target "$ZIGTARGET" $UNDEF $DLFLAGS $defs \
        $incs -o "$outdir/$base$ext" \
        "/src/$XPKG_VERSION/glue/$src" /xpkg/shim/runtime/xpkg_runtime.c
done

# —— duckdb 的 512 字节元数据尾 ——
DUCK_BASE=$(grep -m1 "define XPKG_FILE_DUCKDB " "/src/$XPKG_VERSION/glue/$NAME"_defs.h | tr -d '"' | awk '{print $NF}')
if [ -n "$DUCK_PLATFORM" ] && [ -f "/src/$XPKG_VERSION/out/lib.duckdb/$DUCK_BASE.duckdb_extension" ]; then
    sh /xpkg/tools/add_meta.sh "/src/$XPKG_VERSION/out/lib.duckdb/$DUCK_BASE.duckdb_extension" \
        "$DUCK_PLATFORM" "$DUCK_VER" "$PKGVER" C_STRUCT
fi

# 工具链版本（清单里写上 —— 可复现 build 的一部分）
{
    echo "rustc=$(rustc --version 2>/dev/null | head -1)"
    echo "zig=$(zig version 2>/dev/null)"
    echo "cargo=$(cargo --version 2>/dev/null)"
    echo "node_headers=$NODE_VER"
} > /src/$XPKG_VERSION/out/toolchain.txt

find /src/$XPKG_VERSION/out -type f | sort
CONTAINER_EOF

docker run --rm --platform "$DOCKER_PLATFORM" \
    -v "${PROJECT}:/src" -w /src \
    -v "${XPKG}:/xpkg:ro" \
    -v "$GORUZI_CARGO_VOLUME":/cargo -e CARGO_HOME=/cargo \
    -e TARGET="$TARGET" -e ZIGTARGET="$ZIGTARGET" -e NAME="$NAME" \
    -e SQLITE_INC="$SQLITE_INC" -e DUCKDB_INC="$DUCKDB_INC" \
    -e UPSTREAM_LIB="$UPLIB" -e CEXT="$CEXT" -e CLI_EXT="$CLI_EXT" -e DUCK_PLATFORM="$DUCK_PLATFORM" -e DUCK_VER="$DUCK_VER" \
    -e PKGVER="$PKGVER" -e XPKG_VERSION="$XPKG_VERSION" -e CORE_FILE="$CORE_FILE" -e CORENAME="$CORENAME" \
    -e RUSTUP_TOOLCHAIN=1.100.1 \
    -e NODE_VER="$NODE_VER" -e SOURCE_DATE_EPOCH="$SOURCE_DATE_EPOCH" \
    "$IMAGE" sh /src/$XPKG_VERSION/out/build-container.sh
