/*
 * probe.c — 验证 getattrlistbulk 的常量值与返回缓冲区的二进制布局。
 * 用法: probe <dir> [max_batches]
 */
#include <sys/attr.h>
#include <sys/stat.h>
#include <fcntl.h>
#include <unistd.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <errno.h>
#include <sys/vnode.h>

static void hexdump(const unsigned char *p, int n) {
    for (int b = 0; b < n; b++) {
        printf("%02x", p[b]);
        if (b % 8 == 7) printf(" ");
    }
    printf("\n");
}

int main(int argc, char **argv) {
    if (argc < 2) { fprintf(stderr, "usage: probe <dir>\n"); return 2; }

    printf("== constants ==\n");
    printf("ATTR_BIT_MAP_COUNT      = %d\n", ATTR_BIT_MAP_COUNT);
    printf("ATTR_CMN_RETURNED_ATTRS = 0x%08x\n", ATTR_CMN_RETURNED_ATTRS);
    printf("ATTR_CMN_NAME           = 0x%08x\n", ATTR_CMN_NAME);
    printf("ATTR_CMN_OBJTYPE        = 0x%08x\n", ATTR_CMN_OBJTYPE);
    printf("ATTR_CMN_CRTIME         = 0x%08x\n", ATTR_CMN_CRTIME);
    printf("ATTR_CMN_MODTIME        = 0x%08x\n", ATTR_CMN_MODTIME);
    printf("ATTR_CMN_OBJID          = 0x%08x\n", ATTR_CMN_OBJID);
    printf("ATTR_CMN_PAROBJID       = 0x%08x\n", ATTR_CMN_PAROBJID);
    printf("ATTR_FILE_DATALENGTH    = 0x%08x\n", ATTR_FILE_DATALENGTH);
    printf("ATTR_DIR_DATALENGTH     = 0x%08x\n", ATTR_DIR_DATALENGTH);
    printf("sizeof(attrlist)=%zu sizeof(attrreference_t)=%zu sizeof(timespec)=%zu\n",
           sizeof(struct attrlist), sizeof(attrreference_t), sizeof(struct timespec));
    printf("vnon=%d vreg=%d vdir=%d vblk=%d vchr=%d vlnk=%d vsock=%d vfifo=%d\n",
           VNON, VREG, VDIR, VBLK, VCHR, VLNK, VSOCK, VFIFO);

    const char *path = argv[1];
    int fd = open(path, O_RDONLY | O_CLOEXEC | O_DIRECTORY);
    if (fd < 0) { perror("open"); return 1; }

    struct attrlist al;
    memset(&al, 0, sizeof(al));
    al.bitmapcount = ATTR_BIT_MAP_COUNT;
    al.commonattr = ATTR_CMN_RETURNED_ATTRS | ATTR_CMN_NAME | ATTR_CMN_OBJTYPE
                  | ATTR_CMN_CRTIME | ATTR_CMN_MODTIME;
    al.fileattr = ATTR_FILE_DATALENGTH;
    al.dirattr  = ATTR_DIR_DATALENGTH;

    static char buf[1 << 20];
    int max_batches = (argc > 2) ? atoi(argv[2]) : 1000;
    long total = 0;
    for (int batch = 0; batch < max_batches; batch++) {
        long n = getattrlistbulk(fd, &al, buf, sizeof(buf), 0);
        if (n < 0) { printf("getattrlistbulk error: %s\n", strerror(errno)); break; }
        if (n == 0) { printf("batch %ld: n=0 (end of dir), errno=%d\n", total, errno); break; }
        printf("== batch %d: %ld entries ==\n", batch, n);
        unsigned char *p = (unsigned char *)buf;
        for (long i = 0; i < n; i++) {
            unsigned int reclen = *(unsigned int *)p;
            printf("rec[%ld] reclen=%u  hexdump(<=120B):\n", i, reclen);
            hexdump(p, reclen < 120 ? (int)reclen : 120);
            p += reclen;
            if ((uintptr_t)p & 3) printf("!! unaligned record pointer\n");
            total++;
        }
    }
    printf("total entries: %ld\n", total);
    close(fd);
    return 0;
}
