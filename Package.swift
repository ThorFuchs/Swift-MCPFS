// swift-tools-version: 6.2
// SPDX-License-Identifier: Apache-2.0
//
// Swift-MCPFS root manifest (phase M0). It replaces the per-package manifests of
// the four core packages that came over from Swift-MCP-SDK `Experimental/`.
// The four core packages never import an MCP SDK. Only the adapter
// (MCPFilesystemSDK) and the Linux runtime use the official `MCP` product.
import PackageDescription

let package = Package(
    name: "Swift-MCPFS",
    platforms: [.macOS(.v15), .iOS(.v18)],
    products: [
        .library(name: "MCPFilesystem", targets: ["MCPFilesystem"]),
        .library(name: "MCPFilesystemHost", targets: ["MCPFilesystemHost"]),
        .executable(name: "swift-mcpfs", targets: ["SwiftMCPFS"]),
        .library(name: "MCPFilesystemSDK", targets: ["MCPFilesystemSDK"]),
    ],
    dependencies: [
        .package(url: "https://github.com/modelcontextprotocol/swift-sdk.git", .upToNextMajor(from: "1.0.0")),
        .package(url: "https://github.com/apple/swift-crypto.git", "4.0.0"..<"6.0.0"),
        // TODO(rc.1): replace the revision with tag 0.1.0 (same commit, qualified).
        .package(url: "https://github.com/ThorFuchs/swift-mcp-extensions.git",
                 revision: "8070accc5382fb37eede8be43dc6dca8e4b4f121"),
        .package(url: "https://github.com/swift-server/async-http-client.git", from: "1.37.1"),
    ],
    targets: [
        .target(name: "MCPFilesystem", path: "MCPFilesystem/Sources/MCPFilesystem"),
        .testTarget(name: "MCPFilesystemTests", dependencies: ["MCPFilesystem"],
                    path: "MCPFilesystem/Tests/MCPFilesystemTests"),

        .target(name: "MCPFilesystemHost", path: "MCPFilesystemHost/Sources/MCPFilesystemHost"),
        .executableTarget(name: "SwiftMCPFS", dependencies: ["MCPFilesystemHost"],
                          path: "MCPFilesystemHost/Sources/SwiftMCPFS"),
        .testTarget(name: "MCPFilesystemHostTests", dependencies: ["MCPFilesystemHost"],
                    path: "MCPFilesystemHost/Tests/MCPFilesystemHostTests"),

        .target(name: "MCPFilesystemSDK", dependencies: [
                    "MCPFilesystem",
                    .product(name: "MCP", package: "swift-sdk"),
                    .product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: [.linux])),
                ], path: "MCPFilesystemSDK/Sources/MCPFilesystemSDK"),
        .testTarget(name: "MCPFilesystemSDKTests",
                    dependencies: ["MCPFilesystemSDK", "MCPFilesystem", .product(name: "MCP", package: "swift-sdk")],
                    path: "MCPFilesystemSDK/Tests/MCPFilesystemSDKTests"),
    ],
    swiftLanguageModes: [.v6]
)

#if os(Linux)
// FUSE, ioctl and the mount broker need Linux kernel headers. Do not declare
// them on Apple hosts (their C sources #error outside Linux).
package.products += [
    .library(name: "MCPFilesystemLinux", targets: ["MCPFilesystemLinux"]),
    .library(name: "MCPFilesystemMountBroker", targets: ["MCPFilesystemMountBroker"]),
    .executable(name: "mcpfs-fuse-probe", targets: ["MCPFSFuseProbe"]),
    .executable(name: "mcpfs-invoke", targets: ["MCPFSInvoke"]),
    .library(name: "MCPFilesystemRuntime", targets: ["MCPFilesystemRuntime"]),
    .executable(name: "swift-mcpfs-native", targets: ["SwiftMCPFSNative"]),
]
// Test-only servers for the runtime's HTTP witnesses.
package.dependencies += [
    .package(url: "https://github.com/hummingbird-project/hummingbird.git", .upToNextMajor(from: "2.29.0")),
    .package(url: "https://github.com/swift-server/swift-service-lifecycle.git", .upToNextMajor(from: "2.6.0")),
]
package.targets += [
    .target(name: "CLinuxMCPFS", path: "MCPFilesystemLinux/Sources/CLinuxMCPFS"),
    .target(name: "MCPFilesystemLinux", dependencies: ["CLinuxMCPFS", "MCPFilesystem"],
            path: "MCPFilesystemLinux/Sources/MCPFilesystemLinux"),
    .executableTarget(name: "MCPFSFuseProbe", dependencies: ["MCPFilesystemLinux", "MCPFilesystem"],
                      path: "MCPFilesystemLinux/Sources/MCPFSFuseProbe"),
    .executableTarget(name: "MCPFSInvoke", dependencies: ["MCPFilesystemLinux"],
                      path: "MCPFilesystemLinux/Sources/MCPFSInvoke"),
    .testTarget(name: "MCPFilesystemLinuxTests",
                dependencies: ["MCPFilesystemLinux", "CLinuxMCPFS", "MCPFilesystem"],
                path: "MCPFilesystemLinux/Tests/MCPFilesystemLinuxTests"),

    .target(name: "CMCPFSMountBroker", path: "MCPFilesystemMountBroker/Sources/CMCPFSMountBroker"),
    .target(name: "MCPFilesystemMountBroker", dependencies: ["CMCPFSMountBroker", "MCPFilesystemHost"],
            path: "MCPFilesystemMountBroker/Sources/MCPFilesystemMountBroker"),
    .testTarget(name: "MCPFilesystemMountBrokerTests",
                dependencies: ["MCPFilesystemMountBroker", "MCPFilesystemHost"],
                path: "MCPFilesystemMountBroker/Tests/MCPFilesystemMountBrokerTests"),

    .target(name: "MCPFilesystemRuntime", dependencies: [
                "MCPFilesystemHost", "MCPFilesystem", "MCPFilesystemSDK", "MCPFilesystemLinux",
                .product(name: "MCP", package: "swift-sdk"),
                .product(name: "MCPAsyncHTTPClientTransport", package: "swift-mcp-extensions"),
                .product(name: "AsyncHTTPClient", package: "async-http-client"),
            ], path: "MCPFilesystemRuntime/Sources/MCPFilesystemRuntime"),
    .executableTarget(name: "SwiftMCPFSNative",
                      dependencies: ["MCPFilesystemRuntime", "MCPFilesystemHost", "MCPFilesystemLinux",
                                     "MCPFilesystemMountBroker"],
                      path: "MCPFilesystemRuntime/Sources/SwiftMCPFSNative"),
    .testTarget(name: "MCPFilesystemRuntimeTests", dependencies: [
                    "MCPFilesystemRuntime", "MCPFilesystemSDK", "MCPFilesystemHost", "MCPFilesystem",
                    "MCPFilesystemLinux", "MCPFilesystemMountBroker",
                    .product(name: "MCP", package: "swift-sdk"),
                    .product(name: "MCPAsyncHTTPClientTransport", package: "swift-mcp-extensions"),
                    .product(name: "MCPHTTPEndpoint", package: "swift-mcp-extensions"),
                    .product(name: "MCPHummingbird", package: "swift-mcp-extensions"),
                    .product(name: "AsyncHTTPClient", package: "async-http-client"),
                    .product(name: "Hummingbird", package: "hummingbird"),
                    .product(name: "ServiceLifecycle", package: "swift-service-lifecycle"),
                ], path: "MCPFilesystemRuntime/Tests/MCPFilesystemRuntimeTests"),
]
#endif
