// SPDX-License-Identifier: Apache-2.0
import Foundation
import Glibc
import Testing
import CLinuxMCPFS
import MCPFilesystem
@testable import MCPFilesystemLinux

private actor MetadataBackend: FilesystemBackend {
    var reads = 0, calls = 0
    func readResource(uri: String) async throws -> Data { reads += 1; return Data("resource".utf8) }
    func readSkill(uri: String) async throws -> Data { reads += 1; return Data("skill".utf8) }
    func callTool(name: String, arguments: Data) async throws -> ToolOutput { calls += 1; return .init(bytes: arguments, isError: false) }
}
private func metadataInode(_ view: LinuxFilesystemView, _ path: String) async throws -> UInt64 {
    var inode = LinuxFilesystemView.root
    for component in path.split(separator: "/") { inode = try await view.lookup(parent: inode, name: String(component)) }
    return inode
}

@Test func catalogMetadataNeverFetchesOrInvokesAndPreservesRawToolJSON() async throws {
    let backend = MetadataBackend()
    let raw = Data(#"{"name":"echo","inputSchema":{"type":"object","properties":{"n":{"const":9007199254740993}}}}"#.utf8)
    let vfs = try VirtualFilesystem(mounts: [.init(name: "alpha", backend: backend, items: [
        .init(kind: .tool, key: "echo", metadata: raw, displayName: "Echo", summary: "Exact integer echo"),
        .init(kind: .resource, key: "demo://catalog/item", displayName: "Resource title", summary: "Resource description"),
        .init(kind: .skill, key: "skill://demo/SKILL.md", displayName: "Skill title", summary: "Skill description"),
    ], allowedTools: [Data("echo".utf8)])], layout: .merged)
    let projection = try ToolScriptProjection(helperPath: "/opt/mcpfs/bin/mcpfs-invoke")
    let view = try await LinuxFilesystemView.create(vfs: vfs, uid: 1000, gid: 1000, toolScripts: projection)
    #expect(try await view.extendedAttribute(1, name: "user.mcp.catalog_version") == Data("1".utf8))
    #expect(try await view.extendedAttribute(1, name: "user.mcp.layout") == Data("merged".utf8))
    let tool = try await metadataInode(view, "/tools/echo")
    #expect(try await view.extendedAttribute(tool, name: "user.mcp.tool_metadata") == raw)
    #expect(try await view.extendedAttribute(tool, name: "user.mcp.kind") == Data("tool".utf8))
    #expect(try await view.extendedAttribute(tool, name: "user.mcp.origin") == Data("alpha".utf8))
    #expect(try await view.extendedAttribute(tool, name: "user.mcp.display_name") == Data("Echo".utf8))
    #expect(try await view.extendedAttribute(tool, name: "user.mcp.description") == Data("Exact integer echo".utf8))
    #expect(try await view.extendedAttribute(tool, name: "user.mcp.mime_type") == Data("text/x-shellscript".utf8))
    let resource = try await metadataInode(view, "/resources/demo/catalog/item")
    #expect(try await view.extendedAttribute(resource, name: "user.mcp.kind") == Data("resource".utf8))
    #expect(try await view.extendedAttribute(resource, name: "user.mcp.uri") == Data("demo://catalog/item".utf8))
    let skill = try await metadataInode(view, "/skills/demo/SKILL.md")
    #expect(try await view.extendedAttribute(skill, name: "user.mcp.kind") == Data("skill".utf8))
    #expect(await backend.reads == 0)
    #expect(await backend.calls == 0)
    await view.shutdown()
}

@Test func catalogMetadataRetainsExactAuthorityAcrossCollisionAliases() async throws {
    let backend = MetadataBackend()
    let composed = "\u{e9}", decomposed = "e\u{301}"
    let vfs = try VirtualFilesystem(mounts: ["alpha", "beta"].map { name in
        Mount(name: name, backend: backend, items: [
            .init(kind: .tool, key: composed, metadata: Data(name.utf8)),
            .init(kind: .tool, key: decomposed, metadata: Data(name.utf8)),
        ])
    }, layout: .merged)
    let view = try await LinuxFilesystemView.create(vfs: vfs, uid: 1000, gid: 1000)
    let c = try await metadataInode(view, "/tools/alpha:%C3%A9")
    let d = try await metadataInode(view, "/tools/alpha:e%CC%81")
    let other = try await metadataInode(view, "/tools/beta:%C3%A9")
    #expect(c != d && c != other)
    #expect(try await view.extendedAttribute(c, name: "user.mcp.name") == Data(composed.utf8))
    #expect(try await view.extendedAttribute(d, name: "user.mcp.name") == Data(decomposed.utf8))
    #expect(try await view.extendedAttribute(c, name: "user.mcp.origin") == Data("alpha".utf8))
    #expect(try await view.extendedAttribute(other, name: "user.mcp.origin") == Data("beta".utf8))
    #expect(await backend.reads == 0)
    #expect(await backend.calls == 0)
    await view.shutdown()
}

@Test func oversizedMetadataRejectsWithoutTruncationOrBackendWork() async throws {
    let backend = MetadataBackend()
    let vfs = try VirtualFilesystem(mounts: [.init(name: "alpha", backend: backend, items: [
        .init(kind: .tool, key: "large", metadata: Data(repeating: 65, count: 65_537)),
    ])], layout: .merged)
    let view = try await LinuxFilesystemView.create(vfs: vfs, uid: 1000, gid: 1000)
    let tool = try await metadataInode(view, "/tools/large")
    await #expect(throws: LinuxFailure(E2BIG)) { try await view.extendedAttribute(tool, name: "user.mcp.tool_metadata") }
    #expect(try await view.extendedAttribute(tool, name: "user.mcp.name") == Data("large".utf8))
    #expect(try await view.extendedAttribute(tool, name: "user.mcp.tool_metadata_size") == Data("65537".utf8))
    #expect(await backend.reads == 0)
    #expect(await backend.calls == 0)
    await view.shutdown()
}

@Test func mountedSearchMatchesVFSFieldsAndSuppressesAliasDuplicates() {
    let skill = MountedEntry(path: "/skills/demo/SKILL.md", kind: .skill, remoteKey: "skill://demo/SKILL.md",
                             origin: "alpha", displayName: "Skill title", summary: "A useful description")
    #expect(MountedCatalog.matches(skill, relativePath: skill.path, layout: "merged", query: "DESCRIPTION", kinds: [.skill]))
    #expect(!MountedCatalog.matches(skill, relativePath: "/resources/skill/demo/SKILL.md", layout: "merged", query: "", kinds: [.skill]))
    #expect(!MountedCatalog.matches(skill, relativePath: "/alpha/skills/demo/SKILL.md", layout: "merged", query: "", kinds: [.skill]))
    #expect(MountedCatalog.matches(skill, relativePath: "/alpha/skills/demo/SKILL.md", layout: "hierarchical", query: "title", kinds: [.skill]))
    #expect(!MountedCatalog.matches(skill, relativePath: skill.path, layout: "merged", query: "skill://", kinds: [.skill]))
    #expect(!MountedCatalog.matches(skill, relativePath: skill.path, layout: "merged", query: "", kinds: [.tool]))
    let asset = MountedEntry(path: "/skills/demo/a.txt", kind: .skill, remoteKey: "skill://demo/a.txt",
                             origin: "alpha", displayName: nil, summary: nil)
    #expect(!MountedCatalog.matches(asset, relativePath: asset.path, layout: "merged", query: "", kinds: [.skill]))
}

@Test func mountedEntryJSONDoesNotEmbedRawToolMetadata() throws {
    let entry = MountedEntry(path: "/mount/tools/tool", kind: .tool, remoteKey: "tool", origin: "alpha",
                             displayName: nil, summary: "quoted \" text\n", toolMetadataBytes: 17)
    let data = try JSONEncoder().encode(entry)
    let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    #expect(object["toolHelpAvailable"] as? Bool == true)
    #expect(object["toolMetadata"] == nil)
    #expect(object["summary"] as? String == entry.summary)
    let large = MountedEntry(path: entry.path, kind: .tool, remoteKey: entry.remoteKey, origin: entry.origin,
                             displayName: nil, summary: nil, toolMetadataBytes: 65_537)
    #expect(!large.toolHelpAvailable)
    let invalid = try JSONDecoder().decode(MountedEntry.self, from: Data(#"{"path":"/tool","kind":"tool","remoteKey":"tool","origin":"a","toolMetadataBytes":-1}"#.utf8))
    #expect(!invalid.toolHelpAvailable)
}

@Test func mountedCatalogRejectsInvalidInputsBeforeAnyPathOperation() {
    for path in ["relative", "/", "/a/../b", "/a/./b", "/a//b", "/a/", "/a\0b"] {
        #expect(throws: MountedCatalogError.invalidInput) { try MountedCatalog.inspect(path: path) }
    }
    #expect(throws: MountedCatalogError.invalidInput) { try MountedCatalog.search(root: "/not-present", query: String(repeating: "a", count: 4097)) }
    #expect(throws: MountedCatalogError.invalidInput) { try MountedCatalog.search(root: "/not-present", query: "", limit: 0) }
    #expect(throws: MountedCatalogError.invalidInput) { try MountedCatalog.search(root: "/not-present", query: "", limit: 4097) }
    #expect(throws: MountedCatalogError.invalidInput) { try MountedCatalog.search(root: "/not-present", query: "", kinds: []) }
}

@Test func metadataOSBoundaryRejectsNonFUSESymlinksAndSpecialFiles() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("mcpfs-catalog-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { do { try FileManager.default.removeItem(at: directory) } catch { Issue.record(error) } }
    let file = directory.appendingPathComponent("file")
    try Data("must not be read".utf8).write(to: file)
    #expect(file.path.withCString { chmod($0, 0o400) } == 0)
    let link = directory.appendingPathComponent("link")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
    let ancestor = directory.appendingPathComponent("ancestor")
    try FileManager.default.createSymbolicLink(at: ancestor, withDestinationURL: directory)
    let fifo = directory.appendingPathComponent("fifo")
    #expect(fifo.path.withCString { mkfifo($0, 0o600) } == 0)
    func opened(_ path: String) -> Int32 {
        var fd: Int32 = -1
        let result = path.withCString { mcpfs_catalog_open($0, 0, &fd) }
        #expect(fd == -1)
        return result
    }
    #expect(opened(link.path) == ELOOP)
    #expect(opened(ancestor.appendingPathComponent("file").path) == ELOOP)
    #expect(opened(file.path) == (getuid() == 0 ? EPERM : ENOTTY))
    #expect(opened(fifo.path) == (getuid() == 0 ? EPERM : ENOTTY))
    // O_PATH inspection of an unwritten FIFO is nonblocking and has no reader.
    let fd = fifo.path.withCString { Glibc.open($0, O_WRONLY | O_NONBLOCK) }
    #expect(fd == -1 && errno == ENXIO)
}
