// SPDX-License-Identifier: Apache-2.0
#include <linux/fuse.h>
#include <stddef.h>
_Static_assert(sizeof(struct fuse_in_header) == 40, "request header");
_Static_assert(offsetof(struct fuse_in_header, unique) == 8 && offsetof(struct fuse_in_header, uid) == 24, "request identity");
_Static_assert(sizeof(struct fuse_out_header) == 16 && offsetof(struct fuse_out_header, unique) == 8, "reply header");
_Static_assert(sizeof(struct fuse_init_out) == 64 && offsetof(struct fuse_init_out, max_write) == 20, "init reply");
_Static_assert(sizeof(struct fuse_getattr_in) == 16 && sizeof(struct fuse_open_in) == 8, "attribute/open request");
_Static_assert(sizeof(struct fuse_read_in) == 40 && offsetof(struct fuse_read_in, size) == 16, "read request");
_Static_assert(sizeof(struct fuse_release_in) == 24 && sizeof(struct fuse_flush_in) == 24, "release/flush request");
_Static_assert(sizeof(struct fuse_ioctl_in) == 32 && offsetof(struct fuse_ioctl_in, in_size) == 24, "ioctl request");
_Static_assert(sizeof(struct fuse_interrupt_in) == 8 && sizeof(struct fuse_forget_in) == 8 && sizeof(struct fuse_forget_one) == 16, "control request");
_Static_assert(FUSE_LOOKUP == 1 && FUSE_FORGET == 2 && FUSE_GETATTR == 3 && FUSE_OPEN == 14 && FUSE_READ == 15 && FUSE_RELEASE == 18 && FUSE_FLUSH == 25 && FUSE_INIT == 26 && FUSE_OPENDIR == 27 && FUSE_READDIR == 28 && FUSE_RELEASEDIR == 29 && FUSE_ACCESS == 34 && FUSE_INTERRUPT == 36 && FUSE_DESTROY == 38 && FUSE_IOCTL == 39 && FUSE_BATCH_FORGET == 42, "opcodes");
_Static_assert(FUSE_STATFS == 17 && FUSE_GETXATTR == 22 && FUSE_LISTXATTR == 23, "metadata opcodes");
_Static_assert(sizeof(struct fuse_statfs_out) == 80 && offsetof(struct fuse_kstatfs, bsize) == 40, "statfs reply");
_Static_assert(sizeof(struct fuse_getxattr_in) == 8 && sizeof(struct fuse_getxattr_out) == 8, "xattr size reply");
