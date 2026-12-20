import Foundation
import MCP
import MCPFilesystem
import Testing
@testable import SampleKit

@Test func mergedOriginsAndReadOnlyPreviews() async throws {
    let catalog = try await LocalCatalog.open()
    do {
        let entries = try await catalog.search("")
        #expect(entries.count == 5)
        let echoes = try await catalog.search("echo")
        #expect(Set(echoes.map(\.entry.path)) == ["/tools/garden:echo", "/tools/library:echo"])
        #expect(Set(echoes.compactMap(\.originMount)) == ["garden", "library"])
        for echo in echoes {
            #expect(!echo.invocationAllowed)
            let bytes = try await catalog.read(echo.entry.path)
            let definition = try JSONSerialization.jsonObject(with: bytes) as? [String: Any]
            #expect(definition?["name"] as? String == "echo")
        }
        let notes = try #require(try await catalog.search("FIELD NOTES").first)
        let text = try await catalog.read(notes.entry.path)
        #expect(String(decoding: text, as: UTF8.self).contains("seedlings"))
        #expect(try await catalog.search("seedlings").isEmpty)
        let ledger = try #require(try await catalog.search("Book loans").first)
        let json = try await catalog.read(ledger.entry.path)
        #expect(try JSONDecoder().decode([String: Int].self, from: json)["books"] == 12)
        let skill = try #require(entries.first { $0.entry.kind == .skill })
        let instructions = try await catalog.read(skill.entry.path)
        #expect(String(decoding: instructions, as: UTF8.self).contains("# Count books"))
    } catch { await catalog.close(); throw error }
    await withTaskGroup(of: Void.self) { group in
        for _ in 0..<4 { group.addTask { await catalog.close() } }
    }
    await #expect(throws: SampleError.closed) { try await catalog.search("") }
}

@Test func metadataSearchDoesNotOpenAResource() async throws {
    actor Counter {
        var count = 0
        func record() { count += 1 }
    }
    let counter = Counter()
    let server = Server(name: "lazy", version: "1", capabilities: .init(resources: .init()))
    let uri = "sample://lazy/message.txt"
    await server.addResource(Resource(name: "Message", uri: uri)) { _ in
        await counter.record()
        return .init(contents: [.text("hello", uri: uri)])
    }
    let catalog = try await LocalCatalog.open(servers: [server])
    do {
        let match = try #require(try await catalog.search("message").first)
        #expect(await counter.count == 0)
        _ = try await catalog.read(match.entry.path)
        #expect(await counter.count == 1)
    } catch { await catalog.close(); throw error }
    await catalog.close()
}

@Test func retainedSnapshotAndReopen() async throws {
    let result = try await WatchDemo.run()
    #expect(result.before == "revision 1")
    #expect(result.retained == result.before)
    #expect(result.reopened == "revision 2")
}

@Test func watchCancellation() async {
    let task = Task {
        withUnsafeCurrentTask { $0?.cancel() }
        return try await WatchDemo.run()
    }
    await #expect(throws: CancellationError.self) { try await task.value }
}
