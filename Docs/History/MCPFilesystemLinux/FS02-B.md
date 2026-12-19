# FS02-B — bounded native FUSE session and descriptor driver

Status: SOURCE_AND_LOCAL_TRANSPORT_QUALIFIED; NATIVE_MOUNT_HOLD.
Base: FS02-A `4511e936a96c697249ecb502d32b46ef1e3e21bb`.

## Scope

- Raw Linux FUSE 7.31 subset, validated native-endian packet sizes and C UAPI layout assertions. INIT accepts 7.31+ and negotiates 7.31 without optional flags. No compatibility claim for older versions, extension headers or other operating systems.
- Frozen inode tree: LOOKUP, GETATTR, OPEN, READ, RELEASE, OPENDIR, READDIR, RELEASEDIR, FLUSH, ACCESS and restricted IOCTL. Mutation is rejected; unknown operations receive ENOSYS. FORGET/BATCH_FORGET do not reclaim frozen nodes. No general POSIX/FUSE implementation.
- One session owns admitted tasks, a bounded ordinary request budget and an eight-request release margin. Correlated reply attempts, no replay after write failure; ENOENT on reply means abandonment. Matched INTERRUPT cancels the target and suppresses late success; unmatched interrupt receives EAGAIN. DESTROY stops admission, cancels and joins work before retiring the view. Noncooperative backend work can delay join.
- Owned descriptor driver validates either an actual /dev/fuse character-device descriptor or the explicit SOCK_SEQPACKET fixture channel, uses nonblocking packet I/O and closes after joined shutdown. Actual device disconnect alone is not proof of clean unmount.
- Local fixture executable and opt-in Python mount witness. Mount owner is separate from the driver. No sudo, installation, network, real MCP backend, RC1 integration or production CLI/helper claim. Mount helper uses the traditional fusermount3 descriptor exchange (libfuse mount.c). A successful witness additionally requires mountinfo removal and a joined child receipt. No automatic lazy unmount.

## Qualification

Debian 13, Linux x86_64, Swift 6.2.1; native Linux UAPI headers, no libfuse3 dependency. Debug 16/16, Release 16/16 (9 existing tests + 7 new tests per configuration). Native UNIX SOCK_SEQPACKET exchange verified INIT, GETATTR, DESTROY and peer EOF. This is a local kernel socket transport, not a FUSE mount.

Preserved attempts: compile errors in debug-b003 and debug-b005 fixed; release-b001 interrupted before a terminal test receipt, release-b002 passed. FS02-A/core source unchanged except the experimental Linux package manifest. The previous core 31/31 per configuration remains historical evidence; not rerun in this wave.

## Native host gate

Run from the checked-out experimental package:

```sh
python3 Tools/run-fs02b-mount.py
python3 Tools/run-fs02b-mount.py --execute --host-window-confirmed
```

First command is read-only preflight. Second explicitly builds and mounts only a newly created private temporary directory as a non-root user, runs the fixture, unmounts and joins. Requires accessible /dev/fuse, fusermount3, Python 3, Swift >= 6.2 and x86_64/aarch64 Linux. Local preflight is HOLD (no device/helper; root container). Native mount path has not been executed. Capture stdout/stderr and exit status; a timeout or cleanup HOLD is not PASS. Do not retry over an existing mount. If cleanup is not proved, inspect the reported mountpoint before any subsequent run.

Actual MCP-backed mounted fixture, ARM64 execution, current product toolchain qualification and release admission remain open. No changes to the RC1 integration line.
