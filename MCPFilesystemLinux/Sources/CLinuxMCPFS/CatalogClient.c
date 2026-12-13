// SPDX-License-Identifier: Apache-2.0
#define _GNU_SOURCE
#include "CLinuxMCPFS.h"
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <linux/magic.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/statvfs.h>
#include <sys/vfs.h>
#include <sys/xattr.h>
#include <unistd.h>

typedef struct { struct stat st; uint64_t mount; } identity;

static int identify(int fd, identity *value) {
    struct statx sx;
    if (fstat(fd, &value->st) != 0) return errno;
    if (statx(fd, "", AT_EMPTY_PATH | AT_SYMLINK_NOFOLLOW,
              STATX_MNT_ID, &sx) != 0) return errno;
    if (!(sx.stx_mask & STATX_MNT_ID)) return ENOTSUP;
    value->mount = sx.stx_mnt_id;
    return 0;
}
static int same(const identity *a, const identity *b) {
    return a->st.st_dev == b->st.st_dev && a->st.st_ino == b->st.st_ino &&
        a->st.st_mode == b->st.st_mode && a->st.st_uid == b->st.st_uid &&
        a->mount == b->mount;
}
static int admitted(int fd, identity *value) {
    if (getuid() == 0 || getuid() != geteuid() || getgid() != getegid()) return EPERM;
    int error = identify(fd, value);
    if (error) return error;
    if (S_ISLNK(value->st.st_mode)) return ELOOP;
    if (!S_ISREG(value->st.st_mode) && !S_ISDIR(value->st.st_mode)) return ENOTTY;
    if (value->st.st_uid != getuid() || value->st.st_gid != getgid()) return EACCES;
    mode_t permissions = value->st.st_mode & 07777;
    if (S_ISDIR(value->st.st_mode) ? permissions != 0500 :
        (permissions != 0400 && permissions != 0500)) return EACCES;
    struct statfs fs;
    if (fstatfs(fd, &fs) != 0) return errno;
    if (fs.f_type != FUSE_SUPER_MAGIC) return ENOTTY;
    if (!(fs.f_flags & ST_RDONLY)) return EROFS;
    return 0;
}
static int component(const char *name) {
    size_t size = strnlen(name, 256);
    return size > 0 && size <= 255 && !strchr(name, '/') &&
        strcmp(name, ".") && strcmp(name, "..");
}
// Walk every component relative to an owned directory. Even an ancestor
// symlink is rejected. No file is opened for I/O by this routine.
static int absolute(const char *path, int *out, int *parent) {
    if (!path || path[0] != '/' || strnlen(path, 4097) > 4096 || path[1] == 0) return EINVAL;
    int fd = open("/", O_PATH | O_DIRECTORY | O_CLOEXEC);
    if (fd < 0) return errno;
    const char *start = path + 1;
    for (;;) {
        const char *end = strchr(start, '/');
        size_t length = end ? (size_t)(end - start) : strlen(start);
        if (length == 0 || length > 255) { close(fd); return EINVAL; }
        char name[256]; memcpy(name, start, length); name[length] = 0;
        if (!component(name)) { close(fd); return EINVAL; }
        int next = openat(fd, name, O_PATH | O_NOFOLLOW | O_CLOEXEC);
        if (next < 0) { int error = errno; close(fd); return error; }
        struct stat st;
        if (fstat(next, &st) != 0) { int error = errno; close(next); close(fd); return error; }
        if (S_ISLNK(st.st_mode)) { close(next); close(fd); return ELOOP; }
        if (!end) { *out = next; *parent = fd; return 0; }
        if (!S_ISDIR(st.st_mode)) { close(next); close(fd); return ENOTDIR; }
        close(fd); fd = next; start = end + 1;
    }
}
int mcpfs_catalog_open(const char *path, int require_root, int32_t *out) {
    if (!out || (require_root != 0 && require_root != 1)) return EINVAL;
    int fd = -1, parent = -1;
    int error = absolute(path, &fd, &parent);
    if (error) return error;
    identity value, ancestor;
    error = admitted(fd, &value);
    if (!error && require_root) {
        if (!S_ISDIR(value.st.st_mode)) error = ENOTDIR;
        else if ((error = identify(parent, &ancestor)) == 0 && ancestor.mount == value.mount) error = EINVAL;
    }
    close(parent);
    if (error) { close(fd); return error; }
    if (S_ISDIR(value.st.st_mode)) {
        int readable = openat(fd, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW);
        if (readable < 0) { error = errno; close(fd); return error; }
        identity second;
        error = admitted(readable, &second);
        if (!error && !same(&value, &second)) error = ESTALE;
        close(fd); fd = readable;
        if (error) { close(fd); return error; }
    }
    *out = fd; return 0;
}
int mcpfs_catalog_verify(const char *path, int32_t fd, int require_root) {
    int32_t current = -1;
    int error = mcpfs_catalog_open(path, require_root, &current);
    if (error) return error;
    identity before, after;
    error = identify(fd, &before);
    if (!error) error = identify(current, &after);
    if (!error && !same(&before, &after)) error = ESTALE;
    close(current); return error;
}
int mcpfs_catalog_list(int32_t fd, char *out, size_t capacity,
    size_t maximum_entries, size_t *used, size_t *entries) {
    if (!out || !used || !entries || capacity > 1048576 || maximum_entries > 4096) return EINVAL;
    identity value;
    int error = admitted(fd, &value);
    if (error) return error;
    if (!S_ISDIR(value.st.st_mode)) return ENOTDIR;
    int copy = openat(fd, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW);
    if (copy < 0) return errno;
    DIR *dir = fdopendir(copy);
    if (!dir) { error = errno; close(copy); return error; }
    size_t total = 0, count = 0;
    for (;;) {
        errno = 0;
        struct dirent *entry = readdir(dir);
        if (!entry) { error = errno; break; }
        if (!strcmp(entry->d_name, ".") || !strcmp(entry->d_name, "..")) continue;
        size_t length = strnlen(entry->d_name, 256);
        if (!component(entry->d_name)) { error = EIO; break; }
        if (count >= maximum_entries || length + 1 > capacity - total) { error = E2BIG; break; }
        memcpy(out + total, entry->d_name, length + 1);
        total += length + 1; count += 1;
    }
    if (closedir(dir) != 0 && !error) error = errno;
    if (error) return error;
    *used = total; *entries = count; return 0;
}
int mcpfs_catalog_child(int32_t root, int32_t parent, const char *name,
    int32_t *out, int32_t *is_directory) {
    if (!name || !out || !is_directory || !component(name)) return EINVAL;
    identity anchor, directory, entry;
    int error = admitted(root, &anchor);
    if (!error) error = admitted(parent, &directory);
    if (error) return error;
    if (!S_ISDIR(directory.st.st_mode)) return ENOTDIR;
    if (directory.mount != anchor.mount || directory.st.st_dev != anchor.st.st_dev) return EXDEV;
    int fd = openat(parent, name, O_PATH | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) return errno;
    error = admitted(fd, &entry);
    if (!error && (entry.mount != anchor.mount || entry.st.st_dev != anchor.st.st_dev)) error = EXDEV;
    if (error) { close(fd); return error; }
    int dir = S_ISDIR(entry.st.st_mode);
    if (dir) {
        int readable = openat(fd, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW);
        if (readable < 0) { error = errno; close(fd); return error; }
        identity second;
        error = admitted(readable, &second);
        if (!error && !same(&entry, &second)) error = ESTALE;
        close(fd); fd = readable;
        if (error) { close(fd); return error; }
    }
    *out = fd; *is_directory = dir; return 0;
}
int mcpfs_catalog_attribute(int32_t fd, const char *name,
    uint8_t *out, size_t capacity, size_t *used) {
    if (!name || !out || !used || capacity > 65536 || strncmp(name, "user.mcp.", 9)) return EINVAL;
    identity value;
    int error = admitted(fd, &value);
    if (error) return error;
    char path[64];
    int count = snprintf(path, sizeof(path), "/proc/self/fd/%d", fd);
    if (count < 0 || (size_t)count >= sizeof(path)) return EINVAL;
    // getxattr intentionally follows this owned proc descriptor link; using
    // lgetxattr would inspect the proc symlink instead of the pinned inode.
    ssize_t size = getxattr(path, name, out, capacity);
    if (size < 0) return errno;
    if ((size_t)size > capacity) return ERANGE;
    *used = (size_t)size; return 0;
}
