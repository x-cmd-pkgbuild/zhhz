#!/bin/sh
# pacman 的装-跑-断言（容器内跑，archlinux）。
#
# SigLevel=Required：db 与**包**都要签名 ⇒ 包也要签（gpg 分离签名）。
# 容器里 pacman 的 seccomp 下载沙箱起不来 ⇒ DisableSandboxSyscalls。
set -e

pacman -Sy --noconfirm --needed --disable-download-timeout curl gnupg python3 >/dev/null
useradd -r alpm 2>/dev/null || true
printf "\nDisableSandboxSyscalls\n" >> /etc/pacman.conf

work=/work
rm -rf "$work"; mkdir -p "$work"
cd "$work"
cp "$ART_DIR"/*.pkg.tar.zst .

# 1. 一次性测试钥匙
export GNUPGHOME=/tmp/gpg
mkdir -p "$GNUPGHOME"; chmod 700 "$GNUPGHOME"
gpg --batch --yes --passphrase "" --quick-generate-key \
    "x-cmd test <test@x-cmd.com>" rsa2048 sign never >/dev/null 2>&1
FPR=$(gpg --batch --list-secret-keys --with-colons | awk -F: '/^fpr:/ {print $10; exit}')
gpg --batch --armor --export "$FPR" > /tmp/pub.asc

# 2. 签包（客户端按 <包名>.sig 找签名）
for f in *.pkg.tar.zst; do
    gpg --batch --yes -u "$FPR" --detach-sign -o "$f.sig" "$f"
done

# 3. 建 db 并签名
#    db 的文件名要跟 pacman.conf 里的 **repo 名**一致（[x-cmd-test] ⇒ x-cmd-test.db）
#    —— 客户端按 "<repo>.db" 去找，对不上就是 404
DB=x-cmd-test
repo-add "$DB.db.tar.gz" *.pkg.tar.zst >/dev/null
rm -f "$DB.db"
cp "$DB.db.tar.gz" "$DB.db"
gpg --batch --yes -u "$FPR" --armor --detach-sign -o "$DB.db.sig" "$DB.db"

# 4. 起本地 http
(python3 -m http.server 8000 >/tmp/http.log 2>&1 &)
# 等本地服务真的起来了（qemu 下可能慢；不等 ⇒ 客户端读到空索引）
for i in $(seq 1 60); do
    if curl -fsS -o /dev/null "http://127.0.0.1:8000/x-cmd-test.db"; then break; fi
    sleep 1
done


# 5. 客户端：db 与包都验签
pacman-key --init >/dev/null 2>&1
pacman-key --populate archlinux >/dev/null 2>&1
pacman-key --add /tmp/pub.asc
pacman-key --lsign-key "$FPR"
cat > /etc/pacman.conf <<CONF
[options]
Architecture = x86_64
SigLevel = Required DatabaseRequired
LocalFileSigLevel = Never
DisableSandboxSyscalls
[x-cmd-test]
Server = http://127.0.0.1:8000/
CONF
pacman -Sy --noconfirm --config /etc/pacman.conf >/dev/null
pacman -S --noconfirm --config /etc/pacman.conf "$PKG"

# 6. 断言
. "$RUNNER/assert.sh"
run_asserts "$SPEC"
