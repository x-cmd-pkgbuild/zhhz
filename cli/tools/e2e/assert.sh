#!/bin/sh
# 断言：跑 spec 里的每条命令，把输出逐字对上。
#
# spec 每行一条：<命令><TAB><期望输出>
#   期望输出留空 ⇒ 只要求命令成功（退出码 0）
#   期望写成 "re:<正则>" ⇒ 按正则匹配（长输出用得上）
#   以 # 开头的是注释
#
# 用法（容器内）：
#   . /runner/assert.sh
#   run_asserts "$SPEC"

run_asserts() {
    spec="${1:?用法：run_asserts <spec 文件>}"
    [ -f "$spec" ] || { echo "找不到 spec：$spec" >&2; exit 1; }
    n=0
    while IFS="$(printf '\t')" read -r cmd want || [ -n "$cmd" ]; do
        case "$cmd" in
            ''|\#*) continue ;;
        esac
        n=$((n + 1))
        # 命令里的反引号/引号要能展开；失败与不符都算失败
        if ! got="$(eval "$cmd" 2>&1)"; then
            echo "FAIL[$n]：命令跑不起来 ⇒ $cmd" >&2
            echo "  输出：$got" >&2
            exit 1
        fi
        if [ -n "$want" ]; then
            case "$want" in
                re:*)
                    # 正则：长输出（--help 之类）用得上
                    if ! printf '%s\n' "$got" | grep -qE -- "${want#re:}"; then
                        echo "FAIL[$n]：$cmd" >&2
                        echo "  期望匹配：${want#re:}" >&2
                        echo "  实际：$got" >&2
                        exit 1
                    fi
                    ;;
                *)
                    if [ "$got" != "$want" ]; then
                        echo "FAIL[$n]：$cmd" >&2
                        echo "  期望：$want" >&2
                        echo "  实际：$got" >&2
                        exit 1
                    fi
                    ;;
            esac
        fi
        echo "  ok[$n]：$cmd ⇒ $got"
    done < "$spec"
    echo "  断言 $n 条全过"
}
