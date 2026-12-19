// SPDX-License-Identifier: Apache-2.0
#define _GNU_SOURCE
#include "CMCPFSMountBroker.h"
#include <assert.h>
#include <errno.h>
#include <dirent.h>
#include <fcntl.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/wait.h>
#include <unistd.h>
extern char **environ;
static void rights(int sock, int count) {
    int fd = open("/dev/null", O_RDWR | O_CLOEXEC); assert(fd >= 0);
    int fds[32]; assert(count <= 32);
    for (int i = 0; i < count; i++) fds[i] = fd;
    unsigned char byte = 0;
    struct iovec iov = { &byte, 1 };
    union { struct cmsghdr align; unsigned char data[CMSG_SPACE(sizeof(fds))]; } buf;
    memset(&buf, 0, sizeof(buf));
    struct msghdr m = { .msg_iov = &iov, .msg_iovlen = 1, .msg_control = buf.data,
        .msg_controllen = CMSG_SPACE((size_t)count * sizeof(int)) };
    struct cmsghdr *c = CMSG_FIRSTHDR(&m); c->cmsg_level = SOL_SOCKET; c->cmsg_type = SCM_RIGHTS;
    c->cmsg_len = CMSG_LEN((size_t)count * sizeof(int)); memcpy(CMSG_DATA(c), fds, (size_t)count * sizeof(int));
    assert(sendmsg(sock, &m, MSG_NOSIGNAL) == 1); close(fd);
}
static int child(int argc, char **argv) {
    assert(!getenv("MCPFS_SECRET_CANARY"));
    assert(fcntl(99, F_GETFD) == -1 && errno == EBADF);
    int n = 0; while (environ[n]) n++;
    if (!strcmp(argv[1], "-u")) {
        assert(argc == 4 && !strcmp(argv[2], "--") && n == 2 && !getenv("_FUSE_COMMFD"));
        return strcmp(argv[3], "/unmount-ok") != 0;
    }
    assert(argc == 5 && !strcmp(argv[1], "-o") && !strcmp(argv[2], "fixed") && !strcmp(argv[3], "--"));
    assert(n == 3 && !strcmp(getenv("_FUSE_COMMFD"), "3"));
    const char *mode = argv[4];
    if (!strcmp(mode, "/hang")) { sleep(60); return 1; }
    if (!strcmp(mode, "/none")) return 0;
    if (!strcmp(mode, "/plain")) { assert(write(3, "x", 1) == 1); return 0; }
    if (!strcmp(mode, "/two")) { rights(3, 2); return 0; }
    if (!strcmp(mode, "/truncated")) { rights(3, 32); return 0; }
    rights(3, 1);
    if (!strcmp(mode, "/extra")) { assert(write(3, "x", 1) == 1); return 0; }
    if (!strcmp(mode, "/duplicate")) { rights(3, 1); return 0; }
    return strcmp(mode, "/ok") != 0;
}
static int descriptor_count(void) {
    DIR *d = opendir("/proc/self/fd"); assert(d);
    int n = 0; while (readdir(d)) n++; closedir(d); return n;
}
int main(int argc, char **argv) {
    if (argc > 1) return child(argc, argv);
    char *self = realpath(argv[0], NULL); assert(self);
    assert(setenv("MCPFS_SECRET_CANARY", "secret", 1) == 0);
    int original = open("/dev/null", O_RDONLY); assert(original >= 0);
    assert(dup2(original, 99) == 99); if (original != 99) close(original);
    int fd, joined; int before = descriptor_count();
    assert(mcpfs_run_helper(self, "/ok", "fixed", 2000, &fd, &joined) == 0 && joined && fd >= 3);
    assert(fcntl(fd, F_GETFD) & FD_CLOEXEC); assert(!mcpfs_is_fuse_device(fd)); close(fd);
    puts("PASS valid-rights-exact-env-closefrom");
    const char *bad[] = {"/none", "/plain", "/two", "/truncated", "/extra", "/duplicate", "/nonzero", "/hang"};
    for (size_t i = 0; i < sizeof(bad)/sizeof(bad[0]); i++) {
        int result = mcpfs_run_helper(self, bad[i], "fixed", i == 7 ? 200 : 2000, &fd, &joined);
        assert(result != 0 && joined && fd == -1);
        assert(descriptor_count() == before);
        printf("PASS rejected %s joined\n", bad[i]);
    }
    assert(mcpfs_run_helper(self, "/unmount-ok", NULL, 2000, &fd, &joined) == 0 && joined && fd == -1);
    puts("PASS unmount-helper-no-ambient-fds");
    assert(mcpfs_run_helper("/no/such/helper", "/ok", "fixed", 2000, &fd, &joined) != 0 && joined && fd == -1);
    puts("PASS launch-failure");
    assert(mcpfs_install_stop_signals() == 0 && !mcpfs_stop_requested());
    assert(raise(SIGINT) == 0 && mcpfs_stop_requested());
    assert(raise(SIGTERM) == 0 && mcpfs_stop_requested());
    puts("PASS signal-latch");
    assert(descriptor_count() == before);
    close(99); free(self);
    puts("BROKER_C_CONTROLS_PASS cases=12");
    return 0;
}
