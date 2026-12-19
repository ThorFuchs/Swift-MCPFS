// swift-tools-version: 6.2
// SPDX-License-Identifier: Apache-2.0
import PackageDescription

let package = Package(
    name: "MCPFilesystemHost",
    products: [
        .library(name: "MCPFilesystemHost", targets: ["MCPFilesystemHost"]),
        .executable(name: "swift-mcpfs", targets: ["SwiftMCPFS"]),
    ],
    targets: [
        .target(name: "MCPFilesystemHost"),
        .executableTarget(name: "SwiftMCPFS", dependencies: ["MCPFilesystemHost"]),
        .testTarget(name: "MCPFilesystemHostTests", dependencies: ["MCPFilesystemHost"]),
    ],
    swiftLanguageModes: [.v6]
)
