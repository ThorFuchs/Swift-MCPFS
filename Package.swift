// swift-tools-version: 6.2
// SPDX-License-Identifier: Apache-2.0
//
// Swift-MCPFS root manifest (phase M0). It replaces the per-package manifests of
// the four core packages that came over from Swift-MCP-SDK `Experimental/`.
// The core never imports an MCP SDK.
//
// MCPFilesystemSDK/ and MCPFilesystemRuntime/ keep their own pre-port manifests
// until phases M2/M3 move them onto the official `MCP` product. They are not
// part of this package yet.
import PackageDescription

let package = Package(
    name: "Swift-MCPFS",
    platforms: [.macOS(.v15), .iOS(.v18)],
    products: [
        .library(name: "MCPFilesystem", targets: ["MCPFilesystem"]),
        .library(name: "MCPFilesystemHost", targets: ["MCPFilesystemHost"]),
        .executable(name: "swift-mcpfs", targets: ["SwiftMCPFS"]),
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
]
#endif
