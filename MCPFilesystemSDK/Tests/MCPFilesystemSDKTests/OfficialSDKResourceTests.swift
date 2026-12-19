// SPDX-License-Identifier: Apache-2.0
import Foundation
import Testing
import MCP
import MCPFilesystem
import MCPFilesystemSDK

let liveMarkdown = "---\nname: live\ndescription: A dynamic skill\n---\nLive.\n"
let liveNote = Data("note".utf8)

/// Serves the fixed skills of `fixed` plus one dynamic skill, `skill://live/SKILL.md`,
/// with one supporting file in a subdirectory.
struct DynamicCatalog: SkillCatalog {
    let fixed: InMemorySkillCatalog
    var supportsDirectoryRead: Bool { true }
    static let skill = Skill(uri: "skill://live/SKILL.md",
                             frontmatter: ["name": "live", "description": "A dynamic skill"], resources: .dynamic)

    func listSkills(cursor: String?, context: Server.HandlerContext) async throws -> ListSkills.Result {
        var page = try await fixed.listSkills(cursor: cursor, context: context)
        if page.nextCursor == nil { page.skills.append(Self.skill) }
        return page
    }

    func skill(uri: String, context: Server.HandlerContext) async throws -> Skill? {
        uri == Self.skill.uri ? Self.skill : await fixed.skill(uri: uri, context: context)
    }

    func readResource(uri: String, context: Server.HandlerContext) async throws -> ReadResource.Result? {
        switch uri {
        case Self.skill.uri: return .init(contents: [.text(liveMarkdown, uri: uri, mimeType: "text/markdown")])
        case "skill://live/notes/a.txt": return .init(contents: [.binary(liveNote, uri: uri)])
        default: return await fixed.readResource(uri: uri, context: context)
        }
    }

    func readDirectory(uri: String, cursor: String?, context: Server.HandlerContext) async throws
        -> ReadResourceDirectory.Result? {
        switch uri {
        case "skill://live", "skill://live/":
            return .init(resources: [
                Resource(name: "SKILL.md", uri: Self.skill.uri, mimeType: "text/markdown"),
                Resource(name: "notes", uri: "skill://live/notes", mimeType: ReadResourceDirectory.directoryMIMEType),
            ])
        case "skill://live/notes", "skill://live/notes/":
            return .init(resources: [Resource(name: "a.txt", uri: "skill://live/notes/a.txt")])
        default: return try await fixed.readDirectory(uri: uri, cursor: cursor, context: context)
        }
    }
}

@Test func dynamicSkillProjectionNeedsOptIn() async throws {
    var options = FixtureOptions(); options.dynamicSkill = true
    try await withFixture(options) { client, _, _ in
        let fixedOnly = try await SDKFilesystemBackend.discover(name: "demo", client: client,
            policy: .init(skills: true))
        #expect(!fixedOnly.items.contains { $0.key.hasPrefix("skill://live/") })

        let mount = try await SDKFilesystemBackend.discover(name: "demo", client: client,
            policy: .init(resources: true, skills: true, resourceOptions: .init(dynamicSkills: true)))
        let keys = Set(mount.items.map(\.key))
        #expect(keys.contains("skill://live/SKILL.md"))
        #expect(keys.contains("skill://live/notes/a.txt"))
        #expect(try await mount.backend.readSkill(uri: "skill://live/SKILL.md") == Data(liveMarkdown.utf8))
        #expect(try await mount.backend.readSkill(uri: "skill://live/notes/a.txt") == liveNote)
        await #expect(throws: FilesystemError.denied) {
            try await mount.backend.readSkill(uri: "skill://live/notes/missing.txt")
        }
    }
}

@Test func resourceRepresentations() async throws {
    var options = FixtureOptions(); options.multiPart = true
    try await withFixture(options) { client, _, _ in
        let pair = "resource://demo/pair"
        let exact = try await SDKFilesystemBackend.discover(name: "demo", client: client, policy: .init(resources: true))
        await #expect(throws: SDKProjectionError.ambiguousResourceContents) {
            try await exact.backend.readResource(uri: pair)
        }

        let ordered = try await SDKFilesystemBackend.discover(name: "demo", client: client,
            policy: .init(resources: true, resourceOptions: .init(representation: .orderedContents)))
        let document = try await ordered.backend.readResource(uri: pair)
        let expected = #"{"format":"mcpfs.resource-contents.v1","requestedURI":"resource://demo/pair","contents":["#
            + #"{"uri":"resource://demo/pair","mimeType":"text/plain","text":"a/b \"q\""},"#
            + #"{"uri":"resource://demo/pair","blob":"AP8q"}]}"#
        #expect(String(decoding: document, as: UTF8.self) == expected)

        let envelope = try await SDKFilesystemBackend.discover(name: "demo", client: client,
            policy: .init(resources: true, resourceOptions: .init(representation: .validatedEnvelope)))
        let decoded = try JSONDecoder().decode(ReadResource.Result.self,
                                               from: try await envelope.backend.readResource(uri: pair))
        #expect(decoded.contents.count == 2)
        #expect(decoded.contents[1].body == .blob(support))

        let small = try await SDKFilesystemBackend.discover(name: "demo", client: client,
            policy: .init(resources: true, resourceOptions: .init(representation: .validatedEnvelope)),
            limits: .init(fileBytes: 16))
        await #expect(throws: FilesystemError.limitExceeded) { try await small.backend.readResource(uri: pair) }
    }
}

@Test func concreteTemplateGrantBecomesFile() async throws {
    var options = FixtureOptions(); options.template = true
    try await withFixture(options) { client, _, witness in
        let grant = try ConcreteResourceGrant(template: "resource://demo/items/{id}", arguments: ["id": "7"],
                                              uri: "resource://demo/items/7")
        let mount = try await SDKFilesystemBackend.discover(name: "demo", client: client,
            policy: .init(resources: true, resourceOptions: .init(concreteResources: [grant])))
        let item = try #require(mount.items.first { $0.key == "resource://demo/items/7" })
        #expect(item.displayName == "item")
        #expect(try await mount.backend.readResource(uri: "resource://demo/items/7") == Data("item 7".utf8))
        await #expect(throws: FilesystemError.denied) {
            try await mount.backend.readResource(uri: "resource://demo/items/8")
        }
        #expect(await witness.reads == 1)

        let unknown = try ConcreteResourceGrant(template: "resource://other/{id}", arguments: ["id": "1"],
                                                uri: "resource://other/1")
        await #expect(throws: ResourceFidelityError.unadmittedURI) {
            try await SDKFilesystemBackend.discover(name: "demo", client: client,
                policy: .init(resources: true, resourceOptions: .init(concreteResources: [unknown])))
        }
    }
}

private actor Changes {
    private(set) var acknowledged = 0
    private(set) var changes: [ResourceChange] = []
    func ack() { acknowledged += 1 }
    func add(_ change: ResourceChange) { changes.append(change) }
}

private func watchUpdates(handshakeOnly: Bool) async throws {
    var options = FixtureOptions(); options.subscribe = true; options.handshakeOnly = handshakeOnly
    try await withFixture(options) { client, server, _ in
        let mount = try await SDKFilesystemBackend.discover(name: "demo", client: client,
            policy: .init(resources: true, resourceOptions: .init(watchURIs: [textURI], maximumCacheTTL: .seconds(5))))
        let backend = try #require(mount.backend as? SDKFilesystemBackend)
        let changes = Changes()
        let watcher = Task {
            try await backend.monitorResourceChanges(onAcknowledged: { await changes.ack() }) { change in
                await changes.add(change)
            }
        }
        for _ in 0..<500 where await changes.acknowledged == 0 { try await Task.sleep(for: .milliseconds(10)) }
        try #require(await changes.acknowledged == 1)
        try await server.notify(ResourceUpdatedNotification.message(.init(uri: textURI)))
        for _ in 0..<500 where await changes.changes.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await changes.changes.count == 1)
        watcher.cancel()
        await #expect(throws: (any Error).self) { try await watcher.value }
        // One watch per mount generation.
        await #expect(throws: (any Error).self) {
            try await backend.monitorResourceChanges { _ in }
        }
    }
}

@Test func watchUpdatesAtStatelessRevision() async throws { try await watchUpdates(handshakeOnly: false) }

@Test func watchUpdatesAtHandshakeRevision() async throws { try await watchUpdates(handshakeOnly: true) }

@Test func catalogChangeEndsTheWatch() async throws {
    var options = FixtureOptions(); options.subscribe = true
    try await withFixture(options) { client, server, _ in
        let mount = try await SDKFilesystemBackend.discover(name: "demo", client: client,
            policy: .init(resources: true, resourceOptions: .init(watchCatalogChanges: true)))
        let backend = try #require(mount.backend as? SDKFilesystemBackend)
        let changes = Changes()
        let watcher = Task {
            try await backend.monitorResourceChanges(onAcknowledged: { await changes.ack() }) { change in
                await changes.add(change)
            }
        }
        for _ in 0..<500 where await changes.acknowledged == 0 { try await Task.sleep(for: .milliseconds(10)) }
        try #require(await changes.acknowledged == 1)
        try await server.notify(ResourceListChangedNotification.message())
        await #expect(throws: ResourceFidelityError.watchEnded) { try await watcher.value }
        #expect(await changes.changes.count == 1)
    }
}

@Test func watchNeedsServerSupport() async throws {
    try await withFixture { client, _, _ in
        await #expect(throws: FilesystemError.denied) {
            try await SDKFilesystemBackend.discover(name: "demo", client: client,
                policy: .init(resources: true, resourceOptions: .init(watchURIs: [textURI])))
        }
        let plain = try await SDKFilesystemBackend.discover(name: "demo", client: client, policy: .init(resources: true))
        let backend = try #require(plain.backend as? SDKFilesystemBackend)
        await #expect(throws: FilesystemError.denied) { try await backend.monitorResourceChanges { _ in } }
    }
}
