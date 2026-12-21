// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Swift-MCPFS-Examples",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "SampleKit", targets: ["SampleKit"]),
        .executable(name: "hello-filesystem", targets: ["HelloFilesystem"]),
        .executable(name: "public-servers", targets: ["PublicServers"]),
        .executable(name: "snapshot-watch", targets: ["SnapshotWatch"])
    ],
    dependencies: [
        .package(name: "Swift-MCPFS", path: ".."),
        .package(url: "https://github.com/modelcontextprotocol/swift-sdk.git", exact: "1.0.0")
    ],
    targets: [
        .target(name: "SampleKit", dependencies: [
            .product(name: "MCP", package: "swift-sdk"),
            .product(name: "MCPFilesystem", package: "Swift-MCPFS"),
            .product(name: "MCPFilesystemSDK", package: "Swift-MCPFS")
        ]),
        .executableTarget(name: "HelloFilesystem", dependencies: ["SampleKit"],
                          path: "01-HelloFilesystem", exclude: ["README.md"]),
        .executableTarget(name: "PublicServers", dependencies: ["SampleKit"],
                          path: "02-PublicServers", exclude: ["README.md"]),
        .executableTarget(name: "SnapshotWatch", dependencies: ["SampleKit"],
                          path: "04-SnapshotAndWatch", exclude: ["README.md"]),
        .testTarget(name: "SampleKitTests", dependencies: [
            "SampleKit", .product(name: "MCPFilesystem", package: "Swift-MCPFS"), .product(name: "MCP", package: "swift-sdk")
        ])
    ]
)

#if os(Linux)
// Use the async HTTP transport for the Linux command-line client.
package.dependencies += [
    .package(url: "https://github.com/ThorFuchs/swift-mcp-extensions.git", exact: "0.1.0"),
    .package(url: "https://github.com/swift-server/async-http-client.git", exact: "1.37.1"),
    .package(url: "https://github.com/apple/swift-nio-ssl.git", exact: "2.39.1")
]
package.targets.first { $0.name == "SampleKit" }?.dependencies += [
    .product(name: "MCPAsyncHTTPClientTransport", package: "swift-mcp-extensions"),
    .product(name: "AsyncHTTPClient", package: "async-http-client"),
    .product(name: "NIOSSL", package: "swift-nio-ssl")
]
#endif

#if os(macOS)
package.products.append(.executable(name: "mcpfs-browser", targets: ["MCPFSBrowser"]))
package.targets.append(.executableTarget(
    name: "MCPFSBrowser",
    dependencies: ["SampleKit", .product(name: "MCPFilesystem", package: "Swift-MCPFS")],
    path: "05-MCPFSBrowser",
    exclude: ["README.md"]
))
#endif
