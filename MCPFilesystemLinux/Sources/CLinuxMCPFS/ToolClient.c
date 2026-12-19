// SPDX-License-Identifier: Apache-2.0
#include "CLinuxMCPFS.h"
#include <linux/magic.h>
#include <sys/stat.h>
#include <sys/vfs.h>
#include <sys/xattr.h>
#include <sys/ioctl.h>
#include <fcntl.h>
#include <unistd.h>
#include <errno.h>

int mcpfs_open_tool(const char *path, int32_t *out) {
    if (!path || !out) return EINVAL;
    struct stat st;
    struct statfs fs;
    // Preflight without opening: a rejected resource must not fetch its data.
    // Recheck the opened descriptor; path checks alone are not authoritative.
    if (lstat(path, &st) < 0) return errno;
    if (S_ISLNK(st.st_mode)) return ELOOP;
    if (!S_ISREG(st.st_mode)) return ENOTTY;
    if (statfs(path, &fs) < 0) return errno;
    if (fs.f_type != FUSE_SUPER_MAGIC) return ENOTTY;
    ssize_t marker = lgetxattr(path, "user.mcp.name", NULL, 0);
    if (marker < 0) return errno;
    if (marker == 0 || marker > 65536) return ENOTTY;
    int fd = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK);
    if (fd < 0) return errno;
    int error = 0;
    if (fstat(fd, &st) < 0) error = errno;
    else if (!S_ISREG(st.st_mode)) error = ENOTTY;
    else if (fstatfs(fd, &fs) < 0) error = errno;
    else if (fs.f_type != FUSE_SUPER_MAGIC) error = ENOTTY;
    else {
        ssize_t size = fgetxattr(fd, "user.mcp.name", NULL, 0);
        if (size < 0) error = errno;
        else if (size == 0 || size > 65536) error = ENOTTY;
    }
    if (error) { close(fd); return error; }
    *out = fd; return 0;
}

int mcpfs_tool_ioctl(int32_t fd, uint32_t cmd, uint8_t *frame, size_t count, int32_t *status) {
    if (!status || fd < 0) return EINVAL;
    if (cmd == mcpfs_run_command()) {
        if (count != 0) return EINVAL;
        frame = NULL;
    } else if (cmd == mcpfs_append_command() || cmd == mcpfs_next_command()) {
        if (!frame || count != 4096) return EINVAL;
    } else return ENOTTY;
    int result = ioctl(fd, (unsigned long)cmd, frame);
    if (result < 0) return errno;
    *status = result; return 0;
}
