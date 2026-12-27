// swift-tools-version: 6.2
// The program on the website. The site build runs it against the documented release.
import PackageDescription

let package = Package(
    name: "Example",
    platforms: [.macOS(.v15)],
    dependencies: [
        .package(name: "Swift-MCPFS", path: "../../.."),
        .package(url: "https://github.com/modelcontextprotocol/swift-sdk.git", from: "1.0.0"),
    ],
    targets: [
        .executableTarget(name: "Hello", dependencies: [
            .product(name: "MCP", package: "swift-sdk"),
            .product(name: "MCPFilesystem", package: "Swift-MCPFS"),
            .product(name: "MCPFilesystemSDK", package: "Swift-MCPFS"),
        ]),
    ],
    swiftLanguageModes: [.v6]
)
