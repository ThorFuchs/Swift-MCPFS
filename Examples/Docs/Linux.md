[All examples](../README.md) / [03 Multi-server mount](../03-MultiServerMount/README.md)

# Linux broker demo

## Validate the plan

Start with the [offline plan check](../03-MultiServerMount/README.md#check-the-plan-offline).
It builds the native CLI and validates both servers. Stop there if your
machine lacks FUSE or you want to avoid contacting external services.

## Mount and inspect

The live check connects to OpenAI Docs and Microsoft Learn. Run as a non-root
user with read/write access to `/dev/fuse`, the `fuse3` package
(`/usr/bin/fusermount3`), Python 3 and util-linux. The script creates a
private directory under your home directory. Both the parent and the empty
mountpoint must belong to you and have mode `0700`.

Run this block from the repository root in your normal Bash shell. It locates
the executable built above before entering a private mount namespace.
Only namespace setup needs elevated privileges. The broker runs as you.

```bash
binary="$(swift build --show-bin-path)/swift-mcpfs-native"
sudo unshare --mount --propagation private -- \
  setpriv --reuid "$(id -u)" --regid "$(id -g)" --init-groups \
  env -i HOME="$HOME" USER="$(id -un)" PATH=/usr/bin:/bin MCPFS_BIN="$binary" \
  bash Examples/03-MultiServerMount/qualify.sh
```

[qualify.sh](../03-MultiServerMount/qualify.sh) runs `check` and `doctor`,
starts the broker, checks the kernel mount and compares `search` results
with `inspect` metadata. It expects tools matching `search` from both
`openai` and `learn`. The services and their inventories can change.
The script sends SIGINT and verifies unmount before removing the empty
directories. A successful run ends with `Verified kernel mount and unmount`.

## Inspect the mount by hand

To explore interactively, replace the last line of the namespace command
above with `bash`. In that private shell, run the following from the
repository root. Stop if preflight fails.

```bash
demo_root="$(mktemp -d "$HOME/mcpfs-example.XXXXXXXX")"
mkdir -m 700 "$demo_root/catalog"
demo=Examples/03-MultiServerMount/mount.sh
"$demo" doctor "$demo_root/catalog"
```

Start the broker in the background so you can inspect it from the same
shell. Wait for `mountpoint` to confirm the mount before searching.

```bash
"$demo" mount "$demo_root/catalog" &
broker=$!
```

```bash
mountpoint "$demo_root/catalog" &&
  "$MCPFS_BIN" search "$demo_root/catalog" search --kind tool
```

Pass a returned absolute path to `"$MCPFS_BIN" inspect` to see its metadata.
When finished, interrupt the broker and wait for it to unmount. An exit
status of 130 is normal for this interruption.

```bash
kill -INT "$broker"
wait "$broker"
if ! mountpoint -q "$demo_root/catalog"; then
  rmdir "$demo_root/catalog" "$demo_root"
fi
```

## Troubleshooting

- **Shared parent** — Use the private namespace above. A terminal opened
  separately usually cannot see this mount. Run inspection commands in the
  same namespace as the broker.
- **Device or helper unavailable** — Check `ls -l /dev/fuse /usr/bin/fusermount3`
  and the permissions of your user. The offline check works without either.
- **Mount still present** — Preserve the directory and inspect the broker
  diagnostics. Never recursively delete a mountpoint.

## Public client transport

These settings apply to [02 Public servers](../02-PublicServers/README.md).
The SDK mount broker manages its own connections.

The `public-servers` executable uses the Swift MCP Extensions AsyncHTTPClient transport on Linux. Each endpoint owns one HTTP client. Disconnect closes the MCP client before shutting down that HTTP client. Redirects are disabled. On macOS this command uses the official SDK's URLSession transport.

On networks that require it, set `MCPFS_HTTPS_PROXY` to an unauthenticated HTTP CONNECT proxy URL with an explicit port, and `MCPFS_CA_FILE` to the absolute path of a trusted PEM root bundle. The bundle replaces the default trust roots for these client connections. Hostname and certificate verification remain enabled.
