// swift-tools-version: 6.2
// SPDX-License-Identifier: Apache-2.0
import PackageDescription
let package = Package(
    name: "MCPFilesystemMountBroker",
    products: [.library(name: "MCPFilesystemMountBroker", targets: ["MCPFilesystemMountBroker"])],
    dependencies: [.package(path: "../MCPFilesystemHost")],
    targets: [
        .target(name: "CMCPFSMountBroker"),
        .target(name: "MCPFilesystemMountBroker", dependencies: ["CMCPFSMountBroker",
            .product(name: "MCPFilesystemHost", package: "MCPFilesystemHost")]),
        .testTarget(name: "MCPFilesystemMountBrokerTests", dependencies: ["MCPFilesystemMountBroker",
            .product(name: "MCPFilesystemHost", package: "MCPFilesystemHost")]),
    ], swiftLanguageModes: [.v6]
)
