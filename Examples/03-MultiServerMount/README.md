[All examples](../README.md) / 03

# Multi-server mount

Combine the OpenAI Docs and Microsoft Learn tool catalogs under one Linux
mountpoint. Each tool definition keeps its origin. The broker grants no
permission to execute tools.

## Check the plan offline

Use Swift 6.2.3+ and Bash on Linux. Run from the
[repository root](../../README.md#run-the-examples). This example uses the
root package's native executable. The check itself needs neither FUSE nor
access to the two services.

```bash
swift build --product swift-mcpfs-native --force-resolved-versions
(
  set -eu
  export MCPFS_BIN="$(swift build --show-bin-path)/swift-mcpfs-native"
  demo_root="$(mktemp -d)"
  mkdir -m 700 "$demo_root/catalog"
  trap 'rmdir "$demo_root/catalog" "$demo_root"' EXIT
  Examples/03-MultiServerMount/mount.sh check "$demo_root/catalog"
)
```

Look for this diagnostic.

```text
CONFIGURATION_VALID: 2 server(s); runtime admission NOT_RUN
```

`NOT_RUN` is expected. The broker has checked the syntax and policy.
It has yet to open the device, connect to either server or mount anything.

## Choose a check

| Command | What it establishes | Contacts servers |
| --- | --- | --- |
| [mount.sh check](mount.sh) | The two `--server` entries and their `--tools` flags form a valid plan. | No |
| [mount.sh doctor](mount.sh) | The directory, namespace, FUSE device and helper pass preflight. | No |
| [mount.sh mount](mount.sh) | The broker keeps a real mount open until stopped. | Yes |
| [qualify.sh](qualify.sh) | The kernel mount works, both origins appear in search and inspection, and the mount disappears on shutdown. | Yes |

For a live check, follow the [Linux setup and cleanup guide](../Docs/Linux.md#mount-and-inspect).
For HTTPS discovery without a mount, use [Public servers](../02-PublicServers/README.md).
