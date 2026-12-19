// SPDX-License-Identifier: Apache-2.0
import Foundation
import Testing
@testable import MCPFilesystem

// Fixtures calculated independently with Python hashlib.sha256. The test provider
// recognizes exact preimages, not a second production hash implementation.
private let vectors: [Data: String] = [
    Data(String(repeating: "a", count: 256).utf8): "02d7160d77e18c6447be80c2e355c7ed4388545271702c50253b0914c65ce5fe",
    Data(String(repeating: "%25", count: 86).utf8): "9fabaf34a0b4ba2353646e37c297e9bdd621e33e49393d42474a70be248755c7",
    Data(("foo://" + String(repeating: "a/", count: 1600)).utf8): "4a032ee08301ef8312002e011556a189803ee4592ef59728e1a46814e7ff34c2",
    Data((String(repeating: "a", count: 250) + "~suffix%3Fq%3Dx").utf8): "61c83a0cc4ddcb10266263bd7515b2d21b88020416e64f4e23c1ac5f673b684e",
    Data(("alpha:" + String(repeating: "x", count: 255)).utf8): "2e4af79277f2ad3c5a5b77b89918120a7a712b05b4784ad550e62859a4b7eaf3"
]
private let fixtureHashing = NamespaceHashing { preimage in
    guard let hex = vectors[preimage] else { throw FilesystemError.invalidCatalog }
    let bytes = Array(hex.utf8)
    func digit(_ b: UInt8) -> UInt8 { b < 58 ? b - 48 : b - 87 }
    return Data(stride(from: 0, to: bytes.count, by: 2).map { digit(bytes[$0]) * 16 + digit(bytes[$0 + 1]) })
}

@Test func referenceDerivedLongNamePreimages() throws {
    let a = String(repeating: "a", count: 256), percent = String(repeating: "%", count: 86)
    #expect(try NamespaceProjection.component(a, hashing: fixtureHashing) == "~sha256-02d7160d77e18c6447be80c2e355c7ed4388545271702c50253b0914c65ce5fe")
    #expect(try NamespaceProjection.component(percent, hashing: fixtureHashing) == "~sha256-9fabaf34a0b4ba2353646e37c297e9bdd621e33e49393d42474a70be248755c7")
    #expect(try NamespaceProjection.uriComponents("foo://" + String(repeating: "a/", count: 1600), hashing: fixtureHashing) == ["foo", "~uri-4a032ee08301ef8312002e011556a189803ee4592ef59728e1a46814e7ff34c2"])
    #expect(try NamespaceProjection.uriComponents("foo://" + String(repeating: "a", count: 250) + "?q=x", hashing: fixtureHashing) == ["foo", "~sha256-61c83a0cc4ddcb10266263bd7515b2d21b88020416e64f4e23c1ac5f673b684e"])
    #expect(try NamespaceProjection.boundedName("alpha:" + String(repeating: "x", count: 255), hashing: fixtureHashing) == "~sha256-2e4af79277f2ad3c5a5b77b89918120a7a712b05b4784ad550e62859a4b7eaf3")
    #expect(throws: FilesystemError.limitExceeded) { try NamespaceProjection.component(a) }
    #expect(throws: FilesystemError.limitExceeded) { try NamespaceProjection.component(String(repeating: "x", count: 65_537), hashing: fixtureHashing) }
    let invalid = NamespaceHashing { _ in Data([0]) }
    #expect(throws: FilesystemError.invalidCatalog) { try NamespaceProjection.component(a, hashing: invalid) }
}

private struct HashBackend: FilesystemBackend {
    func readResource(uri: String) async throws -> Data { Data(uri.utf8) }
    func callTool(name: String, arguments: Data) async throws -> ToolOutput { throw FilesystemError.denied }
}

@Test func longNameKeepsRemoteIdentityAndCollisionFailsClosed() async throws {
    let uri = "foo://" + String(repeating: "a", count: 256)
    let fs = try VirtualFilesystem(mounts: [.init(name: "a", backend: HashBackend(), items: [.init(kind: .resource, key: uri)])], layout: .hierarchical, hashing: fixtureHashing)
    let path = "/a/resources/foo/~sha256-02d7160d77e18c6447be80c2e355c7ed4388545271702c50253b0914c65ce5fe"
    let entry = try await fs.lookup(path)
    #expect(entry.remoteKey?.utf8.elementsEqual(uri.utf8) == true)
    let handle = try await fs.open(path)
    #expect(try await fs.read(handle, offset: 0, count: Int.max) == Data(uri.utf8))
    let collision = NamespaceHashing { _ in Data(repeating: 0, count: 32) }
    #expect(throws: FilesystemError.duplicateIdentity) {
        try VirtualFilesystem(mounts: [.init(name: "a", backend: HashBackend(), items: [.init(kind: .resource, key: uri), .init(kind: .resource, key: "foo://" + String(repeating: "b", count: 256))])], layout: .hierarchical, hashing: collision)
    }
}
