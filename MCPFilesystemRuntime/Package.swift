// swift-tools-version: 6.4
// SPDX-License-Identifier: Apache-2.0
// PRE-PORT manifest (Swift-MCPFS phase M0). This package still builds against
// the retired Swift-MCP-SDK, pinned to the commit MCPFS was imported from
// (832bab1), and takes the core packages from the Swift-MCPFS root package.
// Phases M2/M3 move it onto the official MCP product and into the root manifest.
// The root package is referenced by its identity, i.e. the checkout directory
// name lower-cased: keep the clone named Swift-MCPFS.
import PackageDescription

// Independent, Linux-only experimental consumer. Never a root SDK dependency.
let package = Package(
    name: "MCPFilesystemRuntime",
    products: [.library(name: "MCPFilesystemRuntime", targets: ["MCPFilesystemRuntime"]),
               .executable(name: "swift-mcpfs-native", targets: ["SwiftMCPFSNative"]),
               .executable(name: "mcpfs-runtime-http-fixture", targets: ["MCPFSRuntimeHTTPFixture"])],
    dependencies: [
        .package(path: ".."),
        .package(name: "MCPFilesystemSDK", path: "../MCPFilesystemSDK"),
        .package(url: "https://github.com/ThorFuchs/Swift-MCP-SDK.git", revision: "832bab132a755509906782f8459e41ff7a235cbf"),
        .package(url: "https://github.com/swift-server/async-http-client.git", from: "1.35.0"),
        .package(url: "https://github.com/ThorFuchs/Swift-JSON.git", from: "1.11.0"),
    ],
    targets: [
        .target(name: "MCPFilesystemRuntime", dependencies: [
            .product(name: "MCPFilesystemHost", package: "swift-mcpfs"),
            .product(name: "MCPFilesystem", package: "swift-mcpfs"),
            .product(name: "MCPFilesystemSDK", package: "MCPFilesystemSDK"),
            .product(name: "MCPFilesystemLinux", package: "swift-mcpfs"),
            .product(name: "MCPClient", package: "swift-mcp-sdk"),
            .product(name: "MCPHTTPClient", package: "swift-mcp-sdk"),
            .product(name: "AsyncHTTPClient", package: "async-http-client"),
        ]),
        .executableTarget(name: "SwiftMCPFSNative", dependencies: ["MCPFilesystemRuntime",
            .product(name: "MCPFilesystemHost", package: "swift-mcpfs"),
            .product(name: "MCPFilesystemLinux", package: "swift-mcpfs"),
            .product(name: "MCPFilesystemMountBroker", package: "swift-mcpfs")]),
        // Qualification-only local server, not a shipping executable.
        .executableTarget(name: "MCPFSRuntimeHTTPFixture", dependencies: [
            .product(name: "MCPSkills", package: "swift-mcp-sdk"),
            .product(name: "MCPServer", package: "swift-mcp-sdk"),
            .product(name: "MCPProtocol", package: "swift-mcp-sdk"),
            .product(name: "MCPHTTP", package: "swift-mcp-sdk"),
            .product(name: "JSON", package: "swift-json")]),
        .testTarget(name: "MCPFilesystemRuntimeTests", dependencies: [
            "MCPFilesystemRuntime",
            .product(name: "MCPFilesystemSDK", package: "MCPFilesystemSDK"),
            .product(name: "MCPHTTPClient", package: "swift-mcp-sdk"),
            .product(name: "MCPSkills", package: "swift-mcp-sdk"),
            .product(name: "MCPSkillsClient", package: "swift-mcp-sdk"),
            .product(name: "AsyncHTTPClient", package: "async-http-client"),
            .product(name: "MCPFilesystemHost", package: "swift-mcpfs"),
            .product(name: "MCPFilesystem", package: "swift-mcpfs"),
            .product(name: "MCPFilesystemLinux", package: "swift-mcpfs"),
            .product(name: "MCPClient", package: "swift-mcp-sdk"),
            .product(name: "MCPServer", package: "swift-mcp-sdk"),
            .product(name: "MCPProtocol", package: "swift-mcp-sdk"),
            .product(name: "MCPHTTP", package: "swift-mcp-sdk"),
            .product(name: "JSON", package: "swift-json"),
        ]),
    ],
    swiftLanguageModes: [.v6]
)
