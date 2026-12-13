// SPDX-License-Identifier: Apache-2.0
#define _GNU_SOURCE
#include "CMCPFSMountBroker.h"
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <spawn.h>
#include <stdatomic.h>
#include <stddef.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

static int64_t now_ms(void) {
    struct timespec t;
    if (clock_gettime(CLOCK_MONOTONIC, &t)) return -1;
    return (int64_t)t.tv_sec * 1000 + t.tv_nsec / 1000000;
}
static int remaining(int64_t deadline) {
    int64_t now = now_ms();
    if (now < 0 || deadline <= now) return 0;
    return (int)(deadline - now);
}
static void close_fd(int fd) { if (fd >= 0) (void)close(fd); }

int mcpfs_receive_fd(int sock, int timeout_ms, int *fd) {
    *fd = -1;
    if (timeout_ms <= 0 || timeout_ms > 30000) return EINVAL;
    int64_t start = now_ms();
    if (start < 0) return EIO;
    int64_t deadline = start + timeout_ms;
    for (;;) {
        struct pollfd p = { .fd = sock, .events = POLLIN };
        int left = remaining(deadline);
        if (!left) return ETIMEDOUT;
        int ready = poll(&p, 1, left);
        if (ready < 0 && errno == EINTR) continue;
        if (ready <= 0) return ready == 0 ? ETIMEDOUT : errno;
        unsigned char byte;
        struct iovec iov = { .iov_base = &byte, .iov_len = 1 };
        union { struct cmsghdr align; unsigned char data[CMSG_SPACE(16 * sizeof(int))]; } control;
        memset(&control, 0, sizeof(control));
        struct msghdr msg = { .msg_iov = &iov, .msg_iovlen = 1,
            .msg_control = control.data, .msg_controllen = sizeof(control.data) };
        ssize_t n = recvmsg(sock, &msg, MSG_CMSG_CLOEXEC | MSG_DONTWAIT);
        if (n < 0 && (errno == EINTR || errno == EAGAIN)) continue;
        if (n < 0) return errno;
        int first = -1, count = 0, records = 0;
        int bad = n != 1 || (msg.msg_flags & (MSG_CTRUNC | MSG_TRUNC));
        for (struct cmsghdr *c = CMSG_FIRSTHDR(&msg); c; c = CMSG_NXTHDR(&msg, c)) {
            records++;
            if (c->cmsg_level != SOL_SOCKET || c->cmsg_type != SCM_RIGHTS || c->cmsg_len < CMSG_LEN(0)) {
                bad = 1; continue;
            }
            size_t bytes = c->cmsg_len - CMSG_LEN(0);
            if (bytes % sizeof(int)) bad = 1;
            for (size_t i = 0; i < bytes / sizeof(int); i++) {
                int value; memcpy(&value, CMSG_DATA(c) + i * sizeof(int), sizeof(value));
                if (count++ == 0) first = value; else close_fd(value);
            }
        }
        if (bad || records != 1 || count != 1 || first < 0) { close_fd(first); return EPROTO; }
        if (first < 3) {
            int replacement = fcntl(first, F_DUPFD_CLOEXEC, 3);
            int e = errno; close_fd(first);
            if (replacement < 0) return e;
            first = replacement;
        }
        *fd = first; return 0;
    }
}

static int wait_owned(pid_t pid, int64_t deadline, int *status, int *joined) {
    for (;;) {
        pid_t r = waitpid(pid, status, WNOHANG);
        if (r == pid) { *joined = 1; return 0; }
        if (r < 0 && errno != EINTR) return errno;
        if (!remaining(deadline)) return ETIMEDOUT;
        struct timespec t = { .tv_sec = 0, .tv_nsec = 10000000 };
        nanosleep(&t, NULL);
    }
}

int mcpfs_run_helper(const char *helper, const char *path, const char *options,
                     int timeout_ms, int *fd, int *joined) {
    *fd = -1; *joined = 1;
    if (timeout_ms <= 0 || timeout_ms > 30000) return EINVAL;
    int64_t start = now_ms(); if (start < 0) return EIO;
    int64_t deadline = start + timeout_ms;
    int pair[2] = {-1, -1}, e = 0, received = -1;
    if (options && socketpair(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0, pair)) return errno;
    // All channels must be outside stdio; no accidental close or dup alias.
    if (options && (pair[0] < 3 || pair[1] < 3)) { e = EBADF; goto done; }
    posix_spawn_file_actions_t actions;
    posix_spawnattr_t attr;
    if ((e = posix_spawn_file_actions_init(&actions))) goto done;
    if ((e = posix_spawnattr_init(&attr))) { posix_spawn_file_actions_destroy(&actions); goto done; }
    for (int i = 0; i < 3 && !e; i++)
        e = posix_spawn_file_actions_addopen(&actions, i, "/dev/null", i ? O_WRONLY : O_RDONLY, 0);
    if (options && !e) e = posix_spawn_file_actions_adddup2(&actions, pair[1], 3);
    if (!e) e = posix_spawn_file_actions_addclosefrom_np(&actions, options ? 4 : 3);
    sigset_t empty, defaults;
    sigemptyset(&empty); sigemptyset(&defaults);
    sigaddset(&defaults, SIGINT); sigaddset(&defaults, SIGTERM); sigaddset(&defaults, SIGPIPE);
    if (!e) e = posix_spawnattr_setsigmask(&attr, &empty);
    if (!e) e = posix_spawnattr_setsigdefault(&attr, &defaults);
    // The foreground CLI latches terminal INT/TERM and owns cancellation.
    // Do not let the terminal also kill the helper in the middle of mount or
    // unmount. An isolated child group does not change the owned PID deadline,
    // signal defaults, wait/reap, or descriptor/mount reconciliation contract.
    if (!e) e = posix_spawnattr_setpgroup(&attr, 0);
    if (!e) e = posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETPGROUP);
    char *mount_args[] = {(char *)helper, "-o", (char *)options, "--", (char *)path, NULL};
    char *unmount_args[] = {(char *)helper, "-u", "--", (char *)path, NULL};
    char *mount_env[] = {"_FUSE_COMMFD=3", "PATH=/usr/bin:/bin", "LC_ALL=C", NULL};
    char *unmount_env[] = {"PATH=/usr/bin:/bin", "LC_ALL=C", NULL};
    pid_t pid = -1;
    if (!e) e = posix_spawn(&pid, helper, &actions, &attr,
        options ? mount_args : unmount_args, options ? mount_env : unmount_env);
    posix_spawnattr_destroy(&attr); posix_spawn_file_actions_destroy(&actions);
    close_fd(pair[1]); pair[1] = -1;
    if (e) goto done;
    *joined = 0;
    if (options) e = mcpfs_receive_fd(pair[0], remaining(deadline), &received);
    int status = 0;
    int w = wait_owned(pid, deadline, &status, joined);
    if (w == ETIMEDOUT) {
        // Only our unreaped child PID; no external PID, process group or retry.
        (void)kill(pid, SIGKILL);
        int64_t now = now_ms();
        if (now >= 0) (void)wait_owned(pid, now + 2000, &status, joined);
    }
    if (w || !*joined) e = w ? w : ECHILD;
    if (!e && (!WIFEXITED(status) || WEXITSTATUS(status))) e = EIO;
    if (!e && options) {
        // Refuse a second message, inherited open peer, or trailing payload.
        unsigned char extra;
        ssize_t n = recv(pair[0], &extra, 1, MSG_DONTWAIT);
        if (n != 0) e = EPROTO;
    }
    if (!e) { *fd = received; received = -1; }
done:
    close_fd(received); close_fd(pair[0]); close_fd(pair[1]); return e;
}

static int private_dir(const struct stat *s, uid_t owner) {
    return S_ISDIR(s->st_mode) && s->st_uid == owner && (s->st_mode & 07777) == 0700;
}
static int safe_ancestor(const struct stat *s, uid_t owner) {
    if (!S_ISDIR(s->st_mode) || (s->st_uid != 0 && s->st_uid != owner)) return 0;
    return !(s->st_mode & 0022) || (s->st_uid == 0 && (s->st_mode & S_ISVTX));
}
static int component(const char *p, size_t n) {
    if (!n || n > 255 || (n == 1 && p[0] == '.') || (n == 2 && !memcmp(p, "..", 2))) return 0;
    for (size_t i = 0; i < n; i++) {
        unsigned char c = p[i];
        if (!((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
            (c >= '0' && c <= '9') || c == '_' || c == '-' || c == '.')) return 0;
    }
    return 1;
}
int mcpfs_open_parent(const char *path, uid_t owner) {
    if (path[0] != '/' || strlen(path) > 4096) { errno = EINVAL; return -1; }
    const int flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC;
    int fd = open("/", flags); if (fd < 0) return -1;
    struct stat s;
    if (fstat(fd, &s) || !safe_ancestor(&s, owner)) goto reject;
    const char *p = path + 1;
    for (;;) {
        const char *slash = strchr(p, '/');
        size_t n = slash ? (size_t)(slash-p) : strlen(p);
        if (!component(p, n)) goto reject;
        if (!slash) {
            if (!private_dir(&s, owner)) goto reject;
            return fd;
        }
        char name[256]; memcpy(name, p, n); name[n] = 0;
        int next = openat(fd, name, flags); close_fd(fd); fd = next;
        if (fd < 0) return -1;
        if (fstat(fd, &s) || !safe_ancestor(&s, owner)) goto reject;
        p = slash + 1;
    }
reject:
    close_fd(fd); errno = EPERM; return -1;
}
int mcpfs_open_leaf(int parent, const char *name, uid_t owner) {
    if (!component(name, strlen(name))) { errno = EINVAL; return -1; }
    int fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) return -1;
    struct stat s;
    if (fstat(fd, &s) || !private_dir(&s, owner)) { close_fd(fd); errno = EPERM; return -1; }
    int scan = openat(fd, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (scan < 0) { close_fd(fd); return -1; }
    DIR *dir = fdopendir(scan);
    if (!dir) { int e = errno; close_fd(scan); close_fd(fd); errno = e; return -1; }
    int error = 0;
    for (;;) {
        errno = 0; struct dirent *entry = readdir(dir);
        if (!entry) { error = errno; break; }
        if (strcmp(entry->d_name, ".") && strcmp(entry->d_name, "..")) { error = ENOTEMPTY; break; }
    }
    closedir(dir);
    if (error) { close_fd(fd); errno = error; return -1; }
    return fd;
}
int mcpfs_same_inode(int a, int b) {
    struct stat x, y;
    return !fstat(a, &x) && !fstat(b, &y) && x.st_dev == y.st_dev && x.st_ino == y.st_ino;
}
int mcpfs_mount_id(int fd, uint64_t *id) {
    struct statx s;
    if (statx(fd, "", AT_EMPTY_PATH | AT_NO_AUTOMOUNT, STATX_MNT_ID, &s)) return errno;
    if (!(s.stx_mask & STATX_MNT_ID) || !s.stx_mnt_id) return ENOTSUP;
    *id = s.stx_mnt_id; return 0;
}
int mcpfs_trusted_helper(void) {
    const char *parts[] = {"/", "/usr", "/usr/bin", "/usr/bin/fusermount3"};
    for (int i = 0; i < 4; i++) {
        struct stat s;
        if (lstat(parts[i], &s) || s.st_uid != 0 || (s.st_mode & 0022)) return 0;
        if (i < 3 ? !S_ISDIR(s.st_mode) : (!S_ISREG(s.st_mode) || !(s.st_mode & 0111))) return 0;
    }
    return 1;
}
int mcpfs_is_fuse_device(int fd) {
    struct stat a, b;
    int flags = fcntl(fd, F_GETFL);
    return flags >= 0 && (flags & O_ACCMODE) == O_RDWR && !fstat(fd, &a) &&
        !lstat("/dev/fuse", &b) && S_ISCHR(a.st_mode) && S_ISCHR(b.st_mode) && a.st_rdev == b.st_rdev;
}
_Static_assert(ATOMIC_INT_LOCK_FREE == 2, "signal latch must be lock-free");
static atomic_int stopped;
static void stop_handler(int sig) { (void)sig; atomic_store_explicit(&stopped, 1, memory_order_relaxed); }
int mcpfs_install_stop_signals(void) {
    struct sigaction action = {0}, previous;
    action.sa_handler = stop_handler; sigemptyset(&action.sa_mask);
    if (sigaction(SIGINT, &action, &previous)) return errno;
    if (sigaction(SIGTERM, &action, NULL)) {
        int e = errno; (void)sigaction(SIGINT, &previous, NULL); return e;
    }
    return 0;
}
int mcpfs_stop_requested(void) { return atomic_load_explicit(&stopped, memory_order_relaxed) != 0; }
