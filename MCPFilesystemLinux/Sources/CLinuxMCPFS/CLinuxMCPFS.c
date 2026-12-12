// SPDX-License-Identifier: Apache-2.0
#ifndef __linux__
#error "MCPFilesystemLinux requires Linux kernel headers"
#endif
#include "CLinuxMCPFS.h"
#include <linux/fuse.h>
#include <sys/ioctl.h>
#include <dirent.h>
#include <fcntl.h>
#include <string.h>
#include <errno.h>

uint32_t mcpfs_append_command(void) { return (uint32_t)_IOW('M', 0x70, char[4096]); }
uint32_t mcpfs_run_command(void) { return (uint32_t)_IO('M', 0x71); }
uint32_t mcpfs_next_command(void) { return (uint32_t)_IOR('M', 0x72, char[4096]); }
uint32_t mcpfs_dir_type(void) { return DT_DIR; }
uint32_t mcpfs_file_type(void) { return DT_REG; }
size_t mcpfs_dirent_size(size_t n) {
    if (n == 0 || n > 255) return 0;
    return FUSE_DIRENT_ALIGN(FUSE_NAME_OFFSET + n);
}
int mcpfs_encode_dirent(uint8_t *out, size_t capacity, uint64_t ino,
    uint64_t next_offset, uint32_t type, const uint8_t *name, size_t n) {
    size_t size = mcpfs_dirent_size(n);
    if (!size || !out || !name || capacity < size || !ino || !next_offset ||
        (type != DT_DIR && type != DT_REG) || memchr(name, 0, n) || memchr(name, '/', n)) return EINVAL;
    // memcpy rather than casting the caller's possibly unaligned byte buffer.
    struct fuse_dirent entry = { .ino = ino, .off = next_offset, .namelen = (uint32_t)n, .type = type };
    memset(out, 0, size);
    memcpy(out, &entry, FUSE_NAME_OFFSET);
    memcpy(out + FUSE_NAME_OFFSET, name, n);
    return 0;
}
int mcpfs_readonly_flags(int32_t flags) {
    return (flags & O_ACCMODE) == O_RDONLY && !(flags & (O_CREAT | O_EXCL | O_TRUNC | O_APPEND | O_DIRECTORY));
}

size_t mcpfs_reply_size(uint32_t kind) {
    switch (kind) {
    case MCPFS_ENTRY_REPLY: return sizeof(struct fuse_entry_out);
    case MCPFS_ATTR_REPLY: return sizeof(struct fuse_attr_out);
    case MCPFS_OPEN_REPLY: return sizeof(struct fuse_open_out);
    case MCPFS_IOCTL_REPLY: return sizeof(struct fuse_ioctl_out);
    default: return 0;
    }
}
int mcpfs_encode_attributes(uint8_t *out, size_t capacity, uint32_t kind,
    uint64_t ino, uint64_t size, uint32_t mode, uint32_t links, uint32_t uid, uint32_t gid) {
    if (!out || !ino || !links || capacity != mcpfs_reply_size(kind)) return EINVAL;
    struct fuse_attr attr = { .ino = ino, .size = size, .blocks = size / 512 + (size % 512 != 0),
        .mode = mode, .nlink = links, .uid = uid, .gid = gid, .blksize = 4096 };
    // Zero cache validity and synthetic zero timestamps; not an mtime guarantee.
    if (kind == MCPFS_ENTRY_REPLY) {
        struct fuse_entry_out entry = { .nodeid = ino, .generation = 1, .attr = attr };
        memcpy(out, &entry, sizeof(entry)); return 0;
    }
    if (kind == MCPFS_ATTR_REPLY) {
        struct fuse_attr_out result = { .attr = attr };
        memcpy(out, &result, sizeof(result)); return 0;
    }
    return EINVAL;
}
int mcpfs_encode_open(uint8_t *out, size_t capacity, uint64_t handle, int directory) {
    if (!out || !handle || capacity != sizeof(struct fuse_open_out)) return EINVAL;
    // Each ordinary file has an immutable per-open snapshot, not shared page cache.
    struct fuse_open_out result = { .fh = handle, .open_flags = directory ? 0 : FOPEN_DIRECT_IO };
    memcpy(out, &result, sizeof(result)); return 0;
}
int mcpfs_encode_ioctl(uint8_t *out, size_t capacity, int32_t result) {
    if (!out || capacity != sizeof(struct fuse_ioctl_out) || result < 0 || result > 3) return EINVAL;
    struct fuse_ioctl_out payload = { .result = result };
    memcpy(out, &payload, sizeof(payload)); return 0;
}
