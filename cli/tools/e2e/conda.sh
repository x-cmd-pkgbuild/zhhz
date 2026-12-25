#!/bin/sh
# conda 的装-跑-断言（容器内跑，debian:12 + pixi）。
#
# conda 频道的规矩：索引与包**必须相邻**（pixi 读 repodata.json.zst，
# 包在别的 URL 它不去取）⇒ 这里本地起一个 http 频道。
# conda 客户端不验 metadata 签名（TTDY 信任模型）⇒ 这个生态没有"验签"这回事。
set -e
export DEBIAN_FRONTEND=noninteractive

# 源偶尔连不上 ⇒ 换镜像试
ok=0
for m in "" http://mirrors.aliyun.com/debian http://mirror.rackspace.com/debian; do
    if [ -n "$m" ]; then
        printf 'deb %s bookworm main\n' "$m" > /etc/apt/sources.list
        rm -f /etc/apt/sources.list.d/debian.sources
    fi
    if apt-get -qq update -o Acquire::Retries=3 -o Acquire::http::Timeout=30 >/dev/null 2>&1; then
        ok=1; break
    fi
done
[ "$ok" = 1 ] || { echo "所有 Debian 源都连不上" >&2; exit 1; }
apt-get install -y -qq -o Acquire::Retries=5 curl ca-certificates python3 python3-pip >/dev/null
pip3 install -q --break-system-packages zstandard >/dev/null 2>&1 || true

# 客户端：pixi（conda / mamba / micromamba 与它同一套频道协议）
#
# **架构要对**：容器是 arm64（qemu）但下了 x86_64 的 pixi ⇒ pixi 以为自己在
# linux-64 ⇒ 只看 linux-64 那个 subdir ⇒ "No candidates were found"
case "$(uname -m)" in
    aarch64) PIXI_ARCH=aarch64 ;;
    *)       PIXI_ARCH=x86_64 ;;
esac
cd /tmp
curl -fsSL -o pixi.tar.gz \
    "https://github.com/prefix-dev/pixi/releases/latest/download/pixi-${PIXI_ARCH}-unknown-linux-musl.tar.gz"
tar xzf pixi.tar.gz
install -m 0755 pixi /usr/local/bin/pixi

work=/work
rm -rf "$work"; mkdir -p "$work/channel/linux-64"
cd "$work"

# 1. 包进频道（频道里的文件名是 <名>-<版本>-<build>.conda，不带 subdir 前缀）
#    subdir 名里带横杠（osx-arm64）⇒ 按已知列表匹配前缀，别按第一个横杠切
for sub in linux-64 linux-aarch64 osx-64 osx-arm64 win-64 win-arm64 noarch; do
    for f in "$ART_DIR"/"$sub"-*.conda; do
        [ -e "$f" ] || continue
        base=$(basename "$f")
        name=${base#"$sub"-}
        mkdir -p "channel/$sub"
        cp "$f" "channel/$sub/$name"
    done
done
# pixi 要 noarch 这个 subdir 存在（哪怕是空的）
mkdir -p channel/noarch

# 2. 生成索引（repodata.json + .zst）
python3 "$RUNNER/gen_repodata.py" --channel channel

# 3. 起本地 http
(cd channel && python3 -m http.server 8000 >/tmp/http.log 2>&1 &)
# 等本地服务真的起来了（qemu 下可能慢；不等 ⇒ 客户端读到空索引）
for i in $(seq 1 60); do
    if curl -fsS -o /dev/null "http://127.0.0.1:8000/linux-64/repodata.json"; then break; fi
    sleep 1
done

# 4. 客户端
pixi global install -c http://127.0.0.1:8000/ "$PKG"
export PATH="$HOME/.pixi/bin:$PATH"

# 5. 断言
. "$RUNNER/assert.sh"
run_asserts "$SPEC"
