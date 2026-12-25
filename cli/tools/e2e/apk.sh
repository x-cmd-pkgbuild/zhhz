#!/bin/sh
# apk 的装-跑-断言（容器内跑，alpine:latest，apk-tools 3.x）。
#
# v3 索引（apk mkndx）才能把包指向任意 URL ⇒ 索引带 URL，包不进索引目录。
# 索引签名（adbsign）⇒ 客户端不需要 --allow-untrusted。
set -e

apk add --no-cache curl ca-certificates openssl python3 >/dev/null

work=/work
rm -rf "$work"; mkdir -p "$work"
cd "$work"

# 1. 一次性 RSA 测试钥匙（apk 的签名不是 GPG 格式）
openssl genrsa -out /tmp/key.rsa 2048 2>/dev/null
openssl rsa -in /tmp/key.rsa -pubout -out /etc/apk/keys/x-cmd-test.rsa.pub 2>/dev/null

# 2. 包按架构分目录；索引里的 URL 是 <arch>/<name>-<version>.apk
apkver=$(ls "$ART_DIR"/*.apk | head -1 | sed -E 's/.*-([0-9]+\.[0-9]+\.[0-9]+)-r0.*/\1/')
arch=$(apk --print-arch)
mkdir -p "$arch"
for f in "$ART_DIR"/*.apk; do
    base=$(basename "$f")
    case "$base" in
        *-$arch.apk) cp "$f" "$arch/$PKG-$apkver-r0.apk" ;;
        *-r0.apk)   cp "$f" "$arch/$PKG-$apkver-r0.apk" ;;
    esac
done

# 3. v3 索引 + 签名
apk mkndx --allow-untrusted \
    --pkgname-spec "http://127.0.0.1:8000/$arch/\${name}-\${version}.apk" \
    -o "$arch/APKINDEX.tar.gz" "$arch"/*.apk
apk adbsign --allow-untrusted --sign-key /tmp/key.rsa "$arch/APKINDEX.tar.gz"

# 4. 起本地 http
(python3 -m http.server 8000 >/tmp/http.log 2>&1 &)
# 等本地服务真的起来了（qemu 下可能慢；不等 ⇒ 客户端读到空索引）
for i in $(seq 1 60); do
    if curl -fsS -o /dev/null "http://127.0.0.1:8000/x86_64/APKINDEX.tar.gz"; then break; fi
    sleep 1
done


# 5. 客户端：索引已签名 ⇒ 不加 --allow-untrusted
echo "http://127.0.0.1:8000/" > /etc/apk/repositories
apk update
apk add "$PKG"

# 6. 断言
. "$RUNNER/assert.sh"
run_asserts "$SPEC"
