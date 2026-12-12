// SPDX-License-Identifier: Apache-2.0
import Foundation
import Testing
import JSON
import MCPProtocol
import MCPClient
import MCPFilesystem
@testable import MCPFilesystemSDK

@Test func referenceOutputSelectionPreservesJSONKinds() throws {
    let fixtures: [(String, ToolProjection.Status, String)] = [
        (#"{"resultType":"complete","content":[{"type":"text","text":"ignored"}],"isError":true}"#, .error, #"{"resultType":"complete","content":[{"type":"text","text":"ignored"}],"isError":true}"#),
        (#"{"resultType":"complete","content":[{"type":"text","text":"ignored"}],"structuredContent":null}"#, .json, "null"),
        (#"{"resultType":"complete","content":[],"structuredContent":{"n":9007199254740993}}"#, .json, #"{"n":9007199254740993}"#),
        (#"{"resultType":"complete","content":[{"type":"text","text":"hello\nworld"}]}"#, .text, #""hello\nworld""#),
        (#"{"resultType":"complete","content":[{"type":"text","text":"annotated","annotations":{"audience":["user"]}}]}"#, .json, #"[{"type":"text","text":"annotated","annotations":{"audience":["user"]}}]"#),
        (#"{"resultType":"complete","content":[{"type":"text","text":"one"},{"type":"text","text":"two"}]}"#, .json, #"[{"type":"text","text":"one"},{"type":"text","text":"two"}]"#)
    ]
    for (input, status, expected) in fixtures {
        let raw = try WireCodec.parse(Array(input.utf8), limits: .balanced).result
        let original = try WireCodec.write(raw, limits: .balanced).result
        let projection = try SDKToolProjection.select(ToolResult(raw), rawBytes: original, limits: .balanced)
        #expect(projection.status == status)
        #expect(try WireCodec.parse(Array(projection.bytes), limits: .balanced).result == WireCodec.parse(Array(expected.utf8), limits: .balanced).result)
        if status == .error { #expect(projection.bytes == original) }
    }
}

@Test func sdkCryptoProviderMatchesIndependentDigest() throws {
    let name = String(repeating: "a", count: 256)
    #expect(try NamespaceProjection.component(name, hashing: .sdkSHA256) == "~sha256-02d7160d77e18c6447be80c2e355c7ed4388545271702c50253b0914c65ce5fe")
}
