// Test-only Darwin interposition. Faults apply exclusively to the disposable inbox path.
#include <errno.h>
#include <fcntl.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

static int matches(const char *path) {
    const char *root = getenv("VT_FAULT_ROOT");
    if (path && strncmp(path, "/private/tmp/", 13) == 0) path += 8;
    if (root && strncmp(root, "/private/tmp/", 13) == 0) root += 8;
    return root && path && strncmp(path, root, strlen(root)) == 0;
}
static int fault(const char *operation, const char *path) {
    const char *stage = getenv("VT_FAULT_STAGE");
    if (!stage || strcmp(stage, operation) || !matches(path)) return 0;
    // Evidence that the injected path really ran; not a product diagnostic.
    const char *marker = "VT_IO_FAULT\n";
    write(STDERR_FILENO, marker, strlen(marker));
    errno = ENOSPC;
    return 1;
}
static int fd_fault(const char *operation, int fd) {
    char path[1024];
    return fcntl(fd, F_GETPATH, path) == 0 && strstr(path, ".part") && fault(operation, path);
}
static ssize_t test_write(int fd, const void *data, size_t size) {
    if (fd_fault("write", fd)) return -1;
    return write(fd, data, size);
}
static int test_fsync(int fd) {
    if (fd_fault("fsync", fd)) return -1;
    return fsync(fd);
}
static int test_link(const char *from, const char *to) {
    if (fault("link", to)) return -1;
    return link(from, to);
}
static int test_mkdir(const char *path, mode_t mode) {
    if (fault("mkdir", path)) return -1;
    return mkdir(path, mode);
}
static int test_mkdirat(int fd, const char *path, mode_t mode) {
    if (fault("mkdir", path)) return -1;
    return mkdirat(fd, path, mode);
}
#define INTERPOSE(replacement, original) \
    __attribute__((used)) static struct { const void *new_fn; const void *old_fn; } \
    pair_##original __attribute__((section("__DATA,__interpose"))) = \
        { (const void *)(replacement), (const void *)(original) };
INTERPOSE(test_write, write)
INTERPOSE(test_fsync, fsync)
INTERPOSE(test_link, link)
INTERPOSE(test_mkdir, mkdir)
INTERPOSE(test_mkdirat, mkdirat)
