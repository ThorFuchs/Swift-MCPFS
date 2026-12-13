// swift-tools-version: 6.4
// SPDX-License-Identifier: Apache-2.0
import PackageDescription

// Independent, Linux-only experimental consumer. Never a root SDK dependency.
let package = Package(
    name: "MCPFilesystemRuntime",
    products: [.library(name: "MCPFilesystemRuntime", targets: ["MCPFilesystemRuntime"]),
               .executable(name: "swift-mcpfs-native", targets: ["SwiftMCPFSNative"]),
               .executable(name: "mcpfs-runtime-http-fixture", targets: ["MCPFSRuntimeHTTPFixture"])],
    dependencies: [
        .package(name: "MCPFilesystemHost", path: "../MCPFilesystemHost"),
        .package(name: "MCPFilesystemMountBroker", path: "../MCPFilesystemMountBroker"),
        .package(name: "MCPFilesystem", path: "../MCPFilesystem"),
        .package(name: "MCPFilesystemSDK", path: "../MCPFilesystemSDK"),
        .package(name: "MCPFilesystemLinux", path: "../MCPFilesystemLinux"),
        .package(name: "Swift-MCP-SDK", path: "../.."),
        .package(url: "https://github.com/swift-server/async-http-client.git", from: "1.35.0"),
        .package(url: "https://github.com/ThorFuchs/Swift-JSON.git", from: "1.11.0"),
    ],
    targets: [
        .target(name: "MCPFilesystemRuntime", dependencies: [
            .product(name: "MCPFilesystemHost", package: "MCPFilesystemHost"),
            .product(name: "MCPFilesystem", package: "MCPFilesystem"),
            .product(name: "MCPFilesystemSDK", package: "MCPFilesystemSDK"),
            .product(name: "MCPFilesystemLinux", package: "MCPFilesystemLinux"),
            .product(name: "MCPClient", package: "Swift-MCP-SDK"),
            .product(name: "MCPHTTPClient", package: "Swift-MCP-SDK"),
            .product(name: "AsyncHTTPClient", package: "async-http-client"),
        ]),
        .executableTarget(name: "SwiftMCPFSNative", dependencies: ["MCPFilesystemRuntime",
            .product(name: "MCPFilesystemHost", package: "MCPFilesystemHost"),
            .product(name: "MCPFilesystemLinux", package: "MCPFilesystemLinux"),
            .product(name: "MCPFilesystemMountBroker", package: "MCPFilesystemMountBroker")]),
        // Qualification-only local server, not a shipping executable.
        .executableTarget(name: "MCPFSRuntimeHTTPFixture", dependencies: [
            .product(name: "MCPSkills", package: "Swift-MCP-SDK"),
            .product(name: "MCPServer", package: "Swift-MCP-SDK"),
            .product(name: "MCPProtocol", package: "Swift-MCP-SDK"),
            .product(name: "MCPHTTP", package: "Swift-MCP-SDK"),
            .product(name: "JSON", package: "swift-json")]),
        .testTarget(name: "MCPFilesystemRuntimeTests", dependencies: [
            "MCPFilesystemRuntime",
            .product(name: "MCPFilesystemSDK", package: "MCPFilesystemSDK"),
            .product(name: "MCPHTTPClient", package: "Swift-MCP-SDK"),
            .product(name: "MCPSkills", package: "Swift-MCP-SDK"),
            .product(name: "MCPSkillsClient", package: "Swift-MCP-SDK"),
            .product(name: "AsyncHTTPClient", package: "async-http-client"),
            .product(name: "MCPFilesystemHost", package: "MCPFilesystemHost"),
            .product(name: "MCPFilesystem", package: "MCPFilesystem"),
            .product(name: "MCPFilesystemLinux", package: "MCPFilesystemLinux"),
            .product(name: "MCPClient", package: "Swift-MCP-SDK"),
            .product(name: "MCPServer", package: "Swift-MCP-SDK"),
            .product(name: "MCPProtocol", package: "Swift-MCP-SDK"),
            .product(name: "MCPHTTP", package: "Swift-MCP-SDK"),
            .product(name: "JSON", package: "swift-json"),
        ]),
    ],
    swiftLanguageModes: [.v6]
)
