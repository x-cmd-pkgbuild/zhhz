# zhhz —— 简繁转换（xpkg 能力包）

**能力名** `zhhz` · **槽位** `convert`（转，带一个参数）· `detect`（判字形）
**上游**：ljh-sh/zhhz **v0.8.2**（纯 Rust 的 OpenCC 再实现，字典内嵌）

> 这不是上游的官方二进制 —— 是从**源码**重编的 portable build（源码 vendored 在仓里，零改动）。

## 包里有什么

```
bin/            上游自己的 CLI（zhhz）
include/xpkg.h  我们的 xpkg ABI
lib/            实现层
├── libx_zhhz.<ext>    我们的能力实现（core：C 薄壳，走 zhhz 的 C ABI）
└── libzhhz.<ext>      上游那份库（zhhz 的 cdylib；我们只编不改）
lib.shell/      bash + zsh（Unix）；lib.python/ lib.node/ lib.lua/
lib.duckdb/     lib.sqlite/
```

## 怎么用

| 宿主 | 入口 | 怎么找到它 | 怎么调 |
|---|---|---|---|
| bash / zsh | `lib.shell/zhhz.so` | 全路径 / `module_path` | `zhhz <config>`，载荷走 stdin |
| python | `lib.python/zhhz.abi3.so` | `PYTHONPATH` | `zhhz.convert("汉字", "s2t")` |
| node | `lib.node/zhhz.node` | `NODE_PATH` | `require("zhhz").convert("汉字", "s2t")` |
| lua | `lib.lua/zhhz.so` | `package.cpath` | `require("zhhz").convert("汉字", "s2t")` |
| duckdb | `lib.duckdb/zhhz.duckdb_extension` | 扩展目录 | `LOAD zhhz`（要 `-unsigned`）|
| sqlite | `lib.sqlite/x-zhhz.<ext>` | loader 路径 | `.load x-zhhz` |

**参数**：槽位的参数是**配置名**（`s2t` / `t2s` / `s2tw` / `jp2t` …）⇒
**载荷在前、参数在后**：`convert(文本, "s2t")`。

## 与上游那层的关系

上游是 Rust ⇒ 中间加了一层 **C ABI**（`src/capi.rs`，在 zhhz 本体里）：

- **两段式**（先问长度再拷）⇒ 内存只在 core 那侧分配，跨边界的分配/释放不打架；
- **panic 不许穿过边界** ⇒ 边界 `catch_unwind` + 负数错误码，
  且 cdylib 用 **`panic = "unwind"`** 编（`profile.release-capi`）——
  否则 Rust 一 panic 就是 abort 整个宿主进程（sqlite / python / bash 一起死）。

## 相关

- `x-cmd-pkgbuild/mneme` —— 规范与决策
- `x-cmd-pkgbuild/xpkg` —— ABI 头 / runtime / 宿主模板 / 逐宿主测试
- `goruzi/build` —— 镜像 / 确定性打包 / 清单
