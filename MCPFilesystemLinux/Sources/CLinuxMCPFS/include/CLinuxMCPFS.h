// SPDX-License-Identifier: Apache-2.0
#ifndef CLINUXMCPFS_H
#define CLINUXMCPFS_H
#include <stddef.h>
#include <stdint.h>
uint32_t mcpfs_append_command(void);
uint32_t mcpfs_run_command(void);
uint32_t mcpfs_next_command(void);
size_t mcpfs_dirent_size(size_t name_length);
int mcpfs_encode_dirent(uint8_t *out, size_t capacity, uint64_t ino,
    uint64_t next_offset, uint32_t type, const uint8_t *name, size_t name_length);
int mcpfs_readonly_flags(int32_t flags);
uint32_t mcpfs_dir_type(void);
uint32_t mcpfs_file_type(void);
// Native payloads only: fuse_out_header and request correlation belong to the driver.
enum { MCPFS_ENTRY_REPLY = 1, MCPFS_ATTR_REPLY = 2, MCPFS_OPEN_REPLY = 3, MCPFS_IOCTL_REPLY = 4 };
size_t mcpfs_reply_size(uint32_t kind);
int mcpfs_encode_attributes(uint8_t *out, size_t capacity, uint32_t kind,
    uint64_t ino, uint64_t size, uint32_t mode, uint32_t links, uint32_t uid, uint32_t gid);
int mcpfs_encode_open(uint8_t *out, size_t capacity, uint64_t handle, int directory);
int mcpfs_encode_ioctl(uint8_t *out, size_t capacity, int32_t result);
int mcpfs_open_tool(const char *path, int32_t *out);
int mcpfs_tool_ioctl(int32_t fd, uint32_t cmd, uint8_t *frame, size_t count, int32_t *status);
// Metadata-only client. File descriptors use O_PATH, so resource OPEN/READ is
// never submitted. Root search requires an actual mountpoint. Every descendant
// must retain the root's owner, device and statx mount ID; no symlinks are followed.
int mcpfs_catalog_open(const char *path, int require_root, int32_t *out);
int mcpfs_catalog_verify(const char *path, int32_t fd, int require_root);
int mcpfs_catalog_list(int32_t fd, char *out, size_t capacity,
    size_t maximum_entries, size_t *used, size_t *entries);
int mcpfs_catalog_child(int32_t root, int32_t parent, const char *name,
    int32_t *out, int32_t *is_directory);
int mcpfs_catalog_attribute(int32_t fd, const char *name,
    uint8_t *out, size_t capacity, size_t *used);
#endif
