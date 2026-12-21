[All examples](../README.md) / 01

# Hello filesystem

Two servers both publish a tool called `echo`. How can a client tell them
apart? This command prints a merged catalog, then reads one resource.
Both servers run in memory on Linux or macOS 15+. No mount or account is
required.

## Run

From the [repository root](../../README.md#run-the-examples) with Swift 6.2.3+:

```sh
swift run --package-path Examples --force-resolved-versions hello-filesystem
```

The first five lines list paths and their origins. The last line is the content
of **Field notes**.

```text
/resources/garden/plots/notes.txt  [garden]
/resources/library/loans/counts.json  [library]
/skills/count-books/SKILL.md  [library]
/tools/garden:echo  [garden]
/tools/library:echo  [library]
First seedlings in plot seven.
```

The path disambiguates the two definitions. The label in brackets comes
from the descriptor's `originMount`. Neither tool runs.

## Follow the read

1. [LocalServers.swift](../Sources/SampleKit/LocalServers.swift) defines the
   garden's **Field notes** and the library's **Book loans** and **count-books** skill.
2. [LocalCatalog.open()](../Sources/SampleKit/LocalCatalog.swift) connects one
   client per server, discovers each mount with an empty tool allowlist and
   combines them with `layout: .merged`.
3. [Hello.swift](Hello.swift) searches metadata for `Field notes`. Only
   `catalog.read` opens the resource. [Read.swift](../Sources/SampleKit/Read.swift)
   releases the handle, then the command closes both sessions.

Try searching for `seedlings` in place of `Field notes`. The catalog still
prints, but the final line disappears because the word occurs only in the
body. [CatalogTests.swift](../Tests/SampleKitTests/CatalogTests.swift)
checks that discovery and search perform zero reads.

Next, [browse the same catalog in SwiftUI](../05-MCPFSBrowser/README.md)
or [discover a remote catalog](../02-PublicServers/README.md).
