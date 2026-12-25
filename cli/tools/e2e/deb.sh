#!/bin/sh
# deb 的装-跑-断言（容器内跑，debian:12）。
#
# 环境变量（容器内）：
#   ART_DIR   产物目录（只读挂载）
#   PKG       包名
#   ARCH     目标架构（amd64 / arm64）
#   SPEC     断言 spec 文件
#   RUNNER   本目录（assert.sh 在这）
set -e
export DEBIAN_FRONTEND=noninteractive

# 源偶尔连不上（CI 与本地都会遇到）⇒ 加重试 + 换镜像
apt_update() {
    for m in "" http://mirrors.aliyun.com/debian http://mirror.rackspace.com/debian; do
        if [ -n "$m" ]; then
            printf 'deb %s bookworm main\n' "$m" > /etc/apt/sources.list
            rm -f /etc/apt/sources.list.d/debian.sources
        fi
        if apt-get -qq update -o Acquire::Retries=3 -o Acquire::http::Timeout=30 >/dev/null 2>&1; then
            return 0
        fi
    done
    echo "所有 Debian 源都连不上" >&2
    return 1
}
apt_update
apt-get install -y -qq -o Acquire::Retries=5 apt-utils gnupg curl ca-certificates python3 >/dev/null

work=/work
rm -rf "$work"; mkdir -p "$work"
cd "$work"

# 1. 摆成 apt 认识的 pool 结构
letter=$(printf '%s' "$PKG" | cut -c1)
mkdir -p "pool/main/$letter/$PKG"
cp "$ART_DIR"/*.deb "pool/main/$letter/$PKG/"

# 2. 建索引（apt-ftparchive 要相对路径跑，Filename 才相对仓根）
apt-ftparchive packages "pool/main" > /tmp/all-Packages
mkdir -p "dists/stable/main/binary-$ARCH"
awk -v want="$ARCH" '
    BEGIN { RS = ""; FS = "\n" }
    {
        for (i = 1; i <= NF; i++) {
            if ($i ~ /^Architecture: /) {
                split($i, x, " ")
                if (x[2] == want || x[2] == "all") { print $0 "\n"; break }
            }
        }
    }' /tmp/all-Packages > "dists/stable/main/binary-$ARCH/Packages"
gzip -9 -kf "dists/stable/main/binary-$ARCH/Packages"
apt-ftparchive \
    -o APT::FTPArchive::Release::Origin=x-cmd \
    -o APT::FTPArchive::Release::Label=x-cmd \
    -o APT::FTPArchive::Release::Suite=stable \
    -o APT::FTPArchive::Release::Codename=stable \
    -o APT::FTPArchive::Release::Components=main \
    -o APT::FTPArchive::Release::Architectures="$ARCH,all" \
    release dists/stable > dists/stable/Release

# 3. 签索引（一次性测试钥匙，容器一扔就没了）
export GNUPGHOME=/tmp/gpg
mkdir -p "$GNUPGHOME"; chmod 700 "$GNUPGHOME"
gpg --batch --yes --passphrase "" --quick-generate-key \
    "x-cmd test <test@x-cmd.com>" rsa2048 sign never >/dev/null 2>&1
FPR=$(gpg --batch --list-secret-keys --with-colons | awk -F: '/^fpr:/ {print $10; exit}')
gpg --batch --armor --export "$FPR" > /tmp/pub.asc
gpg --batch --yes -u "$FPR" --clearsign -o dists/stable/InRelease dists/stable/Release
gpg --batch --yes -u "$FPR" --armor --detach-sign -o dists/stable/Release.gpg dists/stable/Release

# 4. 起本地 http
(python3 -m http.server 8000 >/tmp/http.log 2>&1 &)
# 等本地服务真的起来了（qemu 下可能慢；不等 ⇒ 客户端读到空索引）
for i in $(seq 1 60); do
    if curl -fsS -o /dev/null "http://127.0.0.1:8000/dists/stable/Release"; then break; fi
    sleep 1
done


# 5. 客户端：验签的源（signed-by，不许 trusted=yes）
install -d -m 0755 /etc/apt/keyrings
cp /tmp/pub.asc /etc/apt/keyrings/x-cmd-test.asc
echo "deb [signed-by=/etc/apt/keyrings/x-cmd-test.asc] http://127.0.0.1:8000 stable main" \
    > /etc/apt/sources.list.d/x-cmd-test.list
apt-get -qq update -o Acquire::Retries=5
apt-get install -y -qq -o Acquire::Retries=5 "$PKG"

# 6. 断言
. "$RUNNER/assert.sh"
run_asserts "$SPEC"
