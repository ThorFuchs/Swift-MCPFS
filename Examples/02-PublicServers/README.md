[All examples](../README.md) / 02

# Public servers

List the paths an HTTPS MCP server advertises and filter them locally.
The client reads catalog metadata and leaves tool execution disabled.
Use Swift 6.2.3+ on Linux or macOS 15+. Run the commands from the
[repository root](../../README.md#run-the-examples).

## Check the command offline

```sh
swift run --package-path Examples --force-resolved-versions public-servers --help
```

The expected output is `Usage: public-servers https://developers.openai.com/mcp [query]`.
After SwiftPM has fetched the dependencies, this step needs no network.

## Discover a catalog over HTTPS

Only connect to an endpoint you trust. The server receives client information
and discovery requests. Use an HTTPS URL without credentials, a query string
or a fragment. Pass the optional search text as a separate argument.

```sh
swift run --package-path Examples --force-resolved-versions public-servers https://developers.openai.com/mcp search
```

The command prints one path per match, followed by a count and
`No tools were invoked.` Omit `search` to list the entire catalog. A count of
zero is a successful search. The server's inventory can change.

[PublicServers.swift](PublicServers.swift) parses the arguments.
[HTTPS.swift](../Sources/SampleKit/HTTPS.swift) validates the URL before
connecting, discovers a mount and calls `fs.search` locally. It disconnects
the client on success, error or cancellation.

## If discovery fails

- For `Use HTTPS`, check the URL and move any search text to the second argument.
- For a timeout, check service availability. On Linux, see the
  [proxy and trust settings](../Docs/Linux.md#public-client-transport).
- To test the connection lifecycle without a public service, run the
  [offline suite](../README.md#build-and-test).
  [ConnectionTests.swift](../Tests/SampleKitTests/ConnectionTests.swift)
  covers successful discovery, cancellation and timeout.

On Linux, [compare two catalogs through FUSE](../03-MultiServerMount/README.md).
