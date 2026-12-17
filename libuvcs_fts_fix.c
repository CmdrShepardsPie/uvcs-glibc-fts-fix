/* SPDX-License-Identifier: MIT
 *
 * libuvcs_fts_fix.c — Workaround for glibc 2.44 fts_children(f, 0) regression.
 *
 * In glibc 2.44 (Gnulib fts import), fts_open() with compar == NULL defers
 * stat() even when neither FTS_NOSTAT nor FTS_DEFER_STAT was passed, causing
 * fts_children(f, 0) to return FTS_NSOK (st_size = 2) instead of FTS_D/FTS_F
 * with real stat data. Supplying a no-op comparator when compar == NULL and
 * neither opt-in defer flag is set restores standard glibc fts_children()
 * behavior natively (note: glibc 2.44's own FTS_NAMEONLY quirk when
 * compar != NULL and FTS_NOCHDIR is unset still applies; UVCS uses instr=0).
 */

#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <fts.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>

#define SELF_SONAME "libuvcs_fts_fix.so"
#define SELF_SONAME_LEN (sizeof(SELF_SONAME) - 1U)
#define KEEP_FOR_ENV "UVCS_FTS_FIX_KEEP_FOR"

typedef void *(*dlsym_fn)(void *, const char *);
typedef FTS *(*fts_open_fn)(char * const *, int,
                            int (*)(const FTSENT **, const FTSENT **));
typedef FTS64 *(*fts64_open_fn)(char * const *, int,
                                int (*)(const FTSENT64 **, const FTSENT64 **));

static pthread_once_t g_init_once = PTHREAD_ONCE_INIT;
static dlsym_fn g_real_dlsym = NULL;
static void *g_real_fts_open_ptr = NULL;
static void *g_real_fts64_open_ptr = NULL;
static fts_open_fn g_real_fts_open = NULL;
static fts64_open_fn g_real_fts64_open = NULL;

static int noop_compar(const FTSENT **a, const FTSENT **b) {
    (void)a;
    (void)b;
    return 0;
}

static int noop_compar64(const FTSENT64 **a, const FTSENT64 **b) {
    (void)a;
    (void)b;
    return 0;
}

static void init_symbols(void) {
    void *sym = dlvsym(RTLD_NEXT, "dlsym", "GLIBC_2.34");
    if (sym == NULL) {
        (void)dlerror();
        sym = dlvsym(RTLD_NEXT, "dlsym", "GLIBC_2.2.5");
    }
    if (sym == NULL) {
        (void)dlerror();
        return;
    }
    memcpy(&g_real_dlsym, &sym, sizeof(g_real_dlsym));

    g_real_fts_open_ptr = g_real_dlsym(RTLD_NEXT, "fts_open");
    if (g_real_fts_open_ptr != NULL) {
        memcpy(&g_real_fts_open, &g_real_fts_open_ptr, sizeof(g_real_fts_open));
    }

    g_real_fts64_open_ptr = g_real_dlsym(RTLD_NEXT, "fts64_open");
    if (g_real_fts64_open_ptr != NULL) {
        memcpy(&g_real_fts64_open, &g_real_fts64_open_ptr, sizeof(g_real_fts64_open));
    }
    (void)dlerror();
}

static int is_preload_delim(char c) {
    /* glibc ld.so splits LD_PRELOAD strictly on ':' and ' '. */
    return (c == ':' || c == ' ');
}

static int token_is_self(const char *tok, size_t len) {
    const char *base = tok;
    size_t base_len = len;
    for (size_t i = 0; i < len; i++) {
        if (tok[i] == '/') {
            base = tok + i + 1U;
            base_len = len - i - 1U;
        }
    }
    return (base_len == SELF_SONAME_LEN &&
            memcmp(base, SELF_SONAME, SELF_SONAME_LEN) == 0);
}

static void strip_self_from_ld_preload(void) {
    const char *val = getenv("LD_PRELOAD");
    if (val == NULL || val[0] == '\0') {
        return;
    }

    size_t len = strlen(val);
    char *out = malloc(len + 1U);
    if (out == NULL) {
        return;
    }

    size_t out_len = 0;
    size_t i = 0;
    while (i < len) {
        while (i < len && is_preload_delim(val[i])) {
            i++;
        }
        size_t start = i;
        while (i < len && !is_preload_delim(val[i])) {
            i++;
        }
        size_t tok_len = i - start;
        if (tok_len == 0 || token_is_self(val + start, tok_len)) {
            continue;
        }
        if (out_len > 0) {
            out[out_len++] = ':';
        }
        memcpy(out + out_len, val + start, tok_len);
        out_len += tok_len;
    }
    out[out_len] = '\0';

    if (out_len == 0) {
        unsetenv("LD_PRELOAD");
    } else {
        setenv("LD_PRELOAD", out, 1);
    }
    free(out);
}

static int should_keep_preload(void) {
    const char *keep = getenv(KEEP_FOR_ENV);
    if (keep == NULL || keep[0] == '\0') {
        return 0;
    }

    const char *prog = program_invocation_short_name;
    if (prog == NULL || prog[0] == '\0') {
        return 0;
    }

    size_t prog_len = strlen(prog);
    size_t keep_len = strlen(keep);
    size_t i = 0;
    while (i < keep_len) {
        while (i < keep_len && keep[i] == ':') {
            i++;
        }
        size_t start = i;
        while (i < keep_len && keep[i] != ':') {
            i++;
        }
        size_t tok_len = i - start;
        if (tok_len > 0 && tok_len == prog_len &&
            memcmp(keep + start, prog, prog_len) == 0) {
            return 1;
        }
    }
    return 0;
}

__attribute__((constructor))
static void uvcs_fts_fix_init(void) {
    pthread_once(&g_init_once, init_symbols);
    if (!should_keep_preload()) {
        strip_self_from_ld_preload();
        unsetenv(KEEP_FOR_ENV);
    }
}

FTS *fts_open(char * const *path_argv, int options,
              int (*compar)(const FTSENT **, const FTSENT **)) {
    pthread_once(&g_init_once, init_symbols);
    if (g_real_fts_open == NULL) {
        errno = ENOSYS;
        return NULL;
    }
    if (compar == NULL && !(options & (FTS_NOSTAT | FTS_DEFER_STAT))) {
        compar = noop_compar;
    }
    return g_real_fts_open(path_argv, options, compar);
}

FTS64 *fts64_open(char * const *path_argv, int options,
                  int (*compar)(const FTSENT64 **, const FTSENT64 **)) {
    pthread_once(&g_init_once, init_symbols);
    if (g_real_fts64_open == NULL) {
        errno = ENOSYS;
        return NULL;
    }
    if (compar == NULL && !(options & (FTS_NOSTAT | FTS_DEFER_STAT))) {
        compar = noop_compar64;
    }
    return g_real_fts64_open(path_argv, options, compar);
}

void *dlsym(void *handle, const char *symbol) {
    pthread_once(&g_init_once, init_symbols);
    if (g_real_dlsym == NULL) {
        return NULL;
    }
    /*
     * glibc resolves RTLD_NEXT using the caller's return address on the stack.
     * A guaranteed tail call preserves the real caller's return address so
     * other preloaded or DT_NEEDED interposers never recurse onto themselves
     * or skip intermediate libraries.
     */
    if (handle == RTLD_NEXT) {
        __attribute__((musttail)) return g_real_dlsym(handle, symbol);
    }

    void *sym = g_real_dlsym(handle, symbol);
    if (sym != NULL) {
        if (sym == g_real_fts_open_ptr && strcmp(symbol, "fts_open") == 0) {
            fts_open_fn fn = fts_open;
            void *p = NULL;
            memcpy(&p, &fn, sizeof(p));
            return p;
        }
        if (sym == g_real_fts64_open_ptr && strcmp(symbol, "fts64_open") == 0) {
            fts64_open_fn fn = fts64_open;
            void *p = NULL;
            memcpy(&p, &fn, sizeof(p));
            return p;
        }
    }
    return sym;
}
