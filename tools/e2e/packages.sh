#!/bin/sh
# 通用测试台：把刚造出来的包，在**干净容器**里装上、跑起来、断言输出。
#
# 这是工厂自测（造完立刻测，不碰线上）；生态仓的 e2e 是另一件事
# （从 x-cmd.com 装、验签、跑对）。两层都要有。
#
# 用法：
#   packages.sh --pkg spinip --version 0.5.0 \
#               --out cli/out --spec cli/test-spec.txt
#
#   --only deb,rpm   只跑这几个生态
#   --arch amd64     只跑这个架构（默认：产物里有几个跑几个）
#   --jobs 3         同时跑几个容器（默认 3）
#
# 断言 spec（每行一条，命令与期望输出用 TAB 分隔；期望留空 = 只要成功）：
#   spinip --version<TAB>spinip 0.5.0
set -eu

HERE="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"

PKG=""; VERSION=""; OUT=""; SPEC=""; ONLY=""; ARCH=""; JOBS=3
while [ $# -gt 0 ]; do
    case "$1" in
        --pkg) PKG="$2"; shift 2 ;;
        --version) VERSION="$2"; shift 2 ;;
        --out) OUT="$2"; shift 2 ;;
        --spec) SPEC="$2"; shift 2 ;;
        --only) ONLY="$2"; shift 2 ;;
        --arch) ARCH="$2"; shift 2 ;;
        --jobs) JOBS="$2"; shift 2 ;;
        *) echo "不认识的参数：$1" >&2; exit 2 ;;
    esac
done
[ -n "$PKG" ] && [ -n "$VERSION" ] && [ -n "$OUT" ] && [ -n "$SPEC" ] || {
    echo "用法：packages.sh --pkg <名> --version <版本> --out <产物目录> --spec <断言文件>" >&2
    exit 2
}
OUT="$(cd "$OUT" && pwd)"
SPEC="$(cd "$(dirname "$SPEC")" && pwd)/$(basename "$SPEC")"
[ -f "$SPEC" ] || { echo "找不到 spec：$SPEC" >&2; exit 2; }

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/logs"

# spec 里的 {{PKG}} / {{VERSION}} 换成真值 ⇒ 升版本不用改 spec
sed -e "s/{{PKG}}/$PKG/g" -e "s/{{VERSION}}/$VERSION/g" "$SPEC" > "$WORK/spec.txt"

echo "== 测 $PKG ${VERSION}（产物：${OUT}）"

# 一个测试单元：生态 + 该生态的架构 token
run_one() {
    eco="$1"; token="$2"; pattern="$3"; platform="$4"

    stage="$WORK/$eco-$token"
    rm -rf "$stage"; mkdir -p "$stage"
    found=0
    for f in $OUT/$pattern; do
        [ -e "$f" ] || continue
        cp "$f" "$stage/"; found=1
    done
    if [ "$found" -eq 0 ]; then
        echo "  $eco/$token：没有产物（$pattern）—— 跳过"
        return 0
    fi

    # 镜像源：Docker Hub 的匿名拉取有额度（GitHub runner 的出口 IP 是共享的
    # ⇒ 常常 toomanyrequests）⇒ 优先用不限流的源，逐个回退
    case "$eco" in
        deb)    images="mirror.gcr.io/library/debian:12 public.ecr.aws/docker/library/debian:12" ;;
        rpm)    images="quay.io/fedora/fedora:41" ;;
        apk)    images="mirror.gcr.io/library/alpine:latest public.ecr.aws/docker/library/alpine:latest" ;;
        pacman) images="quay.io/archlinux/archlinux:latest" ;;
        conda)  images="mirror.gcr.io/library/debian:12 public.ecr.aws/docker/library/debian:12" ;;
    esac

    image=""
    for img in $images; do
        for i in 1 2 3; do
            if docker pull --platform "$platform" "$img" >/dev/null 2>&1; then image="$img"; break; fi
            sleep $((i * 5))
        done
        [ -n "$image" ] && break
        echo "  ! 拉不到 $img，换下一个源" >&2
    done
    [ -n "$image" ] || { echo "  ! 所有镜像源都拉不动：$images" >&2; return 1; }

    echo "== $eco ($token) → $image [$platform]"
    docker run --rm --platform "$platform" \
        -e ART_DIR=/artifacts -e PKG="$PKG" -e ARCH="$token" \
        -e SPEC=/spec.txt -e RUNNER=/runner \
        -v "$stage:/artifacts:ro" -v "$WORK/spec.txt:/spec.txt:ro" -v "$HERE:/runner:ro" \
        "$image" sh "/runner/$eco.sh"
}

# 任务表：生态 架构token 资产通配 容器平台
cat > "$WORK/tasks.txt" <<'EOF'
deb amd64 *_amd64.deb linux/amd64
deb arm64 *_arm64.deb linux/arm64
rpm x86_64 *.x86_64.rpm linux/amd64
rpm aarch64 *.aarch64.rpm linux/arm64
apk x86_64 *-x86_64.apk linux/amd64
apk aarch64 *-aarch64.apk linux/arm64
pacman x86_64 *-x86_64.pkg.tar.zst linux/amd64
conda linux-64 linux-64-*.conda linux/amd64
conda linux-aarch64 linux-aarch64-*.conda linux/arm64
EOF

# 挑出要跑的
PICK="$WORK/picked.txt"; : > "$PICK"
while read -r eco token pattern platform; do
    [ -n "$eco" ] || continue
    if [ -n "$ONLY" ]; then
        case ",$ONLY," in *",$eco,"*) ;; *) continue ;; esac
    fi
    if [ -n "$ARCH" ] && [ "$ARCH" != "$token" ]; then continue; fi
    echo "$eco $token $pattern $platform" >> "$PICK"
done < "$WORK/tasks.txt"

# 并发跑（每个任务一个容器）
running=0
pids=""
while read -r eco token pattern platform; do
    [ -n "$eco" ] || continue
    name="$eco-$token"
    ( run_one "$eco" "$token" "$pattern" "$platform" > "$WORK/logs/$name.log" 2>&1
      echo $? > "$WORK/logs/$name.status" ) &
    pids="$pids $!"
    running=$((running + 1))
    if [ "$running" -ge "$JOBS" ]; then
        for p in $pids; do wait "$p" || true; done
        pids=""; running=0
    fi
done < "$PICK"
for p in $pids; do wait "$p" || true; done

# 汇总：按任务表顺序打印每个日志
failed=""
while read -r eco token pattern platform; do
    [ -n "$eco" ] || continue
    name="$eco-$token"
    echo
    echo "──────── $name"
    if [ -f "$WORK/logs/$name.log" ]; then
        cat "$WORK/logs/$name.log"
    else
        echo "（没有日志）"
    fi
    st=$(cat "$WORK/logs/$name.status" 2>/dev/null || echo 1)
    if [ "$st" != "0" ]; then
        failed="$failed $name"
    fi
done < "$PICK"

echo
if [ -n "$failed" ]; then
    echo "没过：$failed" >&2
    exit 1
fi
echo "全过：装上了、跑起来了、输出对。"
