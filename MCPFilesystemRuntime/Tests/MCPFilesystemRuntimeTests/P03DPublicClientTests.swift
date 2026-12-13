// SPDX-License-Identifier: Apache-2.0
import Foundation
import Synchronization
import Testing
import JSON
import MCPProtocol
import MCPClient
import MCPSkillsClient

private func wire(_ text: String) throws -> JSON { try WireCodec.parse(Array(text.utf8), limits: .balanced).result }
private struct Step: Sendable {
    let method: String, result: String
    let name: String?
    init(_ method: String, _ result: String, name: String? = nil) { self.method = method; self.result = result; self.name = name }
}
/// Independent response grammar through the public SDK; not a native HTTP claim.
private final class Script: ClientTransport, Sendable {
    let steps: [Step]
    let count = Mutex(0)
    init(_ steps: [Step]) { self.steps = steps }
    var calls: Int { count.withLock { $0 } }
    func exchange(_ request: OutgoingRequest, receive: @escaping @Sendable (Data) async throws -> Void) async throws {
        let i = count.withLock { n in let i = n; n += 1; return i }
        let step = try #require(steps.indices.contains(i) ? steps[i] : nil)
        #expect(request.method == step.method && request.name == step.name)
        let body = try wire(String(decoding: request.body, as: UTF8.self))
        #expect(body.objectValue?["method"]?.stringValue == step.method)
        let response = JSON.object(try JSONObject(members: [
            .init("jsonrpc", value: .string("2.0")), .init("id", value: request.id.value),
            .init("result", value: try wire(step.result))]))
        try await receive(try WireCodec.write(response, limits: .balanced).result)
    }
}
private let uri = "resource://demo/text"
private let dynamicRoot = "skill://demo/SKILL.md"
private let dynamicList = #"{"resultType":"complete","ttlMs":0,"cacheScope":"private","skills":[{"uri":"skill://demo/SKILL.md","frontmatter":{"name":"demo","description":"Demo"},"resources":"dynamic"}]}"#
private let discover = #"{"resultType":"complete","ttlMs":0,"cacheScope":"private","supportedVersions":["2026-07-28"],"capabilities":{"resources":{},"extensions":{"io.modelcontextprotocol/skills":{"directoryRead":true}}}}"#
private let goodPage = #"{"resultType":"complete","resources":[{"uri":"skill://demo/SKILL.md","name":"SKILL.md","mimeType":"text/markdown"},{"uri":"skill://demo/support.txt","name":"support.txt"}]}"#

@Test func p03DExactEnvelopePublicAPI() async throws {
    let payload = #"{"resultType":"complete","ttlMs":9007199254740993,"cacheScope":"private","contents":[{"uri":"resource://demo/text","mimeType":"text/plain","text":"Hällo"},{"uri":"resource://demo/binary","blob":"AAEC/w=="}],"_meta":{"example.org/marker":"retained"}}"#
    let script = Script([.init("resources/read", payload, name: uri), .init("resources/read", payload, name: uri)])
    let client = Client(transport: script), expected = try wire(payload)
    let result = try await client.readResourceResult(uri)
    #expect(result.raw == expected && result.ttlMs == expected.objectValue?["ttlMs"]?.numberValue)
    #expect(result.cacheScope == "private" && script.calls == 1)
    #expect(result.contents == [.text(uri: uri, mimeType: "text/plain", text: "Hällo"),
        .blob(uri: "resource://demo/binary", mimeType: nil, data: Data([0,1,2,255]))])
    #expect(try await client.readResource(uri) == result.contents)
    #expect(script.calls == 2)
}

@Test func p03DLegacyZeroTTLPublicAPI() async throws {
    let payload = #"{"ttlMs":0,"cacheScope":"public","contents":[]}"#
    let script = Script([.init("resources/read", payload, name: uri)])
    let result = try await Client(transport: script).readResourceResult(uri)
    let expected = try wire(#"{"resultType":"complete","ttlMs":0,"cacheScope":"public","contents":[]}"#)
    #expect(result.raw == expected && result.contents.isEmpty && result.cacheScope == "public")
    #expect(try result.ttlMs.integer(as: Int64.self) == 0)
    #expect(script.calls == 1)
}

@Test func p03DInvalidEnvelopeNeverReturnsOrRetries() async throws {
    for payload in [
        #"{"resultType":"complete","cacheScope":"private","contents":[]}"#,
        #"{"resultType":"complete","ttlMs":-1,"cacheScope":"private","contents":[]}"#,
        #"{"resultType":"complete","ttlMs":0.5,"cacheScope":"private","contents":[]}"#,
        #"{"resultType":"complete","ttlMs":0,"cacheScope":"shared","contents":[]}"#,
        #"{"resultType":"complete","ttlMs":0,"cacheScope":"private","contents":[{"uri":"resource://demo/text","blob":"%%%"}]}"#,
        #"{"resultType":"task","ttlMs":0,"cacheScope":"private","contents":[]}"#] {
        let script = Script([.init("resources/read", payload, name: uri), .init("resources/read", payload, name: uri)])
        let client = Client(transport: script)
        await #expect(throws: ClientError.self) { _ = try await client.readResourceResult(uri) }
        await #expect(throws: ClientError.self) { _ = try await client.readResource(uri) }
        #expect(script.calls == 2)
    }
}

@Test func p03DDynamicDirectoryRejectsHostilePages() async throws {
    for payload in [
        #"{"resultType":"complete","resources":[{"uri":"skill://other/secret","name":"secret"}]}"#,
        #"{"resultType":"complete","resources":[{"uri":"skill://demo/a/b","name":"b"}]}"#,
        #"{"resultType":"complete","resources":[{"uri":"skill://demo/%2E%2E","name":"alias"}]}"#,
        #"{"resultType":"complete","resources":[{"uri":"skill://demo/SKILL.md","name":"SKILL.md"},{"uri":"skill://demo/SKILL.md","name":"duplicate"}]}"#,
        #"{"resultType":"complete","resources":[{"uri":"skill://demo/SKILL.md","name":"SKILL.md","mimeType":42}]}"#,
        #"{"resultType":"task","resources":[]}"#] {
        let script = Script([.init("skills/list", dynamicList), .init("server/discover", discover), .init("resources/directory/read", payload)])
        let skills = SkillsClient(client: Client(transport: script))
        let entry = try #require(try await skills.list(includeDynamic: true).items.first)
        let reader = try await skills.openDynamicDirectory(entry)
        await #expect(throws: ClientError.self) { _ = try await reader.nextPage() }
        await #expect(throws: ClientError.self) { _ = try await reader.finish() }
        await #expect(throws: ClientError.self) { _ = try await reader.nextPage() }
        #expect(script.calls == 3)
    }
}

@Test func p03DDynamicAuthorityCannotCrossClientOrReturnWrongFrontmatter() async throws {
    let badRoot = #"{"resultType":"complete","ttlMs":0,"cacheScope":"private","contents":[{"uri":"skill://demo/SKILL.md","text":"---\nname: demo\ndescription: Wrong\n---\n"}]}"#
    let script = Script([.init("skills/list", dynamicList), .init("server/discover", discover),
        .init("resources/directory/read", goodPage), .init("resources/read", badRoot, name: dynamicRoot)])
    let skills = SkillsClient(client: Client(transport: script))
    let entry = try #require(try await skills.list(includeDynamic: true).items.first)
    let foreign = Script([]), other = SkillsClient(client: Client(transport: foreign))
    await #expect(throws: ClientError.self) { _ = try await other.openDynamicDirectory(entry) }
    let reader = try await skills.openDynamicDirectory(entry)
    _ = try #require(try await reader.nextPage())
    #expect(try await reader.nextPage() == nil)
    let authority = try await reader.finish()
    #expect(authority.permits(dynamicRoot) && !authority.permits("skill://demo/new"))
    await #expect(throws: SkillVerificationError.self) { _ = try await other.loadDynamic(authority) }
    await #expect(throws: SkillVerificationError.self) { _ = try await skills.dynamicFile("skill://demo/new", of: authority) }
    #expect(script.calls == 3 && foreign.calls == 0)
    await #expect(throws: SkillVerificationError.self) { _ = try await skills.dynamicFile("skill://demo/support.txt", of: authority) }
    #expect(script.calls == 4) // root verification failed before supporting read
}
