# Linux broker demo

This example uses the `swift-mcpfs-native` CLI from this checkout to expose the OpenAI Docs and Microsoft Learn tool catalogs. It grants no tool execution. Both services must be reachable for a live mount. The other examples do not use FUSE.

## Validate the plan

From the repository root on Linux, build the root executable and use a fresh private directory. The [demo script](../03-MultiServerMount/mount.sh) accepts the absolute binary path in `MCPFS_BIN`.

```bash
swift build --product swift-mcpfs-native --force-resolved-versions
export MCPFS_BIN="$(swift build --show-bin-path)/swift-mcpfs-native"
(
  set -eu
  demo_root="$(mktemp -d)"
  mkdir -m 700 "$demo_root/catalog"
  trap 'rmdir "$demo_root/catalog" "$demo_root"' EXIT
  Examples/03-MultiServerMount/mount.sh check "$demo_root/catalog"
)
```

A successful check says `CONFIGURATION_VALID: 2 server(s); runtime admission NOT_RUN`. It validates the plan without contacting either endpoint.

## Mount and inspect

Use a non-root account with read/write access to `/dev/fuse` and the distribution's `fusermount3` helper. The broker expects the parent and empty leaf to be owned by the user with mode 0700. Use a private mount namespace. See the [SDK instructions](../../README.md#mount-a-server-on-linux) for setup. Run the following in that shell with the built binary.

```bash
export MCPFS_BIN="$(swift build --show-bin-path)/swift-mcpfs-native"
Examples/03-MultiServerMount/qualify.sh
```

This live check needs Python 3 and util-linux. It creates its own private directory, runs the plan check and broker preflight, starts the foreground broker, checks the kernel mount and compares search and inspect metadata from both origins. It sends SIGINT, accepts the broker’s clean cancellation status and verifies unmount before removing the empty directories. It invokes no tools. The public services and their catalogs can change independently of this repository.

For manual inspection, create a new `demo_root="$(mktemp -d)"` and `mkdir -m 700 "$demo_root/catalog"` inside the private shell and run `Examples/03-MultiServerMount/mount.sh doctor "$demo_root/catalog"`. A successful preflight only verifies the device, helper, ownership and mount namespace. Run `Examples/03-MultiServerMount/mount.sh mount "$demo_root/catalog"` for the actual mount. Inspect it from the same namespace. Stop with Ctrl-C. If a mount remains visible, preserve the directory and inspect the broker’s diagnostics. Never remove mounted contents.

## Public client transport

The `public-servers` executable uses the Swift MCP Extensions AsyncHTTPClient transport on Linux. Each endpoint owns one HTTP client. Disconnect closes the MCP client before shutting down that HTTP client. Redirects are disabled. On macOS this command uses the official SDK's URLSession transport.

On networks that require it, set `MCPFS_HTTPS_PROXY` to an unauthenticated HTTP CONNECT proxy URL with an explicit port, and `MCPFS_CA_FILE` to the absolute path of a trusted PEM root bundle. The bundle replaces the default trust roots for these client connections. Hostname and certificate verification remain enabled. These variables are specific to the example client. The SDK mount broker manages its own connections.
