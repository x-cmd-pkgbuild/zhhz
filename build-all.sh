#!/bin/sh
# zhhz 的生态包：造五种格式 + 写 artifacts.json + **自测**。
#
# 造包只在这里做一次；生态仓（x-cmd/{deb,rpm,apk,pacman,conda-pkg}）只做
# 「取产物 → 签名 → 建索引 → 收录」。
#
# 包在这里是**不签名**的 —— 私钥只在有钥匙的生态仓的 CI 里（搬不动）。
set -eu
HERE="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
# 位置参数当作版本（build-cli-packages.sh 只认 --version）
set -- "$@"
case "${1:-}" in
    ""|--*) ;;
    *)
        if [ $# -ge 2 ]; then
            set -- --version "$1" "$2"
        else
            set -- --version "$1"
        fi
        ;;
esac
exec sh "$HERE/tools/build-cli-packages.sh" \
    --name zhhz \
    --manifest "$HERE/manifest.yml" \
    --repo ljh-sh/zhhz \
    --out "$HERE/out" \
    --spec "$HERE/test-spec.txt" \
    --desc "Simplified/Traditional Chinese conversion" \
    "$@"
