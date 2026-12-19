# ``MCPFilesystemMountBroker``

Creates and removes one FUSE mount for an unprivileged foreground process.

## Overview

``LinuxMountBroker`` mounts through the trusted setuid `fusermount3` helper
and never needs privileges itself. Before mounting it checks the process
identity, `/dev/fuse`, the helper and the mountpoint: an empty, owner-only
directory whose parent mount does not propagate. After mounting it admits the
new mount only if `/proc/self/mountinfo` shows exactly the mount it asked
for.

Unmounting removes only that mount, and only after the device is closed and
the driver has joined. When the broker cannot prove its mount is gone it
stops with ``MountBrokerError/cleanupHold`` rather than guess.

```swift
let broker = try LinuxMountBroker(plan: plan)
let handoff = try await broker.acquire()
// serve handoff.descriptor, then:
try await handoff.finalize()
```

## Topics

- ``LinuxMountBroker``
- ``BrokerHandoff``
- ``MountBrokerError``
- ``ForegroundStop``
