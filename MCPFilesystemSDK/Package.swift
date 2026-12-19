// swift-tools-version: 6.4
// SPDX-License-Identifier: Apache-2.0
// PRE-PORT manifest (Swift-MCPFS phase M0). This package still builds against
// the retired Swift-MCP-SDK, pinned to the commit MCPFS was imported from
// (832bab1), and takes the core packages from the Swift-MCPFS root package.
// Phases M2/M3 move it onto the official MCP product and into the root manifest.
// The root package is referenced by its identity, i.e. the checkout directory
// name lower-cased: keep the clone named Swift-MCPFS.
import PackageDescription

// An independent SDK consumer. Never a dependency of the RC1 package.
let package = Package(
    name: "MCPFilesystemSDK",
    platforms: [.macOS(.v15), .iOS(.v18)],
    products: [.library(name: "MCPFilesystemSDK", targets: ["MCPFilesystemSDK"])],
    dependencies: [
        .package(path: ".."),
        .package(url: "https://github.com/ThorFuchs/Swift-MCP-SDK.git", revision: "832bab132a755509906782f8459e41ff7a235cbf"),
        .package(url: "https://github.com/ThorFuchs/Swift-JSON.git", from: "1.11.0"),
        .package(url: "https://github.com/apple/swift-crypto.git", from: "5.2.0"),
    ],
    targets: [
        .target(name: "MCPFilesystemSDK", dependencies: [
            .product(name: "MCPFilesystem", package: "swift-mcpfs"),
            .product(name: "MCPClient", package: "swift-mcp-sdk"),
            .product(name: "MCPSkillsClient", package: "swift-mcp-sdk"),
            .product(name: "MCPProtocol", package: "swift-mcp-sdk"),
            .product(name: "JSON", package: "swift-json"),
            .product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: [.linux])),
        ]),
        .testTarget(name: "MCPFilesystemSDKTests", dependencies: [
            "MCPFilesystemSDK",
            .product(name: "MCPFilesystem", package: "swift-mcpfs"),
            .product(name: "MCPClient", package: "swift-mcp-sdk"),
            .product(name: "MCPProtocol", package: "swift-mcp-sdk"),
            .product(name: "MCPServer", package: "swift-mcp-sdk"),
            .product(name: "MCPInProcess", package: "swift-mcp-sdk"),
            .product(name: "MCPSkills", package: "swift-mcp-sdk"),
            .product(name: "JSON", package: "swift-json"),
        ]),
    ],
    swiftLanguageModes: [.v6]
)

#if os(Linux)
// Fixture-only native executable. Do not import Linux headers on Apple hosts.
package.dependencies.append(.package(url: "https://github.com/swift-server/async-http-client.git", from: "1.35.0"))
package.dependencies.append(.package(url: "https://github.com/swiftlang/swift-subprocess.git", from: "1.0.2"))
package.dependencies.append(.package(url: "https://github.com/apple/swift-system.git", from: "1.8.1"))
package.products.append(.executable(name: "mcpfs-sdk-probe", targets: ["MCPFSInProcessProbe"]))
package.targets.append(.executableTarget(name: "MCPFSInProcessProbe", dependencies: [
    "MCPFilesystemSDK",
    .product(name: "MCPFilesystem", package: "swift-mcpfs"),
    .product(name: "MCPFilesystemLinux", package: "swift-mcpfs"),
    .product(name: "MCPClient", package: "swift-mcp-sdk"),
    .product(name: "MCPProtocol", package: "swift-mcp-sdk"),
    .product(name: "MCPServer", package: "swift-mcp-sdk"),
    .product(name: "MCPInProcess", package: "swift-mcp-sdk"),
    .product(name: "MCPSkills", package: "swift-mcp-sdk"),
    .product(name: "MCPClientStdio", package: "swift-mcp-sdk"),
    .product(name: "MCPStdio", package: "swift-mcp-sdk"),
    .product(name: "MCPHTTP", package: "swift-mcp-sdk"),
    .product(name: "MCPHTTPClient", package: "swift-mcp-sdk"),
    .product(name: "AsyncHTTPClient", package: "async-http-client"),
    .product(name: "Subprocess", package: "swift-subprocess"),
    .product(name: "SystemPackage", package: "swift-system"),
    .product(name: "JSON", package: "swift-json"),
]))
#endif
