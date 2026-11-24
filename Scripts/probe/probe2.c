/*
 * probe2.c — 纯 C 全盘遍历基准: 复现 IndexService 的 open + getattrlistbulk 算法,
 * 只统计条目数与受限目录数, 不建索引。用于把 "文件系统层" 与 "Swift 索引层" 的耗时分开。
 */
#include <sys/attr.h>
#include <sys/stat.h>
#include <sys/vnode.h>
#include <fcntl.h>
#include <unistd.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <errno.h>
#include <time.h>

static double now_sec(void) {
    struct timespec ts; clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec + ts.tv_nsec / 1e9;
}

#define MAX_DEPTH 4096
static char buf[1 << 20];

struct item { char path[4096]; };

static struct item stack[MAX_DEPTH];
static int sp = 0;

static long total_entries = 0;
static long total_dirs = 0;
static long restricted = 0;
static double t_open = 0, t_bulk = 0;
static long n_open = 0, n_bulk = 0;

static int excluded_name(const char *n) {
    static const char *names[] = {".Trashes", ".Spotlight-V100", ".DocumentRevisions-V100",
        ".fseventsd", ".TemporaryItems", ".MobileBackups", NULL};
    for (int i = 0; names[i]; i++) if (strcmp(n, names[i]) == 0) return 1;
    return 0;
}

static int excluded_path(const char *p) {
    /* 前缀均为小写, 与 Swift 版 Exclusions.rootPrefixes 一致 (先 lowercased 再比较) */
    static const char *prefixes[] = {"/system/volumes", "/volumes", "/dev", "/home",
        "/net", "/cores", "/private/var/vm", "/private/var/folders", "/private/var/db",
        "/private/tmp", NULL};
    char lower[4096];
    size_t i = 0;
    for (; p[i] && i < 4095; i++) lower[i] = (char)tolower((unsigned char)p[i]);
    lower[i] = 0;
    for (int k = 0; prefixes[k]; k++) {
        size_t l = strlen(prefixes[k]);
        if (strncmp(lower, prefixes[k], l) == 0 && (lower[l] == '/' || lower[l] == 0)) return 1;
    }
    return 0;
}

int main(int argc, char **argv) {
    const char *root = argc > 1 ? argv[1] : "/";
    double t0 = now_sec();
    sp = 1;
    snprintf(stack[0].path, 4096, "%s", root);
    while (sp > 0) {
        char path[4096];
        memcpy(path, stack[--sp].path, 4096);

        double a = now_sec();
        int fd = open(path, O_RDONLY | O_DIRECTORY);
        t_open += now_sec() - a; n_open++;
        if (fd < 0) { restricted++; continue; }

        struct attrlist al;
        memset(&al, 0, sizeof(al));
        al.bitmapcount = ATTR_BIT_MAP_COUNT;
        al.commonattr = ATTR_CMN_RETURNED_ATTRS | ATTR_CMN_NAME | ATTR_CMN_OBJTYPE;
        al.fileattr = ATTR_FILE_DATALENGTH;
        al.dirattr = ATTR_DIR_DATALENGTH;

        while (1) {
            double b = now_sec();
            long n = getattrlistbulk(fd, &al, buf, sizeof(buf), 0);
            t_bulk += now_sec() - b; n_bulk++;
            if (n <= 0) break;
            unsigned char *p = (unsigned char *)buf;
            for (long i = 0; i < n; i++) {
                unsigned int reclen = *(unsigned int *)p;
                unsigned int off = *(unsigned int *)(p + 24);
                unsigned int len = *(unsigned int *)(p + 28);
                const char *name = (const char *)(p + 24 + off);
                unsigned int type = *(unsigned int *)(p + 32);
                (void)len;
                total_entries++;
                if (type == VDIR) {
                    total_dirs++;
                    if (!excluded_name(name)) {
                        if (sp < MAX_DEPTH) {
                            char *child = stack[sp].path;
                            if (strcmp(path, "/") == 0) snprintf(child, 4096, "/%s", name);
                            else snprintf(child, 4096, "%s/%s", path, name);
                            if (!excluded_path(child)) sp++;
                        }
                    }
                }
                p += reclen;
            }
        }
        close(fd);
    }
    double t = now_sec() - t0;
    printf("条目 %ld · 目录 %ld · 受限 %ld · 耗时 %.2fs (open合计 %.2fs/共%ld次, bulk合计 %.2fs/共%ld次)\n",
           total_entries, total_dirs, restricted, t, t_open, n_open, t_bulk, n_bulk);
    return 0;
}
