// SPDX-License-Identifier: Apache-2.0
#ifndef MCPFS_MOUNT_BROKER_H
#define MCPFS_MOUNT_BROKER_H
#include <stdint.h>
#include <sys/types.h>

// No shell, no ambient environment, no inherited fds except the mount channel.
// Return 0 only for joined successful helper + exactly one fd (mount), or
// joined successful helper (unmount). On failure *fd == -1; joined indicates
// whether any spawned child was reaped. The caller owns mount reconciliation.
int mcpfs_run_helper(const char *helper, const char *path, const char *options,
                     int timeout_ms, int *fd, int *joined);
int mcpfs_receive_fd(int sock, int timeout_ms, int *fd);
int mcpfs_open_parent(const char *path, uid_t owner);
int mcpfs_open_leaf(int parent, const char *name, uid_t owner);
int mcpfs_same_inode(int a, int b);
int mcpfs_mount_id(int fd, uint64_t *id);
int mcpfs_trusted_helper(void);
int mcpfs_is_fuse_device(int fd);
// Single foreground CLI signal lifetime; installs only SIGINT/SIGTERM handlers.
int mcpfs_install_stop_signals(void);
int mcpfs_stop_requested(void);
#endif
