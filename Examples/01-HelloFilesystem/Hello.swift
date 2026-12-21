import SampleKit

@main struct Hello {
    static func main() async throws {
        let catalog = try await LocalCatalog.open()
        do {
            for item in try await catalog.search("") {
                print("\(item.entry.path)  [\(item.originMount ?? "unknown")]")
            }
            // Discovery and metadata search above have not read this resource.
            if let notes = try await catalog.search("Field notes").first {
                let bytes = try await catalog.read(notes.entry.path)
                print(String(decoding: bytes, as: UTF8.self))
            }
        } catch {
            await catalog.close()
            throw error
        }
        await catalog.close()
    }
}
