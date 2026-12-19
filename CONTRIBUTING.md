# Contributing

Thanks for helping. Issues and pull requests are welcome.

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
write access to `/dev/fuse` and the `fuse3` package. Without them they skip;
with `MCPFS_REQUIRE_REAL_MOUNT=1` they fail instead of skipping.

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
