import Foundation
import MCPFilesystem
import Observation
import SampleKit

/// The only address stored by the list is the MCPFS path.
/// Descriptors include the original mount even for merged paths.
@MainActor @Observable
final class Browser {
    var query = ""
    var selection: String? {
        didSet {
            if oldValue != selection { preview = nil }
        }
    }
    private(set) var rows: [EntryDescriptor] = []
    private(set) var preview: String?
    private(set) var message: String?
    private(set) var ready = false

    @ObservationIgnored private var opening: Task<LocalCatalog, Error>?
    @ObservationIgnored private var catalog: LocalCatalog?
    @ObservationIgnored private var stopping = false

    var selected: EntryDescriptor? {
        rows.first { $0.entry.path == selection }
    }

    func start() async {
        guard opening == nil, !stopping else { return }
        let task = Task { try await LocalCatalog.open() }
        opening = task
        do {
            let session = try await task.value
            guard !stopping else { return }
            catalog = session
            ready = true
        } catch {
            if !stopping { message = error.localizedDescription }
        }
    }

    func stop() async {
        stopping = true
        opening?.cancel()
        // Even a connection that finished while Quit was being handled
        // belongs to this window and needs an orderly shutdown.
        if let opening, let session = try? await opening.value {
            await session.close()
        }
        catalog = nil
        opening = nil
        ready = false
    }

    func search() async {
        guard let catalog, !stopping else { return }
        let requested = query
        message = nil
        do {
            let matches = try await catalog.search(requested)
            guard !Task.isCancelled, !stopping, requested == query else { return }
            rows = matches
            if !rows.contains(where: { $0.entry.path == selection }) {
                selection = nil
            }
        } catch {
            if !Task.isCancelled && requested == query {
                message = error.localizedDescription
                rows = []
                selection = nil
            }
        }
    }

    func loadSelection() async {
        preview = nil
        guard let catalog, let path = selection, !stopping else { return }
        message = nil
        do {
            let bytes = try await catalog.read(path)
            guard !Task.isCancelled, !stopping, path == selection else { return }
            preview = Self.format(bytes)
        } catch {
            if !Task.isCancelled && selection == path { message = error.localizedDescription }
        }
    }

    private static func format(_ bytes: Data) -> String {
        if let object = try? JSONSerialization.jsonObject(with: bytes),
           let json = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]) {
            return String(decoding: json, as: UTF8.self)
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    // Optional launch check. Change the same bindings as the list and search
    // field, then await the results of the SwiftUI tasks below each change.
    func verifyWindow() async throws {
        try await waitFor { self.ready && self.rows.count == 5 }
        report("Catalog ready. Checking both echo definitions.")
        query = "echo"
        try await waitFor {
            self.rows.count == 2 && Set(self.rows.compactMap(\.originMount)) == ["garden", "library"]
        }
        report("Checking text selection.")
        query = "Field notes"
        try await waitFor { self.rows.count == 1 && self.rows.first?.originMount == "garden" }
        selection = rows.first?.entry.path
        try await waitFor { self.preview?.contains("seedlings") == true }
        report("Checking JSON selection.")
        query = "Book loans"
        try await waitFor { self.rows.count == 1 && self.rows.first?.originMount == "library" }
        selection = rows.first?.entry.path
        try await waitFor { self.preview?.contains("\"books\"") == true }
        report("Checking the skill definition.")
        query = "count-books"
        try await waitFor { self.rows.count == 1 && self.rows.first?.entry.kind == .skill }
        selection = rows.first?.entry.path
        try await waitFor { self.preview?.contains("# Count books") == true }
    }

    private func waitFor(_ condition: () -> Bool) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(10))
        while !condition() {
            if message != nil || clock.now >= deadline { throw CocoaError(.fileReadUnknown) }
            try await Task.sleep(for: .milliseconds(50))
        }
    }
}
