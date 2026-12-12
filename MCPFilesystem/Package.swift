// swift-tools-version: 6.2
// SPDX-License-Identifier: Apache-2.0
import PackageDescription
let package = Package(
    name: "MCPFilesystem",
    platforms: [.macOS(.v15), .iOS(.v18)],
    products: [.library(name: "MCPFilesystem", targets: ["MCPFilesystem"])],
    targets: [.target(name: "MCPFilesystem"),
              .testTarget(name: "MCPFilesystemTests", dependencies: ["MCPFilesystem"])]
)
