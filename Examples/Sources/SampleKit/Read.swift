import Foundation
import MCPFilesystem

func snapshot(_ fs: isolated VirtualFilesystem, path: String) async throws -> Data {
    let handle = try await fs.open(path)
    defer { try? fs.release(handle) }
    try Task.checkCancellation()
    return try fs.read(handle, offset: 0, count: fs.snapshotSize(handle))
}
