/* SPDX-License-Identifier: MIT */
/*
 * Test harness for libuvcs_fts_fix.so (glibc 2.44 fts_open/fts_children shim).
 *
 * Modes:
 *   --c1 <fixture_dir>  Direct fts_open + fts_children(f, 0), FTS_PHYSICAL, compar=NULL
 *   --c2 <fixture_dir>  Direct fts64_open + fts64_children(f, 0), FTS_PHYSICAL, compar=NULL
 *   --c3 <fixture_dir>  dlopen("libc.so.6") + dlsym("fts_open" / "fts64_open")
 *   --c4 <fixture_dir>  Explicit FTS_NOSTAT and FTS_DEFER_STAT preserved (with shim active)
 *   --c5 <fixture_dir>  FTS_LOGICAL resolves symlinks properly
 *   --c6 <fixture_dir>  Explicit caller compar preserved untouched (with shim active)
 *   --c7 <fixture_dir>  8-thread concurrent dlopen/dlsym + fts stress test
 *   --c8-spawn <self> <expected_ld_preload> <expect_a> <expect_b> [alt_expected]
 *                       Verifies shim is loaded in parent, forks/execs child (--c8-child)
 *   --c8-child <expected_ld_preload> <expect_a> <expect_b> [alt_expected]
 *                       Verifies child LD_PRELOAD and loaded DSOs
 *   --c12-chain <expect_shim:0|1> <expect_fts_fix:0|1> <fixture|->
 *               <expect_ld_preload> <expect_keep_for> <expect_a:0|1>
 *               [-- <next_bin> <next_args...>]
 *                       Multi-hop UVCS_FTS_FIX_KEEP_FOR process-chain harness
 *
 * Fake UVCS target mode (for wrapper/installer tests, avoids argv collisions):
 *   When env UVCS_FAKE_BIN_OUT is set, records loaded DSOs, LD_PRELOAD,
 *   UVCS_FTS_FIX_KEEP_FOR, optional fts_open check (when UVCS_FAKE_FIXTURE is
 *   set), and hex-encoded argv[1..argc-1] to the file at UVCS_FAKE_BIN_OUT.
 *   If UVCS_TEST_SENTINEL is also set, creates it.
 */

#define _GNU_SOURCE

#include <dlfcn.h>
#include <errno.h>
#include <fts.h>
#include <link.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <unistd.h>

#ifndef FTS_DEFER_STAT
#define FTS_DEFER_STAT 0x1000
#endif

#define EXPECTED_REG_SIZE ((off_t)123)
#define EXPECTED_NESTED_SIZE ((off_t)57)
#define NUM_FIXTURE_CHILDREN 5
#define MT_THREADS 8
#define MT_ITERS_PER_THREAD 50

typedef FTS *(*fts_open_fn)(char *const *, int,
                            int (*)(const FTSENT **, const FTSENT **));
typedef FTSENT *(*fts_read_fn)(FTS *);
typedef FTSENT *(*fts_children_fn)(FTS *, int);
typedef int (*fts_close_fn)(FTS *);

typedef FTS64 *(*fts64_open_fn)(char *const *, int,
                                int (*)(const FTSENT64 **, const FTSENT64 **));
typedef FTSENT64 *(*fts64_read_fn)(FTS64 *);
typedef FTSENT64 *(*fts64_children_fn)(FTS64 *, int);
typedef int (*fts64_close_fn)(FTS64 *);

_Static_assert(sizeof(fts_open_fn) == sizeof(void *),
               "POSIX requires function pointers to match void * size for dlsym");
_Static_assert(sizeof(fts64_open_fn) == sizeof(void *),
               "POSIX requires function pointers to match void * size for dlsym");

struct expected_stats {
    struct stat reg;
    struct stat subdir;
    struct stat nested;
    struct stat link_to_file;
    struct stat link_to_dir;
    struct stat dangling_link;
};

struct phdr_search {
    const char *needle;
    bool found;
};

static int phdr_match_cb(struct dl_phdr_info *info, size_t size, void *data) {
    (void)size;
    struct phdr_search *s = (struct phdr_search *)data;
    if (info->dlpi_name != NULL && strstr(info->dlpi_name, s->needle) != NULL) {
        s->found = true;
        return 1;
    }
    return 0;
}

static bool is_dso_loaded(const char *needle) {
    struct phdr_search s = { .needle = needle, .found = false };
    dl_iterate_phdr(phdr_match_cb, &s);
    return s.found;
}

static bool has_symbol(const char *sym_name) {
    return dlsym(RTLD_DEFAULT, sym_name) != NULL;
}

static int lstat_rel(const char *dir, const char *rel, struct stat *out) {
    char path[4096];
    int n = snprintf(path, sizeof(path), "%s/%s", dir, rel);
    if (n < 0 || (size_t)n >= sizeof(path)) {
        fprintf(stderr, "path too long: %s/%s\n", dir, rel);
        return -1;
    }
    if (lstat(path, out) != 0) {
        fprintf(stderr, "lstat(%s) failed: %s\n", path, strerror(errno));
        return -1;
    }
    return 0;
}

static int load_expected_stats(const char *fixture_dir, struct expected_stats *st) {
    if (lstat_rel(fixture_dir, "reg.txt", &st->reg) != 0) {
        return -1;
    }
    if (lstat_rel(fixture_dir, "subdir", &st->subdir) != 0) {
        return -1;
    }
    if (lstat_rel(fixture_dir, "subdir/nested.txt", &st->nested) != 0) {
        return -1;
    }
    if (lstat_rel(fixture_dir, "link_to_file", &st->link_to_file) != 0) {
        return -1;
    }
    if (lstat_rel(fixture_dir, "link_to_dir", &st->link_to_dir) != 0) {
        return -1;
    }
    if (lstat_rel(fixture_dir, "dangling_link", &st->dangling_link) != 0) {
        return -1;
    }
    if (!S_ISREG(st->reg.st_mode) || st->reg.st_size != EXPECTED_REG_SIZE) {
        fprintf(stderr, "fixture reg.txt invalid (mode=0%o size=%lld)\n",
                (unsigned)st->reg.st_mode, (long long)st->reg.st_size);
        return -1;
    }
    if (!S_ISDIR(st->subdir.st_mode)) {
        fprintf(stderr, "fixture subdir is not a directory\n");
        return -1;
    }
    if (!S_ISREG(st->nested.st_mode) || st->nested.st_size != EXPECTED_NESTED_SIZE) {
        fprintf(stderr, "fixture subdir/nested.txt invalid (size=%lld)\n",
                (long long)st->nested.st_size);
        return -1;
    }
    if (!S_ISLNK(st->link_to_file.st_mode) ||
        !S_ISLNK(st->link_to_dir.st_mode) ||
        !S_ISLNK(st->dangling_link.st_mode)) {
        fprintf(stderr, "fixture symlinks missing or wrong type\n");
        return -1;
    }
    return 0;
}

static int verify_physical_entry(const char *ctx, const char *name,
                                 unsigned short info, const struct stat *sp,
                                 const struct expected_stats *exp,
                                 int seen[NUM_FIXTURE_CHILDREN]) {
    if (info == FTS_NSOK) {
        fprintf(stderr,
                "[%s] child '%s' returned FTS_NSOK (%u), st_size=%lld (shim failed)\n",
                ctx, name, (unsigned)info,
                sp != NULL ? (long long)sp->st_size : -1LL);
        return -1;
    }
    if (sp == NULL) {
        fprintf(stderr, "[%s] child '%s' has NULL fts_statp\n", ctx, name);
        return -1;
    }
    if (sp->st_ino == 0) {
        fprintf(stderr, "[%s] child '%s' has st_ino == 0\n", ctx, name);
        return -1;
    }
    if ((sp->st_mode & 0777) == 0) {
        fprintf(stderr, "[%s] child '%s' has zero permission bits (mode=0%o)\n",
                ctx, name, (unsigned)sp->st_mode);
        return -1;
    }

    if (strcmp(name, "reg.txt") == 0) {
        seen[0]++;
        if (info != FTS_F || !S_ISREG(sp->st_mode) ||
            sp->st_size != EXPECTED_REG_SIZE ||
            sp->st_ino != exp->reg.st_ino ||
            (sp->st_mode & 0777) != (exp->reg.st_mode & 0777)) {
            fprintf(stderr,
                    "[%s] reg.txt mismatch: info=%u mode=0%o size=%lld ino=%llu "
                    "(expected FTS_F=%u mode=0%o size=%lld ino=%llu)\n",
                    ctx, (unsigned)info, (unsigned)sp->st_mode,
                    (long long)sp->st_size, (unsigned long long)sp->st_ino,
                    (unsigned)FTS_F, (unsigned)exp->reg.st_mode,
                    (long long)EXPECTED_REG_SIZE,
                    (unsigned long long)exp->reg.st_ino);
            return -1;
        }
    } else if (strcmp(name, "subdir") == 0) {
        seen[1]++;
        if (info != FTS_D || !S_ISDIR(sp->st_mode) ||
            sp->st_ino != exp->subdir.st_ino ||
            (sp->st_mode & 0777) != (exp->subdir.st_mode & 0777)) {
            fprintf(stderr,
                    "[%s] subdir mismatch: info=%u mode=0%o ino=%llu "
                    "(expected FTS_D=%u mode=0%o ino=%llu)\n",
                    ctx, (unsigned)info, (unsigned)sp->st_mode,
                    (unsigned long long)sp->st_ino, (unsigned)FTS_D,
                    (unsigned)exp->subdir.st_mode,
                    (unsigned long long)exp->subdir.st_ino);
            return -1;
        }
    } else if (strcmp(name, "link_to_file") == 0) {
        seen[2]++;
        if (info != FTS_SL || !S_ISLNK(sp->st_mode) ||
            sp->st_size != exp->link_to_file.st_size ||
            sp->st_ino != exp->link_to_file.st_ino) {
            fprintf(stderr,
                    "[%s] link_to_file mismatch: info=%u mode=0%o size=%lld "
                    "(expected FTS_SL=%u size=%lld)\n",
                    ctx, (unsigned)info, (unsigned)sp->st_mode,
                    (long long)sp->st_size, (unsigned)FTS_SL,
                    (long long)exp->link_to_file.st_size);
            return -1;
        }
    } else if (strcmp(name, "link_to_dir") == 0) {
        seen[3]++;
        if (info != FTS_SL || !S_ISLNK(sp->st_mode) ||
            sp->st_size != exp->link_to_dir.st_size ||
            sp->st_ino != exp->link_to_dir.st_ino) {
            fprintf(stderr,
                    "[%s] link_to_dir mismatch: info=%u mode=0%o size=%lld "
                    "(expected FTS_SL=%u size=%lld)\n",
                    ctx, (unsigned)info, (unsigned)sp->st_mode,
                    (long long)sp->st_size, (unsigned)FTS_SL,
                    (long long)exp->link_to_dir.st_size);
            return -1;
        }
    } else if (strcmp(name, "dangling_link") == 0) {
        seen[4]++;
        if (info != FTS_SL || !S_ISLNK(sp->st_mode) ||
            sp->st_size != exp->dangling_link.st_size ||
            sp->st_ino != exp->dangling_link.st_ino) {
            fprintf(stderr,
                    "[%s] dangling_link mismatch: info=%u mode=0%o size=%lld "
                    "(expected FTS_SL=%u size=%lld)\n",
                    ctx, (unsigned)info, (unsigned)sp->st_mode,
                    (long long)sp->st_size, (unsigned)FTS_SL,
                    (long long)exp->dangling_link.st_size);
            return -1;
        }
    } else {
        fprintf(stderr, "[%s] unexpected child '%s'\n", ctx, name);
        return -1;
    }
    return 0;
}

static int verify_seen_all(const char *ctx, const int seen[NUM_FIXTURE_CHILDREN]) {
    static const char *const names[NUM_FIXTURE_CHILDREN] = {
        "reg.txt", "subdir", "link_to_file", "link_to_dir", "dangling_link"
    };
    for (int i = 0; i < NUM_FIXTURE_CHILDREN; i++) {
        if (seen[i] != 1) {
            fprintf(stderr, "[%s] child '%s' seen %d times (expected 1)\n",
                    ctx, names[i], seen[i]);
            return -1;
        }
    }
    return 0;
}

static int verify_logical_entry(const char *ctx, const char *name,
                                unsigned short info, const struct stat *sp,
                                const struct expected_stats *exp,
                                int seen[NUM_FIXTURE_CHILDREN]) {
    if (info == FTS_NSOK) {
        fprintf(stderr,
                "[%s] child '%s' returned FTS_NSOK (%u), st_size=%lld\n",
                ctx, name, (unsigned)info,
                sp != NULL ? (long long)sp->st_size : -1LL);
        return -1;
    }
    if (sp == NULL || sp->st_ino == 0) {
        fprintf(stderr, "[%s] child '%s' missing valid stat/ino\n", ctx, name);
        return -1;
    }

    if (strcmp(name, "reg.txt") == 0) {
        seen[0]++;
        if (info != FTS_F || !S_ISREG(sp->st_mode) ||
            sp->st_size != EXPECTED_REG_SIZE || sp->st_ino != exp->reg.st_ino) {
            fprintf(stderr, "[%s] reg.txt logical mismatch: info=%u size=%lld\n",
                    ctx, (unsigned)info, (long long)sp->st_size);
            return -1;
        }
    } else if (strcmp(name, "subdir") == 0) {
        seen[1]++;
        if (info != FTS_D || !S_ISDIR(sp->st_mode) ||
            sp->st_ino != exp->subdir.st_ino) {
            fprintf(stderr, "[%s] subdir logical mismatch: info=%u mode=0%o\n",
                    ctx, (unsigned)info, (unsigned)sp->st_mode);
            return -1;
        }
    } else if (strcmp(name, "link_to_file") == 0) {
        seen[2]++;
        if (info != FTS_F || !S_ISREG(sp->st_mode) ||
            sp->st_size != EXPECTED_REG_SIZE || sp->st_ino != exp->reg.st_ino) {
            fprintf(stderr,
                    "[%s] link_to_file logical mismatch: info=%u mode=0%o size=%lld "
                    "(expected FTS_F=%u size=%lld)\n",
                    ctx, (unsigned)info, (unsigned)sp->st_mode,
                    (long long)sp->st_size, (unsigned)FTS_F,
                    (long long)EXPECTED_REG_SIZE);
            return -1;
        }
    } else if (strcmp(name, "link_to_dir") == 0) {
        seen[3]++;
        if (info != FTS_D || !S_ISDIR(sp->st_mode) ||
            sp->st_ino != exp->subdir.st_ino) {
            fprintf(stderr,
                    "[%s] link_to_dir logical mismatch: info=%u mode=0%o "
                    "(expected FTS_D=%u)\n",
                    ctx, (unsigned)info, (unsigned)sp->st_mode, (unsigned)FTS_D);
            return -1;
        }
    } else if (strcmp(name, "dangling_link") == 0) {
        seen[4]++;
        if (info != FTS_SLNONE) {
            fprintf(stderr,
                    "[%s] dangling_link logical mismatch: info=%u (expected FTS_SLNONE=%u)\n",
                    ctx, (unsigned)info, (unsigned)FTS_SLNONE);
            return -1;
        }
    } else {
        fprintf(stderr, "[%s] unexpected child '%s'\n", ctx, name);
        return -1;
    }
    return 0;
}

static int run_physical_check_32(const char *ctx, const char *fixture_dir,
                                 int flags, bool check_nested,
                                 const struct expected_stats *exp,
                                 fts_open_fn open_fn, fts_read_fn read_fn,
                                 fts_children_fn children_fn,
                                 fts_close_fn close_fn) {
    char *dir_copy = strdup(fixture_dir);
    if (dir_copy == NULL) {
        return -1;
    }
    char *paths[] = { dir_copy, NULL };
    FTS *f = open_fn(paths, flags, NULL);
    if (f == NULL) {
        fprintf(stderr, "[%s] fts_open failed: %s\n", ctx, strerror(errno));
        free(dir_copy);
        return -1;
    }

    int rc = 0;
    FTSENT *root = read_fn(f);
    if (root == NULL || root->fts_info != FTS_D) {
        fprintf(stderr, "[%s] root fts_read failed (info=%u)\n",
                ctx, root != NULL ? (unsigned)root->fts_info : 999U);
        rc = -1;
        goto out;
    }

    FTSENT *child = children_fn(f, 0);
    if (child == NULL) {
        fprintf(stderr, "[%s] fts_children(f, 0) returned NULL\n", ctx);
        rc = -1;
        goto out;
    }

    int seen[NUM_FIXTURE_CHILDREN] = { 0 };
    for (FTSENT *p = child; p != NULL; p = p->fts_link) {
        if (verify_physical_entry(ctx, p->fts_name, p->fts_info, p->fts_statp,
                                  exp, seen) != 0) {
            rc = -1;
            goto out;
        }
    }
    if (verify_seen_all(ctx, seen) != 0) {
        rc = -1;
        goto out;
    }

    if (check_nested) {
        bool found_subdir = false;
        FTSENT *ent;
        while ((ent = read_fn(f)) != NULL) {
            if (ent->fts_level == 1 && ent->fts_info == FTS_D &&
                strcmp(ent->fts_name, "subdir") == 0) {
                found_subdir = true;
                FTSENT *nc = children_fn(f, 0);
                if (nc == NULL || strcmp(nc->fts_name, "nested.txt") != 0 ||
                    nc->fts_link != NULL || nc->fts_info != FTS_F ||
                    nc->fts_statp == NULL ||
                    nc->fts_statp->st_size != EXPECTED_NESTED_SIZE ||
                    nc->fts_statp->st_ino != exp->nested.st_ino) {
                    fprintf(stderr,
                            "[%s] nested subdir/nested.txt mismatch (info=%u size=%lld)\n",
                            ctx, nc != NULL ? (unsigned)nc->fts_info : 999U,
                            (nc != NULL && nc->fts_statp != NULL)
                                ? (long long)nc->fts_statp->st_size
                                : -1LL);
                    rc = -1;
                    goto out;
                }
                break;
            }
        }
        if (!found_subdir) {
            fprintf(stderr, "[%s] failed to descend into subdir via fts_read\n", ctx);
            rc = -1;
            goto out;
        }
    }

out:
    if (close_fn(f) != 0 && rc == 0) {
        fprintf(stderr, "[%s] fts_close failed: %s\n", ctx, strerror(errno));
        rc = -1;
    }
    free(dir_copy);
    return rc;
}

static int run_physical_check_64(const char *ctx, const char *fixture_dir,
                                 int flags, bool check_nested,
                                 const struct expected_stats *exp,
                                 fts64_open_fn open_fn, fts64_read_fn read_fn,
                                 fts64_children_fn children_fn,
                                 fts64_close_fn close_fn) {
    char *dir_copy = strdup(fixture_dir);
    if (dir_copy == NULL) {
        return -1;
    }
    char *paths[] = { dir_copy, NULL };
    FTS64 *f = open_fn(paths, flags, NULL);
    if (f == NULL) {
        fprintf(stderr, "[%s] fts64_open failed: %s\n", ctx, strerror(errno));
        free(dir_copy);
        return -1;
    }

    int rc = 0;
    FTSENT64 *root = read_fn(f);
    if (root == NULL || root->fts_info != FTS_D) {
        fprintf(stderr, "[%s] root fts64_read failed (info=%u)\n",
                ctx, root != NULL ? (unsigned)root->fts_info : 999U);
        rc = -1;
        goto out;
    }

    FTSENT64 *child = children_fn(f, 0);
    if (child == NULL) {
        fprintf(stderr, "[%s] fts64_children(f, 0) returned NULL\n", ctx);
        rc = -1;
        goto out;
    }

    int seen[NUM_FIXTURE_CHILDREN] = { 0 };
    for (FTSENT64 *p = child; p != NULL; p = p->fts_link) {
        struct stat st_conv;
        const struct stat *sp = NULL;
        if (p->fts_statp != NULL) {
            memset(&st_conv, 0, sizeof(st_conv));
            st_conv.st_ino = (ino_t)p->fts_statp->st_ino;
            st_conv.st_mode = p->fts_statp->st_mode;
            st_conv.st_size = (off_t)p->fts_statp->st_size;
            sp = &st_conv;
        }
        if (verify_physical_entry(ctx, p->fts_name, p->fts_info, sp,
                                  exp, seen) != 0) {
            rc = -1;
            goto out;
        }
    }
    if (verify_seen_all(ctx, seen) != 0) {
        rc = -1;
        goto out;
    }

    if (check_nested) {
        bool found_subdir = false;
        FTSENT64 *ent;
        while ((ent = read_fn(f)) != NULL) {
            if (ent->fts_level == 1 && ent->fts_info == FTS_D &&
                strcmp(ent->fts_name, "subdir") == 0) {
                found_subdir = true;
                FTSENT64 *nc = children_fn(f, 0);
                if (nc == NULL || strcmp(nc->fts_name, "nested.txt") != 0 ||
                    nc->fts_link != NULL || nc->fts_info != FTS_F ||
                    nc->fts_statp == NULL ||
                    (off_t)nc->fts_statp->st_size != EXPECTED_NESTED_SIZE ||
                    (ino_t)nc->fts_statp->st_ino != exp->nested.st_ino) {
                    fprintf(stderr,
                            "[%s] nested64 subdir/nested.txt mismatch (info=%u size=%lld)\n",
                            ctx, nc != NULL ? (unsigned)nc->fts_info : 999U,
                            (nc != NULL && nc->fts_statp != NULL)
                                ? (long long)nc->fts_statp->st_size
                                : -1LL);
                    rc = -1;
                    goto out;
                }
                break;
            }
        }
        if (!found_subdir) {
            fprintf(stderr, "[%s] failed to descend into subdir via fts64_read\n", ctx);
            rc = -1;
            goto out;
        }
    }

out:
    if (close_fn(f) != 0 && rc == 0) {
        fprintf(stderr, "[%s] fts64_close failed: %s\n", ctx, strerror(errno));
        rc = -1;
    }
    free(dir_copy);
    return rc;
}

static int load_libc_fts_syms(void **out_handle,
                              fts_open_fn *open32, fts_read_fn *read32,
                              fts_children_fn *child32, fts_close_fn *close32,
                              fts64_open_fn *open64, fts64_read_fn *read64,
                              fts64_children_fn *child64, fts64_close_fn *close64) {
    void *h = dlopen("libc.so.6", RTLD_LAZY);
    if (h == NULL) {
        fprintf(stderr, "dlopen(libc.so.6) failed: %s\n", dlerror());
        return -1;
    }

    void *s_open32 = dlsym(h, "fts_open");
    void *s_read32 = dlsym(h, "fts_read");
    void *s_child32 = dlsym(h, "fts_children");
    void *s_close32 = dlsym(h, "fts_close");
    void *s_open64 = dlsym(h, "fts64_open");
    void *s_read64 = dlsym(h, "fts64_read");
    void *s_child64 = dlsym(h, "fts64_children");
    void *s_close64 = dlsym(h, "fts64_close");

    if (!s_open32 || !s_read32 || !s_child32 || !s_close32 ||
        !s_open64 || !s_read64 || !s_child64 || !s_close64) {
        fprintf(stderr, "dlsym failed for one or more fts symbols: %s\n", dlerror());
        dlclose(h);
        return -1;
    }

    memcpy(open32, &s_open32, sizeof(*open32));
    memcpy(read32, &s_read32, sizeof(*read32));
    memcpy(child32, &s_child32, sizeof(*child32));
    memcpy(close32, &s_close32, sizeof(*close32));
    memcpy(open64, &s_open64, sizeof(*open64));
    memcpy(read64, &s_read64, sizeof(*read64));
    memcpy(child64, &s_child64, sizeof(*child64));
    memcpy(close64, &s_close64, sizeof(*close64));
    *out_handle = h;
    return 0;
}

static int test_c1(const char *fixture_dir) {
    struct expected_stats exp;
    if (load_expected_stats(fixture_dir, &exp) != 0) {
        return 1;
    }
    return run_physical_check_32("C1:direct-fts_open", fixture_dir,
                                 FTS_PHYSICAL, true, &exp,
                                 fts_open, fts_read, fts_children, fts_close) == 0
               ? 0
               : 1;
}

static int test_c2(const char *fixture_dir) {
    struct expected_stats exp;
    if (load_expected_stats(fixture_dir, &exp) != 0) {
        return 1;
    }
    return run_physical_check_64("C2:direct-fts64_open", fixture_dir,
                                 FTS_PHYSICAL, true, &exp,
                                 fts64_open, fts64_read, fts64_children,
                                 fts64_close) == 0
               ? 0
               : 1;
}

static int test_c3(const char *fixture_dir) {
    struct expected_stats exp;
    if (load_expected_stats(fixture_dir, &exp) != 0) {
        return 1;
    }

    void *h = NULL;
    fts_open_fn open32;
    fts_read_fn read32;
    fts_children_fn child32;
    fts_close_fn close32;
    fts64_open_fn open64;
    fts64_read_fn read64;
    fts64_children_fn child64;
    fts64_close_fn close64;

    if (load_libc_fts_syms(&h, &open32, &read32, &child32, &close32,
                           &open64, &read64, &child64, &close64) != 0) {
        return 1;
    }

    int rc = 0;
    if (dlsym(h, "uvcs_nonexistent_symbol_sentinel_xyz") != NULL) {
        fprintf(stderr, "[C3:dlsym] unknown symbol unexpectedly returned non-NULL\n");
        rc = 1;
    }
    if (rc == 0 &&
        run_physical_check_32("C3:dlsym-fts_open", fixture_dir,
                              FTS_PHYSICAL, true, &exp,
                              open32, read32, child32, close32) != 0) {
        rc = 1;
    }
    if (rc == 0 &&
        run_physical_check_64("C3:dlsym-fts64_open", fixture_dir,
                              FTS_PHYSICAL, true, &exp,
                              open64, read64, child64, close64) != 0) {
        rc = 1;
    }

    dlclose(h);
    return rc;
}

static int verify_all_nsok_32(const char *ctx, const char *fixture_dir, int opts,
                              fts_open_fn open_fn, fts_read_fn read_fn,
                              fts_children_fn children_fn, fts_close_fn close_fn) {
    char *dir_copy = strdup(fixture_dir);
    if (dir_copy == NULL) {
        return -1;
    }
    char *paths[] = { dir_copy, NULL };
    FTS *f = open_fn(paths, opts, NULL);
    if (f == NULL) {
        fprintf(stderr, "[%s] fts_open failed: %s\n", ctx, strerror(errno));
        free(dir_copy);
        return -1;
    }

    int rc = 0;
    FTSENT *root = read_fn(f);
    if (root == NULL) {
        fprintf(stderr, "[%s] root fts_read returned NULL\n", ctx);
        rc = -1;
        goto out;
    }
    FTSENT *c = children_fn(f, 0);
    if (c == NULL) {
        fprintf(stderr, "[%s] fts_children returned NULL\n", ctx);
        rc = -1;
        goto out;
    }

    int count = 0;
    for (FTSENT *p = c; p != NULL; p = p->fts_link) {
        count++;
        if (p->fts_info != FTS_NSOK) {
            fprintf(stderr,
                    "[%s] child '%s' got fts_info=%u, expected FTS_NSOK (%u)\n",
                    ctx, p->fts_name, (unsigned)p->fts_info, (unsigned)FTS_NSOK);
            rc = -1;
            goto out;
        }
    }
    if (count != NUM_FIXTURE_CHILDREN) {
        fprintf(stderr, "[%s] expected %d children, got %d\n",
                ctx, NUM_FIXTURE_CHILDREN, count);
        rc = -1;
    }

out:
    close_fn(f);
    free(dir_copy);
    return rc;
}

static int verify_all_nsok_64(const char *ctx, const char *fixture_dir, int opts,
                              fts64_open_fn open_fn, fts64_read_fn read_fn,
                              fts64_children_fn children_fn,
                              fts64_close_fn close_fn) {
    char *dir_copy = strdup(fixture_dir);
    if (dir_copy == NULL) {
        return -1;
    }
    char *paths[] = { dir_copy, NULL };
    FTS64 *f = open_fn(paths, opts, NULL);
    if (f == NULL) {
        fprintf(stderr, "[%s] fts64_open failed: %s\n", ctx, strerror(errno));
        free(dir_copy);
        return -1;
    }

    int rc = 0;
    FTSENT64 *root = read_fn(f);
    if (root == NULL) {
        fprintf(stderr, "[%s] root fts64_read returned NULL\n", ctx);
        rc = -1;
        goto out;
    }
    FTSENT64 *c = children_fn(f, 0);
    if (c == NULL) {
        fprintf(stderr, "[%s] fts64_children returned NULL\n", ctx);
        rc = -1;
        goto out;
    }

    int count = 0;
    for (FTSENT64 *p = c; p != NULL; p = p->fts_link) {
        count++;
        if (p->fts_info != FTS_NSOK) {
            fprintf(stderr,
                    "[%s] child '%s' got fts_info=%u, expected FTS_NSOK (%u)\n",
                    ctx, p->fts_name, (unsigned)p->fts_info, (unsigned)FTS_NSOK);
            rc = -1;
            goto out;
        }
    }
    if (count != NUM_FIXTURE_CHILDREN) {
        fprintf(stderr, "[%s] expected %d children, got %d\n",
                ctx, NUM_FIXTURE_CHILDREN, count);
        rc = -1;
    }

out:
    close_fn(f);
    free(dir_copy);
    return rc;
}

static int test_c4(const char *fixture_dir) {
    struct expected_stats exp;
    if (load_expected_stats(fixture_dir, &exp) != 0) {
        return 1;
    }

    /* Precondition: confirm the shim is actually active in this process so a
     * no-op stub cannot produce a false green on opt-in flag preservation. */
    if (run_physical_check_32("C4:shim-active-precondition", fixture_dir,
                              FTS_PHYSICAL, false, &exp,
                              fts_open, fts_read, fts_children, fts_close) != 0) {
        fprintf(stderr, "[C4] precondition failed: shim is not active\n");
        return 1;
    }

    if (verify_all_nsok_32("C4:direct-fts_open-NOSTAT", fixture_dir,
                           FTS_PHYSICAL | FTS_NOSTAT,
                           fts_open, fts_read, fts_children, fts_close) != 0) {
        return 1;
    }
    if (verify_all_nsok_32("C4:direct-fts_open-DEFER_STAT", fixture_dir,
                           FTS_PHYSICAL | FTS_DEFER_STAT,
                           fts_open, fts_read, fts_children, fts_close) != 0) {
        return 1;
    }
    if (verify_all_nsok_64("C4:direct-fts64_open-NOSTAT", fixture_dir,
                           FTS_PHYSICAL | FTS_NOSTAT,
                           fts64_open, fts64_read, fts64_children,
                           fts64_close) != 0) {
        return 1;
    }
    if (verify_all_nsok_64("C4:direct-fts64_open-DEFER_STAT", fixture_dir,
                           FTS_PHYSICAL | FTS_DEFER_STAT,
                           fts64_open, fts64_read, fts64_children,
                           fts64_close) != 0) {
        return 1;
    }

    void *h = NULL;
    fts_open_fn open32;
    fts_read_fn read32;
    fts_children_fn child32;
    fts_close_fn close32;
    fts64_open_fn open64;
    fts64_read_fn read64;
    fts64_children_fn child64;
    fts64_close_fn close64;
    if (load_libc_fts_syms(&h, &open32, &read32, &child32, &close32,
                           &open64, &read64, &child64, &close64) != 0) {
        return 1;
    }

    int rc = 0;
    if (verify_all_nsok_32("C4:dlsym-fts_open-NOSTAT", fixture_dir,
                           FTS_PHYSICAL | FTS_NOSTAT,
                           open32, read32, child32, close32) != 0 ||
        verify_all_nsok_32("C4:dlsym-fts_open-DEFER_STAT", fixture_dir,
                           FTS_PHYSICAL | FTS_DEFER_STAT,
                           open32, read32, child32, close32) != 0 ||
        verify_all_nsok_64("C4:dlsym-fts64_open-NOSTAT", fixture_dir,
                           FTS_PHYSICAL | FTS_NOSTAT,
                           open64, read64, child64, close64) != 0 ||
        verify_all_nsok_64("C4:dlsym-fts64_open-DEFER_STAT", fixture_dir,
                           FTS_PHYSICAL | FTS_DEFER_STAT,
                           open64, read64, child64, close64) != 0) {
        rc = 1;
    }

    dlclose(h);
    return rc;
}

static int run_logical_check_32(const char *ctx, const char *fixture_dir,
                                const struct expected_stats *exp,
                                fts_open_fn open_fn, fts_read_fn read_fn,
                                fts_children_fn children_fn,
                                fts_close_fn close_fn) {
    char *dir_copy = strdup(fixture_dir);
    if (dir_copy == NULL) {
        return -1;
    }
    char *paths[] = { dir_copy, NULL };
    FTS *f = open_fn(paths, FTS_LOGICAL, NULL);
    if (f == NULL) {
        fprintf(stderr, "[%s] fts_open(FTS_LOGICAL) failed: %s\n",
                ctx, strerror(errno));
        free(dir_copy);
        return -1;
    }

    int rc = 0;
    FTSENT *root = read_fn(f);
    if (root == NULL || root->fts_info != FTS_D) {
        fprintf(stderr, "[%s] root fts_read failed\n", ctx);
        rc = -1;
        goto out;
    }
    FTSENT *c = children_fn(f, 0);
    if (c == NULL) {
        fprintf(stderr, "[%s] fts_children returned NULL\n", ctx);
        rc = -1;
        goto out;
    }

    int seen[NUM_FIXTURE_CHILDREN] = { 0 };
    for (FTSENT *p = c; p != NULL; p = p->fts_link) {
        if (verify_logical_entry(ctx, p->fts_name, p->fts_info, p->fts_statp,
                                 exp, seen) != 0) {
            rc = -1;
            goto out;
        }
    }
    if (verify_seen_all(ctx, seen) != 0) {
        rc = -1;
    }

out:
    close_fn(f);
    free(dir_copy);
    return rc;
}

static int run_logical_check_64(const char *ctx, const char *fixture_dir,
                                const struct expected_stats *exp,
                                fts64_open_fn open_fn, fts64_read_fn read_fn,
                                fts64_children_fn children_fn,
                                fts64_close_fn close_fn) {
    char *dir_copy = strdup(fixture_dir);
    if (dir_copy == NULL) {
        return -1;
    }
    char *paths[] = { dir_copy, NULL };
    FTS64 *f = open_fn(paths, FTS_LOGICAL, NULL);
    if (f == NULL) {
        fprintf(stderr, "[%s] fts64_open(FTS_LOGICAL) failed: %s\n",
                ctx, strerror(errno));
        free(dir_copy);
        return -1;
    }

    int rc = 0;
    FTSENT64 *root = read_fn(f);
    if (root == NULL || root->fts_info != FTS_D) {
        fprintf(stderr, "[%s] root fts64_read failed\n", ctx);
        rc = -1;
        goto out;
    }
    FTSENT64 *c = children_fn(f, 0);
    if (c == NULL) {
        fprintf(stderr, "[%s] fts64_children returned NULL\n", ctx);
        rc = -1;
        goto out;
    }

    int seen[NUM_FIXTURE_CHILDREN] = { 0 };
    for (FTSENT64 *p = c; p != NULL; p = p->fts_link) {
        struct stat st_conv;
        const struct stat *sp = NULL;
        if (p->fts_statp != NULL) {
            memset(&st_conv, 0, sizeof(st_conv));
            st_conv.st_ino = (ino_t)p->fts_statp->st_ino;
            st_conv.st_mode = p->fts_statp->st_mode;
            st_conv.st_size = (off_t)p->fts_statp->st_size;
            sp = &st_conv;
        }
        if (verify_logical_entry(ctx, p->fts_name, p->fts_info, sp,
                                 exp, seen) != 0) {
            rc = -1;
            goto out;
        }
    }
    if (verify_seen_all(ctx, seen) != 0) {
        rc = -1;
    }

out:
    close_fn(f);
    free(dir_copy);
    return rc;
}

static int test_c5(const char *fixture_dir) {
    struct expected_stats exp;
    if (load_expected_stats(fixture_dir, &exp) != 0) {
        return 1;
    }

    if (run_logical_check_32("C5:direct-fts_open-LOGICAL", fixture_dir, &exp,
                             fts_open, fts_read, fts_children, fts_close) != 0) {
        return 1;
    }
    if (run_logical_check_64("C5:direct-fts64_open-LOGICAL", fixture_dir, &exp,
                             fts64_open, fts64_read, fts64_children,
                             fts64_close) != 0) {
        return 1;
    }

    void *h = NULL;
    fts_open_fn open32;
    fts_read_fn read32;
    fts_children_fn child32;
    fts_close_fn close32;
    fts64_open_fn open64;
    fts64_read_fn read64;
    fts64_children_fn child64;
    fts64_close_fn close64;
    if (load_libc_fts_syms(&h, &open32, &read32, &child32, &close32,
                           &open64, &read64, &child64, &close64) != 0) {
        return 1;
    }

    int rc = 0;
    if (run_logical_check_32("C5:dlsym-fts_open-LOGICAL", fixture_dir, &exp,
                             open32, read32, child32, close32) != 0 ||
        run_logical_check_64("C5:dlsym-fts64_open-LOGICAL", fixture_dir, &exp,
                             open64, read64, child64, close64) != 0) {
        rc = 1;
    }

    dlclose(h);
    return rc;
}

static atomic_int g_cmp_calls = 0;

static int reverse_compar_32(const FTSENT **a, const FTSENT **b) {
    atomic_fetch_add(&g_cmp_calls, 1);
    return strcmp((*b)->fts_name, (*a)->fts_name);
}

static int forward_compar_32(const FTSENT **a, const FTSENT **b) {
    atomic_fetch_add(&g_cmp_calls, 1);
    return strcmp((*a)->fts_name, (*b)->fts_name);
}

static int reverse_compar_64(const FTSENT64 **a, const FTSENT64 **b) {
    atomic_fetch_add(&g_cmp_calls, 1);
    return strcmp((*b)->fts_name, (*a)->fts_name);
}

static int check_compar_order_32(const char *ctx, const char *fixture_dir,
                                 int (*cmp)(const FTSENT **, const FTSENT **),
                                 const char *const expected_order[NUM_FIXTURE_CHILDREN],
                                 const struct expected_stats *exp,
                                 fts_open_fn open_fn, fts_read_fn read_fn,
                                 fts_children_fn children_fn,
                                 fts_close_fn close_fn) {
    char *dir_copy = strdup(fixture_dir);
    if (dir_copy == NULL) {
        return -1;
    }
    char *paths[] = { dir_copy, NULL };
    atomic_store(&g_cmp_calls, 0);

    FTS *f = open_fn(paths, FTS_PHYSICAL, cmp);
    if (f == NULL) {
        fprintf(stderr, "[%s] fts_open failed: %s\n", ctx, strerror(errno));
        free(dir_copy);
        return -1;
    }

    int rc = 0;
    FTSENT *root = read_fn(f);
    if (root == NULL) {
        fprintf(stderr, "[%s] root fts_read returned NULL\n", ctx);
        rc = -1;
        goto out;
    }
    FTSENT *c = children_fn(f, 0);
    if (c == NULL) {
        fprintf(stderr, "[%s] fts_children returned NULL\n", ctx);
        rc = -1;
        goto out;
    }

    if (atomic_load(&g_cmp_calls) == 0) {
        fprintf(stderr, "[%s] custom comparator was never invoked (overwritten?)\n",
                ctx);
        rc = -1;
        goto out;
    }

    int idx = 0;
    int seen[NUM_FIXTURE_CHILDREN] = { 0 };
    for (FTSENT *p = c; p != NULL; p = p->fts_link, idx++) {
        if (idx >= NUM_FIXTURE_CHILDREN) {
            fprintf(stderr, "[%s] too many children (>%d)\n",
                    ctx, NUM_FIXTURE_CHILDREN);
            rc = -1;
            goto out;
        }
        if (strcmp(p->fts_name, expected_order[idx]) != 0) {
            fprintf(stderr,
                    "[%s] order mismatch at index %d: got '%s', expected '%s'\n",
                    ctx, idx, p->fts_name, expected_order[idx]);
            rc = -1;
            goto out;
        }
        if (verify_physical_entry(ctx, p->fts_name, p->fts_info, p->fts_statp,
                                  exp, seen) != 0) {
            rc = -1;
            goto out;
        }
    }
    if (idx != NUM_FIXTURE_CHILDREN) {
        fprintf(stderr, "[%s] expected %d children, got %d\n",
                ctx, NUM_FIXTURE_CHILDREN, idx);
        rc = -1;
    }

out:
    close_fn(f);
    free(dir_copy);
    return rc;
}

static int check_compar_order_64(const char *ctx, const char *fixture_dir,
                                 int (*cmp)(const FTSENT64 **, const FTSENT64 **),
                                 const char *const expected_order[NUM_FIXTURE_CHILDREN],
                                 fts64_open_fn open_fn, fts64_read_fn read_fn,
                                 fts64_children_fn children_fn,
                                 fts64_close_fn close_fn) {
    char *dir_copy = strdup(fixture_dir);
    if (dir_copy == NULL) {
        return -1;
    }
    char *paths[] = { dir_copy, NULL };
    atomic_store(&g_cmp_calls, 0);

    FTS64 *f = open_fn(paths, FTS_PHYSICAL, cmp);
    if (f == NULL) {
        fprintf(stderr, "[%s] fts64_open failed: %s\n", ctx, strerror(errno));
        free(dir_copy);
        return -1;
    }

    int rc = 0;
    FTSENT64 *root = read_fn(f);
    if (root == NULL) {
        rc = -1;
        goto out;
    }
    FTSENT64 *c = children_fn(f, 0);
    if (c == NULL) {
        rc = -1;
        goto out;
    }
    if (atomic_load(&g_cmp_calls) == 0) {
        fprintf(stderr, "[%s] custom 64-bit comparator was never invoked\n", ctx);
        rc = -1;
        goto out;
    }

    int idx = 0;
    for (FTSENT64 *p = c; p != NULL; p = p->fts_link, idx++) {
        if (idx >= NUM_FIXTURE_CHILDREN ||
            strcmp(p->fts_name, expected_order[idx]) != 0) {
            fprintf(stderr, "[%s] 64-bit order mismatch at %d: got '%s'\n",
                    ctx, idx, p->fts_name);
            rc = -1;
            goto out;
        }
    }
    if (idx != NUM_FIXTURE_CHILDREN) {
        rc = -1;
    }

out:
    close_fn(f);
    free(dir_copy);
    return rc;
}

static int test_c6(const char *fixture_dir) {
    static const char *const rev_order[NUM_FIXTURE_CHILDREN] = {
        "subdir", "reg.txt", "link_to_file", "link_to_dir", "dangling_link"
    };
    static const char *const fwd_order[NUM_FIXTURE_CHILDREN] = {
        "dangling_link", "link_to_dir", "link_to_file", "reg.txt", "subdir"
    };

    struct expected_stats exp;
    if (load_expected_stats(fixture_dir, &exp) != 0) {
        return 1;
    }

    /* Precondition: confirm the shim is active in this process so a no-op stub
     * cannot produce a false green on comparator preservation. */
    if (run_physical_check_32("C6:shim-active-precondition", fixture_dir,
                              FTS_PHYSICAL, false, &exp,
                              fts_open, fts_read, fts_children, fts_close) != 0) {
        fprintf(stderr, "[C6] precondition failed: shim is not active\n");
        return 1;
    }

    if (check_compar_order_32("C6:direct-reverse-compar", fixture_dir,
                              reverse_compar_32, rev_order, &exp,
                              fts_open, fts_read, fts_children, fts_close) != 0) {
        return 1;
    }
    if (check_compar_order_32("C6:direct-forward-compar", fixture_dir,
                              forward_compar_32, fwd_order, &exp,
                              fts_open, fts_read, fts_children, fts_close) != 0) {
        return 1;
    }
    if (check_compar_order_64("C6:direct-fts64-reverse-compar", fixture_dir,
                              reverse_compar_64, rev_order,
                              fts64_open, fts64_read, fts64_children,
                              fts64_close) != 0) {
        return 1;
    }

    void *h = NULL;
    fts_open_fn open32;
    fts_read_fn read32;
    fts_children_fn child32;
    fts_close_fn close32;
    fts64_open_fn open64;
    fts64_read_fn read64;
    fts64_children_fn child64;
    fts64_close_fn close64;
    if (load_libc_fts_syms(&h, &open32, &read32, &child32, &close32,
                           &open64, &read64, &child64, &close64) != 0) {
        return 1;
    }

    int rc = 0;
    if (check_compar_order_32("C6:dlsym-reverse-compar", fixture_dir,
                              reverse_compar_32, rev_order, &exp,
                              open32, read32, child32, close32) != 0 ||
        check_compar_order_64("C6:dlsym-fts64-reverse-compar", fixture_dir,
                              reverse_compar_64, rev_order,
                              open64, read64, child64, close64) != 0) {
        rc = 1;
    }

    dlclose(h);
    return rc;
}

struct mt_arg {
    int tid;
    const char *fixture_dir;
    const struct expected_stats *exp;
    pthread_barrier_t *barrier;
    atomic_int *errors;
    atomic_int *completed;
};

static void *mt_worker(void *raw) {
    struct mt_arg *arg = (struct mt_arg *)raw;
    int wait_rc = pthread_barrier_wait(arg->barrier);
    if (wait_rc != 0 && wait_rc != PTHREAD_BARRIER_SERIAL_THREAD) {
        atomic_fetch_add(arg->errors, 1);
        return NULL;
    }

    for (int i = 0; i < MT_ITERS_PER_THREAD; i++) {
        void *h = NULL;
        fts_open_fn open32;
        fts_read_fn read32;
        fts_children_fn child32;
        fts_close_fn close32;
        fts64_open_fn open64;
        fts64_read_fn read64;
        fts64_children_fn child64;
        fts64_close_fn close64;

        if (load_libc_fts_syms(&h, &open32, &read32, &child32, &close32,
                               &open64, &read64, &child64, &close64) != 0) {
            atomic_fetch_add(arg->errors, 1);
            return NULL;
        }

        int rc;
        if (((arg->tid + i) & 1) == 0) {
            rc = run_physical_check_32("C7:mt-dlsym-fts_open", arg->fixture_dir,
                                       FTS_PHYSICAL | FTS_NOCHDIR, false,
                                       arg->exp, open32, read32, child32, close32);
        } else {
            rc = run_physical_check_64("C7:mt-dlsym-fts64_open", arg->fixture_dir,
                                       FTS_PHYSICAL | FTS_NOCHDIR, false,
                                       arg->exp, open64, read64, child64, close64);
        }

        dlclose(h);
        if (rc != 0) {
            atomic_fetch_add(arg->errors, 1);
            return NULL;
        }
        atomic_fetch_add(arg->completed, 1);
    }

    return NULL;
}

static int test_c7(const char *fixture_dir) {
    struct expected_stats exp;
    if (load_expected_stats(fixture_dir, &exp) != 0) {
        return 1;
    }

    pthread_barrier_t barrier;
    if (pthread_barrier_init(&barrier, NULL, MT_THREADS) != 0) {
        fprintf(stderr, "[C7] pthread_barrier_init failed\n");
        return 1;
    }

    atomic_int errors = 0;
    atomic_int completed = 0;
    pthread_t threads[MT_THREADS];
    struct mt_arg args[MT_THREADS];

    for (int t = 0; t < MT_THREADS; t++) {
        args[t].tid = t;
        args[t].fixture_dir = fixture_dir;
        args[t].exp = &exp;
        args[t].barrier = &barrier;
        args[t].errors = &errors;
        args[t].completed = &completed;
        if (pthread_create(&threads[t], NULL, mt_worker, &args[t]) != 0) {
            fprintf(stderr, "[C7] pthread_create(%d) failed\n", t);
            pthread_barrier_destroy(&barrier);
            return 1;
        }
    }

    for (int t = 0; t < MT_THREADS; t++) {
        pthread_join(threads[t], NULL);
    }
    pthread_barrier_destroy(&barrier);

    int err_count = atomic_load(&errors);
    int ok_count = atomic_load(&completed);
    int expected_total = MT_THREADS * MT_ITERS_PER_THREAD;
    if (err_count != 0 || ok_count != expected_total) {
        fprintf(stderr, "[C7] completed %d/%d iterations with %d errors\n",
                ok_count, expected_total, err_count);
        return 1;
    }
    return 0;
}

static int test_c8_child(const char *expected_preload, int expect_a,
                         int expect_b, const char *alt_expected) {
    const char *actual = getenv("LD_PRELOAD");
    int rc = 0;

    if (strcmp(expected_preload, "<UNSET>") == 0) {
        if (actual != NULL && actual[0] != '\0') {
            fprintf(stderr,
                    "[C8-child] expected LD_PRELOAD unset/empty, got '%s'\n",
                    actual);
            rc = 1;
        }
    } else {
        bool match = (actual != NULL && strcmp(actual, expected_preload) == 0);
        if (!match && alt_expected != NULL && actual != NULL) {
            match = (strcmp(actual, alt_expected) == 0);
        }
        if (!match) {
            fprintf(stderr,
                    "[C8-child] LD_PRELOAD mismatch: got '%s', expected '%s'%s%s\n",
                    actual != NULL ? actual : "<UNSET>", expected_preload,
                    alt_expected != NULL ? " or " : "",
                    alt_expected != NULL ? alt_expected : "");
            rc = 1;
        }
    }

    if (is_dso_loaded("libuvcs_fts_fix.so")) {
        fprintf(stderr,
                "[C8-child] libuvcs_fts_fix.so leaked into exec'd child address space\n");
        rc = 1;
    }

    bool got_a = has_symbol("uvcs_test_dummy_a_marker");
    bool got_b = has_symbol("uvcs_test_dummy_b_marker");
    if ((expect_a != 0) != got_a) {
        fprintf(stderr,
                "[C8-child] libdummy_a.so loaded=%d, expected=%d\n",
                got_a ? 1 : 0, expect_a ? 1 : 0);
        rc = 1;
    }
    if ((expect_b != 0) != got_b) {
        fprintf(stderr,
                "[C8-child] libdummy_b.so loaded=%d, expected=%d\n",
                got_b ? 1 : 0, expect_b ? 1 : 0);
        rc = 1;
    }

    return rc;
}

static int test_c8_spawn(const char *self_path, const char *expected_preload,
                         const char *expect_a_str, const char *expect_b_str,
                         const char *alt_expected) {
    if (!is_dso_loaded("libuvcs_fts_fix.so")) {
        fprintf(stderr,
                "[C8-parent] libuvcs_fts_fix.so was NOT loaded in parent process\n");
        return 1;
    }

    pid_t pid = fork();
    if (pid < 0) {
        fprintf(stderr, "[C8-parent] fork failed: %s\n", strerror(errno));
        return 1;
    }
    if (pid == 0) {
        char *child_argv[7];
        int n = 0;
        child_argv[n++] = (char *)self_path;
        child_argv[n++] = (char *)"--c8-child";
        child_argv[n++] = (char *)expected_preload;
        child_argv[n++] = (char *)expect_a_str;
        child_argv[n++] = (char *)expect_b_str;
        if (alt_expected != NULL) {
            child_argv[n++] = (char *)alt_expected;
        }
        child_argv[n] = NULL;
        execv(self_path, child_argv);
        fprintf(stderr, "[C8-parent] execv(%s) failed: %s\n",
                self_path, strerror(errno));
        _exit(127);
    }

    int status = 0;
    if (waitpid(pid, &status, 0) < 0) {
        fprintf(stderr, "[C8-parent] waitpid failed: %s\n", strerror(errno));
        return 1;
    }
    if (!WIFEXITED(status) || WEXITSTATUS(status) != 0) {
        fprintf(stderr, "[C8-parent] child failed (exited=%d code=%d)\n",
                WIFEXITED(status) ? 1 : 0,
                WIFEXITED(status) ? WEXITSTATUS(status) : -1);
        return 1;
    }
    return 0;
}

static int parse_bool_flag(const char *s, int *out) {
    if (strcmp(s, "0") == 0) {
        *out = 0;
        return 0;
    }
    if (strcmp(s, "1") == 0) {
        *out = 1;
        return 0;
    }
    return -1;
}

static int test_c12_chain(int argc, char **argv) {
    if (argc < 8) {
        fprintf(stderr, "[C12:%s] too few args (argc=%d)\n", argv[0], argc);
        return 2;
    }

    int expect_shim = 0;
    int expect_fts_fix = 0;
    int expect_dummy_a = 0;
    if (parse_bool_flag(argv[2], &expect_shim) != 0 ||
        parse_bool_flag(argv[3], &expect_fts_fix) != 0 ||
        parse_bool_flag(argv[7], &expect_dummy_a) != 0) {
        fprintf(stderr, "[C12:%s] invalid boolean flag argument\n", argv[0]);
        return 2;
    }

    const char *fixture_dir = argv[4];
    const char *expect_preload = argv[5];
    const char *expect_keep_for = argv[6];
    const char *proc_label = argv[0];
    int rc = 0;

    bool got_shim = is_dso_loaded("libuvcs_fts_fix.so");
    if ((expect_shim != 0) != got_shim) {
        fprintf(stderr,
                "[C12:%s] libuvcs_fts_fix.so loaded=%d, expected=%d\n",
                proc_label, got_shim ? 1 : 0, expect_shim);
        rc = 1;
    }

    bool got_dummy_a = has_symbol("uvcs_test_dummy_a_marker");
    if ((expect_dummy_a != 0) != got_dummy_a) {
        fprintf(stderr,
                "[C12:%s] libdummy_a.so loaded=%d, expected=%d\n",
                proc_label, got_dummy_a ? 1 : 0, expect_dummy_a);
        rc = 1;
    }

    const char *actual_lp = getenv("LD_PRELOAD");
    if (strcmp(expect_preload, "<UNSET>") == 0) {
        if (actual_lp != NULL && actual_lp[0] != '\0') {
            fprintf(stderr,
                    "[C12:%s] expected LD_PRELOAD unset/empty, got '%s'\n",
                    proc_label, actual_lp);
            rc = 1;
        }
    } else {
        if (actual_lp == NULL || strcmp(actual_lp, expect_preload) != 0) {
            fprintf(stderr,
                    "[C12:%s] LD_PRELOAD mismatch: got '%s', expected '%s'\n",
                    proc_label, actual_lp != NULL ? actual_lp : "<UNSET>",
                    expect_preload);
            rc = 1;
        }
    }

    const char *actual_kf = getenv("UVCS_FTS_FIX_KEEP_FOR");
    if (strcmp(expect_keep_for, "<UNSET>") == 0) {
        if (actual_kf != NULL) {
            fprintf(stderr,
                    "[C12:%s] expected UVCS_FTS_FIX_KEEP_FOR unset, got '%s'\n",
                    proc_label, actual_kf);
            rc = 1;
        }
    } else if (strcmp(expect_keep_for, "<UNSET_OR_EMPTY>") == 0) {
        if (actual_kf != NULL && actual_kf[0] != '\0') {
            fprintf(stderr,
                    "[C12:%s] expected UVCS_FTS_FIX_KEEP_FOR unset/empty, got '%s'\n",
                    proc_label, actual_kf);
            rc = 1;
        }
    } else {
        if (actual_kf == NULL || strcmp(actual_kf, expect_keep_for) != 0) {
            fprintf(stderr,
                    "[C12:%s] UVCS_FTS_FIX_KEEP_FOR mismatch: got '%s', expected '%s'\n",
                    proc_label, actual_kf != NULL ? actual_kf : "<UNSET>",
                    expect_keep_for);
            rc = 1;
        }
    }

    if (expect_fts_fix != 0) {
        if (strcmp(fixture_dir, "-") == 0) {
            fprintf(stderr, "[C12:%s] expect_fts_fix=1 requires fixture_dir\n",
                    proc_label);
            return 2;
        }
        struct expected_stats exp;
        if (load_expected_stats(fixture_dir, &exp) != 0) {
            rc = 1;
        } else {
            if (run_physical_check_32("C12:fts_open", fixture_dir, FTS_PHYSICAL,
                                      true, &exp, fts_open, fts_read,
                                      fts_children, fts_close) != 0) {
                rc = 1;
            }
            if (run_physical_check_64("C12:fts64_open", fixture_dir, FTS_PHYSICAL,
                                      true, &exp, fts64_open, fts64_read,
                                      fts64_children, fts64_close) != 0) {
                rc = 1;
            }
            if (test_c3(fixture_dir) != 0) {
                rc = 1;
            }
        }
    }

    if (rc != 0 || argc == 8) {
        return rc;
    }

    if (strcmp(argv[8], "--") != 0 || argc < 10) {
        fprintf(stderr, "[C12:%s] expected '-- <next_bin> ...' after arg 7\n",
                proc_label);
        return 2;
    }

    int child_argc = argc - 9;
    char **child_argv = calloc((size_t)child_argc + 1U, sizeof(*child_argv));
    if (child_argv == NULL) {
        fprintf(stderr, "[C12:%s] calloc failed\n", proc_label);
        return 1;
    }
    for (int i = 0; i < child_argc; i++) {
        child_argv[i] = argv[9 + i];
    }
    child_argv[child_argc] = NULL;

    pid_t pid = fork();
    if (pid < 0) {
        fprintf(stderr, "[C12:%s] fork failed: %s\n", proc_label,
                strerror(errno));
        free(child_argv);
        return 1;
    }
    if (pid == 0) {
        execv(child_argv[0], child_argv);
        fprintf(stderr, "[C12:%s] execv(%s) failed: %s\n", proc_label,
                child_argv[0], strerror(errno));
        _exit(127);
    }

    free(child_argv);
    int status = 0;
    if (waitpid(pid, &status, 0) < 0) {
        fprintf(stderr, "[C12:%s] waitpid failed: %s\n", proc_label,
                strerror(errno));
        return 1;
    }
    if (!WIFEXITED(status) || WEXITSTATUS(status) != 0) {
        fprintf(stderr, "[C12:%s] child '%s' failed (exited=%d code=%d)\n",
                proc_label, argv[9], WIFEXITED(status) ? 1 : 0,
                WIFEXITED(status) ? WEXITSTATUS(status) : -1);
        return 1;
    }
    return 0;
}

static void write_hex(FILE *fp, const char *s) {
    const unsigned char *p = (const unsigned char *)s;
    for (; *p != '\0'; p++) {
        fprintf(fp, "%02x", (unsigned)*p);
    }
}

static int run_fake_uvcs_bin(int argc, char **argv, const char *out_path) {
    const char *sentinel = getenv("UVCS_TEST_SENTINEL");
    if (sentinel != NULL && sentinel[0] != '\0') {
        FILE *sf = fopen(sentinel, "w");
        if (sf != NULL) {
            fputs("executed\n", sf);
            fclose(sf);
        }
    }

    FILE *fp = fopen(out_path, "w");
    if (fp == NULL) {
        fprintf(stderr, "fake_uvcs_bin: fopen(%s) failed: %s\n",
                out_path, strerror(errno));
        return 1;
    }

    const char *lp = getenv("LD_PRELOAD");
    const char *kf = getenv("UVCS_FTS_FIX_KEEP_FOR");
    fprintf(fp, "SHIM_LOADED=%d\n", is_dso_loaded("libuvcs_fts_fix.so") ? 1 : 0);
    fprintf(fp, "DUMMY_A_LOADED=%d\n",
            has_symbol("uvcs_test_dummy_a_marker") ? 1 : 0);
    fprintf(fp, "DUMMY_B_LOADED=%d\n",
            has_symbol("uvcs_test_dummy_b_marker") ? 1 : 0);
    fprintf(fp, "LD_PRELOAD_SET=%d\n", lp != NULL ? 1 : 0);
    fprintf(fp, "LD_PRELOAD_VAL=%s\n", lp != NULL ? lp : "");
    fprintf(fp, "KEEP_FOR_SET=%d\n", kf != NULL ? 1 : 0);
    fprintf(fp, "KEEP_FOR_VAL=%s\n", kf != NULL ? kf : "");

    const char *fixture = getenv("UVCS_FAKE_FIXTURE");
    if (fixture != NULL && fixture[0] != '\0') {
        struct expected_stats exp;
        int fixed = 0;
        if (load_expected_stats(fixture, &exp) == 0 &&
            run_physical_check_32("fake-uvcs-bin", fixture, FTS_PHYSICAL,
                                  false, &exp, fts_open, fts_read,
                                  fts_children, fts_close) == 0) {
            fixed = 1;
        }
        fprintf(fp, "FTS_FIXED=%d\n", fixed);
    }

    fprintf(fp, "ARGC=%d\n", argc - 1);
    for (int i = 1; i < argc; i++) {
        fprintf(fp, "ARG_HEX_%d=", i);
        write_hex(fp, argv[i]);
        fputc('\n', fp);
    }

    if (fclose(fp) != 0) {
        fprintf(stderr, "fake_uvcs_bin: fclose failed\n");
        return 1;
    }
    return 0;
}

int main(int argc, char **argv) {
    const char *fake_out = getenv("UVCS_FAKE_BIN_OUT");
    if (fake_out != NULL && fake_out[0] != '\0') {
        return run_fake_uvcs_bin(argc, argv, fake_out);
    }

    if (argc < 3) {
        fprintf(stderr, "usage: %s --c1|--c2|--c3|--c4|--c5|--c6|--c7 <fixture> | "
                        "--c8-spawn ... | --c8-child ... | --c12-chain ...\n",
                argv[0]);
        return 2;
    }

    const char *mode = argv[1];
    if (strcmp(mode, "--c1") == 0) {
        return test_c1(argv[2]);
    }
    if (strcmp(mode, "--c2") == 0) {
        return test_c2(argv[2]);
    }
    if (strcmp(mode, "--c3") == 0) {
        return test_c3(argv[2]);
    }
    if (strcmp(mode, "--c4") == 0) {
        return test_c4(argv[2]);
    }
    if (strcmp(mode, "--c5") == 0) {
        return test_c5(argv[2]);
    }
    if (strcmp(mode, "--c6") == 0) {
        return test_c6(argv[2]);
    }
    if (strcmp(mode, "--c7") == 0) {
        return test_c7(argv[2]);
    }
    if (strcmp(mode, "--c8-spawn") == 0 && (argc == 6 || argc == 7)) {
        return test_c8_spawn(argv[2], argv[3], argv[4], argv[5],
                             argc == 7 ? argv[6] : NULL);
    }
    if (strcmp(mode, "--c8-child") == 0 && (argc == 5 || argc == 6)) {
        return test_c8_child(argv[2], atoi(argv[3]), atoi(argv[4]),
                             argc == 6 ? argv[5] : NULL);
    }
    if (strcmp(mode, "--c12-chain") == 0) {
        return test_c12_chain(argc, argv);
    }

    fprintf(stderr, "unknown mode or bad arguments: %s (argc=%d)\n", mode, argc);
    return 2;
}
