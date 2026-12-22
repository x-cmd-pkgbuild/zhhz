#!/bin/sh
# 断言：输出是**繁体**（简体转繁体）
#   $1 = 输出文件（原始字节）
out="${1:?用法: assert.sh <输出文件>}"
expect='漢字轉換測試：打印機與軟件的差別。'
got=$(cat "$out")
if [ "$got" != "$expect" ]; then
    echo "不对：得到「$got」，期望「$expect」"
    exit 1
fi
exit 0
