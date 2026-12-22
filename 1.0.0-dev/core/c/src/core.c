/* zhhz 的能力实现（薄壳）—— **C**
 *
 * 上游那份库是 zhhz 的 **cdylib**（Rust）⇒ 它给一层 C ABI（`src/capi.rs`）：
 *   zhhz_convert(config, text, len, out, cap) -> isize   两段式：先问长度再拷
 *   zhhz_detect(text, len, out, cap)           -> isize
 *   zhhz_configs(out, cap)                     -> isize
 *
 * **core 为什么是 C**：core 不带运行时（Rust+std 的地板是 129 KB(xz)）⇒
 * 我们这层不能比被包的东西还大。core 的语言**也不跟上游走**（上游给我们的
 * 已经是 C ABI；跟着走会把 Rust 的运行时带进来）。
 *
 * **内存**：输出由 core 分配、core 释放（vtable 的 free_buf）⇒
 * 跨边界的分配/释放不会打架（Rust 的 allocator 与 C 的 malloc 不是一套）。
 *
 * ABI 直接用 xpkg_core.h（core 与 runtime 之间的契约）。
 */

#include "xpkg_core.h"

#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#if defined(_WIN32)
#  include <windows.h>
#else
#  include <dlfcn.h>
#endif

/* ——————————————————————————————————————————————————————————————
 * 上游的 C ABI（我们自己声明，不 include 上游的头）
 * —————————————————————————————————————————————————————————————— */

typedef long (*fn_convert)(const char *config, const char *text, size_t text_len,
                            unsigned char *out, size_t out_cap);
typedef long (*fn_detect)(const char *text, size_t text_len,
                           unsigned char *out, size_t out_cap);

static void *g_lib = NULL;
static fn_convert g_convert;
static fn_detect g_detect;

/* ——————————————————————————————————————————————————————————————
 * 动态加载
 * —————————————————————————————————————————————————————————————— */

static void *open_lib(const char *path) {
#if defined(_WIN32)
    /* LOAD_WITH_ALTERED_SEARCH_PATH：被加载的 DLL 自己的目录先进搜索路径 */
    return (void *)LoadLibraryExA(path, NULL, 0x00000008);
#else
    return dlopen(path, RTLD_NOW | RTLD_LOCAL);
#endif
}

static void *find_sym(void *lib, const char *name) {
#if defined(_WIN32)
    return (void *)GetProcAddress((HMODULE)lib, name);
#else
    return dlsym(lib, name);
#endif
}

/* ——————————————————————————————————————————————————————————————
 * 槽位
 * —————————————————————————————————————————————————————————————— */

/* 两段式调用上游：先问长度，再拷进我们 malloc 的缓冲区 */
static int call_two_stage(long (*fn)(const char *, size_t, unsigned char *, size_t),
                          const char *a, size_t alen,
                          const char *b, size_t blen,
                          char **out, size_t *out_len) {
    long need = fn(a, alen, NULL, 0);
    if (need < 0) return -1;
    char *buf = (char *)malloc((size_t)need + 1);
    if (!buf) return -2;
    long got = fn(a, alen, (unsigned char *)buf, (size_t)need);
    if (got < 0) { free(buf); return -3; }
    buf[got] = 0;
    *out = buf;
    *out_len = (size_t)got;
    return 0;
}

/* convert：参数是配置名（args[0]），载荷是文本 */
static int core_convert(const xpkg_arg *args, uint32_t arg_count,
                         const char *in, size_t in_len,
                         char **out, size_t *out_len) {
    if (arg_count < 1 || !args[0].data) return -1;   /* 没给配置名 ⇒ 不知道转哪种 */
    /* **参数不一定带结尾的 NUL**（runtime 给的是 data+len）⇒ 拷一份并补 NUL
     * （上游是 C 字符串接口 ⇒ 必须有结尾的 NUL） */
    char cfgbuf[64];
    size_t cfglen = args[0].len;
    if (cfglen >= sizeof cfgbuf) cfglen = sizeof cfgbuf - 1;
    memcpy(cfgbuf, args[0].data, cfglen);
    cfgbuf[cfglen] = 0;
    const char *cfg = cfgbuf;

    /* 上游的签名是 (config, text, len, out, cap) ⇒ 这里手写两段式 */
    long need = g_convert(cfg, in, in_len, NULL, 0);
    if (need < 0) return -4;
    char *buf = (char *)malloc((size_t)need + 1);
    if (!buf) return -2;
    long got = g_convert(cfg, in, in_len, (unsigned char *)buf, (size_t)need);
    if (got < 0) { free(buf); return -5; }
    buf[got] = 0;
    *out = buf;
    *out_len = (size_t)got;
    return 0;
}

/* detect：没有参数，载荷是文本 */
static int core_detect(const xpkg_arg *args, uint32_t arg_count,
                        const char *in, size_t in_len,
                        char **out, size_t *out_len) {
    (void)args;
    (void)arg_count;
    return call_two_stage((long (*)(const char *, size_t, unsigned char *, size_t))g_detect,
                           in, in_len, NULL, 0, out, out_len);
}

static const xpkg_param CONVERT_PARAMS[1] = {
    {"config", XPKG_SHAPE_TEXT},
};

static xpkg_slot SLOTS[2] = {{
    "convert",
    core_convert,
    XPKG_SHAPE_TEXT,
    XPKG_SHAPE_TEXT,
    CONVERT_PARAMS,
    1,
}, {
    "detect",
    core_detect,
    XPKG_SHAPE_TEXT,
    XPKG_SHAPE_TEXT,
    NULL,
    0,
}};

static void core_free_buf(char *p, size_t n) {
    (void)n;
    if (p) free(p);
}

static int core_describe(xpkg_descriptor *out) {
    if (!out) return -1;
    out->abi_version = XPKG_CORE_ABI;
    out->struct_size = XPKG_DESCRIPTOR_ABI_SIZE;
    out->capability = "zhhz";
    out->slots = SLOTS;
    out->slot_count = 2;
    return 0;
}

XPKG_EXPORT int xpkg_core_init(uint32_t abi_version, xpkg_vtable *out) {
    if (!out) return -1;
    if (abi_version != XPKG_CORE_ABI) return -2;
    out->abi_version = XPKG_CORE_ABI;
    out->struct_size = XPKG_VTABLE_ABI_SIZE;
    out->describe = core_describe;
    out->free_buf = core_free_buf;
    return 0;
}

XPKG_EXPORT int xpkg_core_bind(const char *path) {
    if (!path) return -1;
    g_lib = open_lib(path);
    if (!g_lib) return -3;
    g_convert = (fn_convert)find_sym(g_lib, "zhhz_convert");
    g_detect = (fn_detect)find_sym(g_lib, "zhhz_detect");
    if (!g_convert || !g_detect) return -4;
    return 0;
}
