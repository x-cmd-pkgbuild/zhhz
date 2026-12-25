#!/bin/sh
# rpm 的装-跑-断言（容器内跑，fedora:41）。
#
# dnf 的 gpgcheck=1 验的是**包**的签名 ⇒ 这里包也要签（一次性测试钥匙）。
set -e

dnf install -y -q createrepo_c gnupg2 rpm-sign curl ca-certificates python3 >/dev/null

work=/work
rm -rf "$work"; mkdir -p "$work/Packages"
cd "$work"
cp "$ART_DIR"/*.rpm Packages/

# 1. 一次性测试钥匙
export GNUPGHOME=/tmp/gpg
mkdir -p "$GNUPGHOME"; chmod 700 "$GNUPGHOME"
gpg --batch --yes --passphrase "" --quick-generate-key \
    "x-cmd test <test@x-cmd.com>" rsa2048 sign never >/dev/null 2>&1
FPR=$(gpg --batch --list-secret-keys --with-colons | awk -F: '/^fpr:/ {print $10; exit}')
KEYUID=$(gpg --batch --list-secret-keys --with-colons | awk -F: '/^uid:/ {print $10; exit}')
gpg --batch --armor --export "$FPR" > /tmp/pub.asc

# 2. 签包（客户端要包签名）
for f in Packages/*.rpm; do
    rpm --define "_signature gpg" --define "_gpg_name $KEYUID" \
        --define "__gpg /usr/bin/gpg" --define "_gpg_path $GNUPGHOME" \
        --addsign "$f"
done

# 3. 建索引并签它
(cd "$work" && createrepo_c --database . >/dev/null)
gpg --batch --yes -u "$FPR" --armor --detach-sign -o repodata/repomd.xml.asc repodata/repomd.xml

# 4. 起本地 http
(python3 -m http.server 8000 >/tmp/http.log 2>&1 &)
# 等本地服务真的起来了（qemu 下可能慢；不等 ⇒ 客户端读到空索引）
for i in $(seq 1 60); do
    if curl -fsS -o /dev/null "http://127.0.0.1:8000/repodata/repomd.xml"; then break; fi
    sleep 1
done


# 5. 客户端：gpgcheck=1 + repo_gpgcheck=1（两处都要真验）
cat > /etc/yum.repos.d/x-cmd-test.repo <<REPO
[x-cmd-test]
name=x-cmd test
baseurl=http://127.0.0.1:8000/
enabled=1
gpgcheck=1
repo_gpgcheck=1
gpgkey=file:///tmp/pub.asc
REPO
dnf install -y -q "$PKG"

# 6. 断言
. "$RUNNER/assert.sh"
run_asserts "$SPEC"
