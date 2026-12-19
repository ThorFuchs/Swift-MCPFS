// swift-tools-version: 6.2
// SPDX-License-Identifier: Apache-2.0
import PackageDescription
let package = Package(
    name: "MCPFilesystemLinux",
    products: [.library(name: "MCPFilesystemLinux", targets: ["MCPFilesystemLinux"]),
               .executable(name: "mcpfs-fuse-probe", targets: ["MCPFSFuseProbe"]),
               .executable(name: "mcpfs-invoke", targets: ["MCPFSInvoke"])],
    dependencies: [.package(path: "../MCPFilesystem")],
    targets: [
        .target(name: "CLinuxMCPFS"),
        .target(name: "MCPFilesystemLinux", dependencies: ["CLinuxMCPFS",
            .product(name: "MCPFilesystem", package: "MCPFilesystem")]),
        .executableTarget(name: "MCPFSFuseProbe", dependencies: ["MCPFilesystemLinux",
            .product(name: "MCPFilesystem", package: "MCPFilesystem")]),
        .executableTarget(name: "MCPFSInvoke", dependencies: ["MCPFilesystemLinux"]),
        .testTarget(name: "MCPFilesystemLinuxTests", dependencies: ["MCPFilesystemLinux", "CLinuxMCPFS",
            .product(name: "MCPFilesystem", package: "MCPFilesystem")])
    ], swiftLanguageModes: [.v6]
)
