# Contributing

Thanks for helping. Issues and pull requests are welcome.
Everyone taking part follows the [Code of Conduct](CODE_OF_CONDUCT.md).

## Before you start

- For a bug, open an issue with the version, platform, Swift version and a
  minimal way to reproduce it.
- For new public API, open an issue first so the design can be agreed before
  code is written. The API is frozen for 1.0 apart from fixes.
- Security problems go through [SECURITY.md](SECURITY.md), not public issues.

## Build and test

Swift 6.2 or later. From the repository root:

```sh
swift build --force-resolved-versions
swift test --force-resolved-versions
Scripts/docs.sh            # DocC for every library, warnings are errors
```

`Package.resolved` is committed. If you change a dependency, update the lock in
the same pull request.

The real-mount tests (`RealMountTests`) need Linux, a non-root user, read and
write access to `/dev/fuse` and the `fuse3` package. The mount broker also
refuses a mountpoint whose parent mount is shared, which is the default on
systemd hosts, so run them in a private mount namespace:

```sh
sudo unshare --mount --propagation private -- \
    setpriv --reuid "$(id -u)" --regid "$(id -g)" --init-groups \
    env -i HOME="$HOME" USER="$(id -un)" PATH="$PATH" \
    bash -c 'MCPFS_REQUIRE_REAL_MOUNT=1 swift test --force-resolved-versions --filter "RealMount|realMount"'
```

Without these conditions the tests skip; with `MCPFS_REQUIRE_REAL_MOUNT=1` they
fail instead, and the failure names what is missing.

## Working on examples

Each [example](Examples/README.md) has its own guide. Run the commands
from the repository root and check that the documented output still matches.

```sh
swift build --package-path Examples --force-resolved-versions
swift test --package-path Examples --force-resolved-versions
git diff --exit-code -- Package.resolved Examples/Package.resolved
```

For intentional dependency updates, review both lockfile diffs and retain
the Linux-only pins. On Linux, [check the broker plan](Examples/03-MultiServerMount/README.md#check-the-plan-offline).
On macOS, [verify the browser window](Examples/05-MCPFSBrowser/README.md#verify-the-window-automatically).
Keep the [live FUSE check](Examples/Docs/Linux.md#mount-and-inspect) opt-in.
It contacts two external services.

## Pull requests

- Keep each pull request to one change, with tests.
- Document every new public declaration; `Scripts/docs.sh` must stay clean.
- Add a line to the `Unreleased` section of [CHANGELOG.md](CHANGELOG.md) for
  anything a user notices.
- CI must be green: Linux x86_64 and ARM64 with 6.2.3 and 6.4.2 in debug and
  release, macOS, the real-mount jobs on both architectures and DocC.
- Pull requests are merged with a merge commit.

By contributing you agree that your contribution is licensed under the
[Apache License 2.0](LICENSE).
