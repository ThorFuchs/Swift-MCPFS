[All examples](../README.md) / 04

# Snapshot and watch

What happens to a reader when a server changes a resource mid-read?
This example opens an in-memory weather resource, changes its revision
and reads it twice more. It runs offline on Linux and macOS 15+.

## Run

From the [repository root](../../README.md#run-the-examples) with Swift 6.2.3+:

```sh
swift run --package-path Examples --force-resolved-versions snapshot-watch
```

[SnapshotWatch.swift](SnapshotWatch.swift) prints three observations.

```text
Before notification: revision 1
Same handle:         revision 1
Reopened:            revision 2
```

The middle line is the important one. An open handle keeps its snapshot.
Invalidating the cached value lets the next open see the update.

## Follow the notification

1. [WatchDemo.swift](../Sources/SampleKit/WatchDemo.swift) opts into watching
   `sample://weather/version` and sets a 30-second cache limit. It waits for
   the subscription acknowledgement before opening the first handle.
2. The server advances the revision and sends a resource update. The monitor
   calls `fs.invalidate` for that mount and URI before the example reads again.
3. The second read uses the original handle. The third uses
   [snapshot](../Sources/SampleKit/Read.swift) to open the path again.

The example waits for events, so it can finish before the cache expires.
If it reports a missing update, check the subscription acknowledgement
and the URI in the notification. A ten-second deadline bounds the wait.
[CatalogTests.swift](../Tests/SampleKitTests/CatalogTests.swift) covers the
three values and task cancellation.

For a simpler single read, start with [Hello filesystem](../01-HelloFilesystem/README.md).
