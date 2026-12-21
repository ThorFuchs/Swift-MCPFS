[All examples](../README.md) / 05

# MCPFS Browser Sample

Explore the five entries from [Hello filesystem](../01-HelloFilesystem/README.md)
in a read-only SwiftUI window. The garden and library run in memory.
The sample needs no external server, credentials or filesystem mount.

## Open the window

Use a graphical session on macOS 15+ with Swift 6.2.3+ and the macOS SDK.
Run from the [repository root](../../README.md#run-the-examples).
SwiftPM only declares this executable on macOS.

```sh
swift run --package-path Examples --force-resolved-versions mcpfs-browser
```

Replace the search text for each row, then select a result.

| Search | What to look for |
| --- | --- |
| `echo` | Two definitions with different paths and server labels. Selecting either shows its schema without invoking it. |
| `Field notes` | The garden preview reads “First seedlings in plot seven.” |
| `Book loans` | The library preview formats JSON with 12 books and one overdue loan. |
| `count-books` | The skill preview includes the heading `# Count books`. |

Clear the search to restore all five rows. Close the window or press
Command-Q to end both sessions.

## Verify the window automatically

```sh
swift run --package-path Examples --force-resolved-versions mcpfs-browser --verify
```

Leave the window open while it runs. The check drives the search and selection
bindings, verifies the previews and closes the window. Look for this final line
even if the process exits successfully.

```text
Verified local search, text, JSON and session shutdown
```

## Follow a selection

[CatalogView.swift](CatalogView.swift) uses the MCPFS path as the row ID
and selection tag. [Browser.swift](Browser.swift) checks that the result
still belongs to the selected path before displaying it.
[BrowserApp.swift](BrowserApp.swift) waits for
[LocalCatalog.close()](../Sources/SampleKit/LocalCatalog.swift) before quitting.
