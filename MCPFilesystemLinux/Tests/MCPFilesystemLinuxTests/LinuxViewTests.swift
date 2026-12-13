// SPDX-License-Identifier: Apache-2.0
import Foundation
import Glibc
import Testing
import MCPFilesystem
import MCPFilesystemLinux
import CLinuxMCPFS

private actor Backend: FilesystemBackend {
    var reads = 0, calls = 0
    var bytes = Data([1, 2, 3])
    var suspendRead = false, suspendCall = false
    var readWaiter: CheckedContinuation<Void, Never>?, callWaiter: CheckedContinuation<Void, Never>?
    func set(_ value: Data) { bytes = value }
    func holdRead() { suspendRead = true }
    func holdCall() { suspendCall = true }
    func readEntered() -> Bool { readWaiter != nil }
    func callEntered() -> Bool { callWaiter != nil }
    func resumeRead() { suspendRead = false; readWaiter?.resume(); readWaiter = nil }
    func resumeCall() { suspendCall = false; callWaiter?.resume(); callWaiter = nil }
    func readResource(uri: String) async throws -> Data {
        reads += 1; let result = bytes
        if suspendRead && readWaiter == nil { await withCheckedContinuation { readWaiter = $0 } }
        return result
    }
    func readSkill(uri: String) async throws -> Data { try await readResource(uri: uri) }
    func callTool(name: String, arguments: Data) async throws -> ToolOutput {
        calls += 1
        if suspendCall { await withCheckedContinuation { callWaiter = $0 } }
        return .init(bytes: arguments, isError: false, projection: .init(bytes: arguments, status: .json))
    }
}
private func mount(_ name: String, _ b: Backend, allow: Bool = true) -> Mount {
    .init(name: name, backend: b, items: [
        .init(kind: .resource, key: "foo://a/b"),
        .init(kind: .skill, key: "skill://demo/SKILL.md"),
        .init(kind: .tool, key: "run", metadata: Data("metadata".utf8))
    ], allowedTools: allow ? [Data("run".utf8)] : [])
}
private func make(_ mounts: [Mount], handles: Int = 64) async throws -> LinuxFilesystemView {
    let vfs = try VirtualFilesystem(mounts: mounts, layout: .merged)
    return try await LinuxFilesystemView.create(vfs: vfs, uid: 1001, gid: 1002, maximumHandles: handles)
}
private func inode(_ view: LinuxFilesystemView, _ path: String) async throws -> UInt64 {
    var current = LinuxFilesystemView.root
    for part in path.split(separator: "/") { current = try await view.lookup(parent: current, name: String(part)) }
    return current
}
private struct Dirent: Equatable {
    let inode: UInt64, next: UInt64, type: UInt32, name: String
}
/// Independent reader of Linux fuse_dirent native layout on the test host.
private func decode(_ data: Data) throws -> [Dirent] {
    var rows: [Dirent] = [], offset = 0
    while offset < data.count {
        guard data.count - offset >= 24 else { throw LinuxFailure(EIO) }
        let fields = data.withUnsafeBytes { p in
            (p.loadUnaligned(fromByteOffset: offset, as: UInt64.self),
             p.loadUnaligned(fromByteOffset: offset + 8, as: UInt64.self),
             p.loadUnaligned(fromByteOffset: offset + 16, as: UInt32.self),
             p.loadUnaligned(fromByteOffset: offset + 20, as: UInt32.self))
        }
        let end = offset + 24 + Int(fields.2), aligned = (end + 7) & ~7
        guard fields.2 > 0, aligned <= data.count, data[end..<aligned].allSatisfy({ $0 == 0 }) else { throw LinuxFailure(EIO) }
        rows.append(.init(inode: fields.0, next: fields.1, type: fields.3,
                          name: String(decoding: data[(offset + 24)..<end], as: UTF8.self)))
        offset = aligned
    }
    return rows
}

@Test func stableInodesAndAliasAuthority() async throws {
    let a = Backend(), b = Backend()
    let view = try await make([mount("alpha", a), mount("beta", b, allow: false)])
    let x = try await inode(view, "/alpha/skills/demo/SKILL.md")
    let y = try await inode(view, "/alpha/resources/skill/demo/SKILL.md")
    let z = try await inode(view, "/skills/alpha:demo/SKILL.md")
    let other = try await inode(view, "/skills/beta:demo/SKILL.md")
    #expect(x == y && y == z && x != other)
    let attr = try await view.attributes(x)
    #expect(attr.links == 4 && attr.mode == 0o100400 && attr.uid == 1001 && attr.gid == 1002)
    #expect(!attr.sizeKnown && attr.size == 0)
    let root = try await view.attributes(1)
    #expect(root.links == 7 && root.mode == 0o40500 && root.sizeKnown)
    let second = try await make([mount("beta", b, allow: false), mount("alpha", a)])
    #expect(try await inode(second, "/skills/alpha:demo/SKILL.md") == x)
    #expect(await a.reads == 0)
    #expect(await b.reads == 0)
    #expect(await a.calls == 0)
    await view.shutdown(); await second.shutdown()
}

@Test func directoryBytesAndResumeCookies() async throws {
    let view = try await make([mount("alpha", Backend())])
    let fh = try await view.openDirectory(1)
    let first = try decode(await view.readDirectory(1, handle: fh, offset: 0, maximumBytes: 64))
    #expect(first.map(\.name) == [".", ".."])
    #expect(first.map(\.inode) == [1, 1])
    #expect(first.map(\.next) == [1, 2])
    #expect(first.allSatisfy { $0.type == UInt32(DT_DIR) })
    let rest = try decode(await view.readDirectory(1, handle: fh, offset: 2, maximumBytes: 4096))
    #expect(rest.map(\.name) == ["alpha", "resources", "skills", "tools"])
    #expect(rest.map(\.next) == [3, 4, 5, 6])
    #expect(try await view.readDirectory(1, handle: fh, offset: 6, maximumBytes: 32).isEmpty)
    await #expect(throws: LinuxFailure(EINVAL)) { try await view.readDirectory(1, handle: fh, offset: 7, maximumBytes: 32) }
    await #expect(throws: LinuxFailure(EINVAL)) { try await view.readDirectory(1, handle: fh, offset: 0, maximumBytes: 31) }
    let dir = try await inode(view, "/alpha")
    #expect(try await view.lookup(parent: dir, name: "..") == 1)
    await #expect(throws: LinuxFailure(EBADF)) { try await view.readDirectory(dir, handle: fh, offset: 0, maximumBytes: 32) }
    try await view.releaseDirectory(1, handle: fh)
    await #expect(throws: LinuxFailure(EBADF)) { try await view.releaseDirectory(1, handle: fh) }
    await view.shutdown()
}

@Test func snapshotAttributesAndReadOnlyFlags() async throws {
    let b = Backend(), view = try await make([mount("a", b)])
    let ino = try await inode(view, "/resources/foo/a/b"), tool = try await inode(view, "/tools/run")
    await #expect(throws: LinuxFailure(EROFS)) { try await view.open(ino, flags: O_WRONLY) }
    await #expect(throws: LinuxFailure(EROFS)) { try await view.open(ino, flags: O_RDONLY | O_TRUNC) }
    await #expect(throws: LinuxFailure(EISDIR)) { try await view.open(1) }
    let toolAttr = try await view.attributes(tool)
    #expect(toolAttr.sizeKnown && toolAttr.size == 8 && toolAttr.mode == 0o100400)
    let a = try await view.open(ino)
    await b.set(Data([9]))
    let c = try await view.open(ino)
    #expect(try await view.attributes(ino).size == 1)
    #expect(try await view.attributes(ino, handle: a).size == 3)
    #expect(try await view.attributes(ino, handle: c).size == 1)
    #expect(try await view.read(ino, handle: a, offset: 1, count: 10) == Data([2, 3]))
    #expect(try await view.read(ino, handle: a, offset: UInt64.max, count: 10).isEmpty)
    await #expect(throws: LinuxFailure(EBADF)) { try await view.read(tool, handle: a, offset: 0, count: 1) }
    await #expect(throws: LinuxFailure(EINVAL)) { try await view.read(ino, handle: a, offset: 0, count: Int.max) }
    await #expect(throws: LinuxFailure(ENOTTY)) { try await view.ioctl(ino, handle: a, command: LinuxIOCTL.run) }
    try await view.release(ino, handle: a)
    await #expect(throws: LinuxFailure(EBADF)) { try await view.attributes(ino, handle: a) }
    await view.shutdown()
}

@Test func nativeIOCTLNumbersAndFrameDispatch() async throws {
    #expect(LinuxIOCTL.append == 0x50004d70)
    #expect(LinuxIOCTL.run == 0x00004d71)
    #expect(LinuxIOCTL.next == 0x90004d72)
    let a = Backend(), b = Backend(), view = try await make([mount("a", a), mount("b", b, allow: false)])
    let tool = try await inode(view, "/tools/a:run"), denied = try await inode(view, "/tools/b:run")
    let h = try await view.open(tool), d = try await view.open(denied)
    await #expect(throws: LinuxFailure(EACCES)) { try await view.ioctl(denied, handle: d, command: LinuxIOCTL.run) }
    await #expect(throws: LinuxFailure(ENOTTY)) { try await view.ioctl(tool, handle: h, command: LinuxIOCTL.run, flags: 1) }
    await #expect(throws: LinuxFailure(ENOTTY)) { try await view.ioctl(tool, handle: h, command: 0) }
    await #expect(throws: LinuxFailure(EINVAL)) { try await view.ioctl(tool, handle: h, command: LinuxIOCTL.append, input: Data([1])) }
    await #expect(throws: LinuxFailure(EAGAIN)) { try await view.ioctl(tool, handle: h, command: LinuxIOCTL.next, outputSize: 4096) }
    let payload = Data(repeating: 42, count: 4092)
    _ = try await view.ioctl(tool, handle: h, command: LinuxIOCTL.append, input: InvocationFrame.encode(payload))
    _ = try await view.ioctl(tool, handle: h, command: LinuxIOCTL.append, input: InvocationFrame.encode(Data([9])))
    #expect(await a.calls == 0)
    let run = try await view.ioctl(tool, handle: h, command: LinuxIOCTL.run)
    #expect(run.result == 1 && run.output.isEmpty)
    let first = try await view.ioctl(tool, handle: h, command: LinuxIOCTL.next, outputSize: 4096)
    let second = try await view.ioctl(tool, handle: h, command: LinuxIOCTL.next, outputSize: 4096)
    let eof = try await view.ioctl(tool, handle: h, command: LinuxIOCTL.next, outputSize: 4096)
    #expect(try InvocationFrame.decode(first.output) == payload)
    #expect(try InvocationFrame.decode(second.output) == Data([9]))
    #expect(try InvocationFrame.decode(eof.output).isEmpty)
    await #expect(throws: LinuxFailure(EALREADY)) { try await view.ioctl(tool, handle: h, command: LinuxIOCTL.run) }
    #expect(await a.calls == 1)
    #expect(await b.calls == 0)
    await view.shutdown()
}

@Test func boundedAdmissionAndPendingOpenCancellation() async throws {
    let b = Backend(), view = try await make([mount("a", b)], handles: 1)
    let ino = try await inode(view, "/resources/foo/a/b")
    await b.holdRead()
    let open = Task { try await view.open(ino) }
    for _ in 0..<1000 { if await b.readEntered() { break }; try await Task.sleep(for: .milliseconds(1)) }
    guard await b.readEntered() else { open.cancel(); await b.resumeRead(); Issue.record("no suspended read"); return }
    await #expect(throws: LinuxFailure(EMFILE)) { try await view.openDirectory(1) }
    open.cancel(); await b.resumeRead()
    await #expect(throws: LinuxFailure(EINTR)) { try await open.value }
    let h = try await view.open(ino)
    try await view.release(ino, handle: h)
    let d = try await view.openDirectory(1)
    try await view.releaseDirectory(1, handle: d)
    await view.shutdown()
    await #expect(throws: LinuxFailure(ENODEV)) { try await view.attributes(1) }
}

@Test func staleOpenCannotRollBackObservedSize() async throws {
    let b = Backend(), view = try await make([mount("a", b)])
    let ino = try await inode(view, "/resources/foo/a/b")
    await b.holdRead()
    let old = Task { try await view.open(ino) }
    for _ in 0..<1000 { if await b.readEntered() { break }; try await Task.sleep(for: .milliseconds(1)) }
    guard await b.readEntered() else { old.cancel(); await b.resumeRead(); Issue.record("no suspended read"); return }
    await b.set(Data([9]))
    let fresh = try await view.open(ino)
    await b.resumeRead()
    let prior = try await old.value
    #expect(try await view.attributes(ino).size == 1)
    #expect(try await view.attributes(ino, handle: prior).size == 3)
    #expect(try await view.attributes(ino, handle: fresh).size == 1)
    await view.shutdown()
}

@Test func releasedRunningIOCTLCannotPublish() async throws {
    let b = Backend(), view = try await make([mount("a", b)])
    let ino = try await inode(view, "/tools/run"), h = try await view.open(ino)
    await b.holdCall()
    let run = Task { try await view.ioctl(ino, handle: h, command: LinuxIOCTL.run) }
    for _ in 0..<1000 { if await b.callEntered() { break }; try await Task.sleep(for: .milliseconds(1)) }
    guard await b.callEntered() else { run.cancel(); await b.resumeCall(); Issue.record("no suspended call"); return }
    await #expect(throws: LinuxFailure(EALREADY)) { try await view.ioctl(ino, handle: h, command: LinuxIOCTL.run) }
    try await view.release(ino, handle: h)
    await b.resumeCall()
    await #expect(throws: LinuxFailure(EBADF)) { try await run.value }
    #expect(await b.calls == 1)
    await view.shutdown()
}

@Test func failedCatalogAdmissionLeavesVFSOwnedByCaller() async throws {
    let b = Backend(), fs = try VirtualFilesystem(mounts: [mount("a", b)], layout: .merged)
    await #expect(throws: LinuxFailure(ENOSPC)) { try await LinuxFilesystemView.create(vfs: fs, uid: 1, gid: 1, maximumEntries: 1) }
    await #expect(throws: LinuxFailure(ENOSPC)) { try await LinuxFilesystemView.create(vfs: fs, uid: 1, gid: 1, maximumCatalogBytes: 1) }
    #expect(try await fs.lookup("/").kind == .directory)
    #expect(await b.reads == 0)
    await fs.shutdown()
}

@Test func nativeReplyPayloadsUseKernelLayouts() async throws {
    let view = try await make([mount("a", Backend())])
    let ino = try await inode(view, "/tools/run"), fh = try await view.open(ino)
    let attr = try await view.attributes(ino, handle: fh)
    let entry = try LinuxReplyPayload.entry(attr), get = try LinuxReplyPayload.attributes(attr)
    func u64(_ d: Data, _ i: Int) -> UInt64 { d.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: i, as: UInt64.self) } }
    func u32(_ d: Data, _ i: Int) -> UInt32 { d.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: i, as: UInt32.self) } }
    #expect(entry.count == 128 && get.count == 104)
    #expect(u64(entry, 0) == ino && u64(entry, 8) == 1)
    #expect(entry[16..<40].allSatisfy { $0 == 0 })
    #expect(get[0..<16].allSatisfy { $0 == 0 })
    #expect(u64(entry, 40) == ino && u64(entry, 48) == 8)
    #expect(u32(get, 16 + 60) == attr.mode && u32(get, 16 + 64) == attr.links)
    #expect(u32(get, 16 + 68) == 1001 && u32(get, 16 + 72) == 1002)
    let open = try LinuxReplyPayload.open(handle: fh)
    #expect(open.count == 16 && u64(open, 0) == fh && u32(open, 8) == 1)
    #expect(u32(try LinuxReplyPayload.open(handle: fh, directory: true), 8) == 0)
    let run = try await view.ioctl(ino, handle: fh, command: LinuxIOCTL.run)
    let wire = try LinuxReplyPayload.ioctl(run)
    #expect(wire.count == 16 && u32(wire, 0) == 1 && wire[4...].allSatisfy { $0 == 0 })
    let next = try await view.ioctl(ino, handle: fh, command: LinuxIOCTL.next, outputSize: 4096)
    let wireNext = try LinuxReplyPayload.ioctl(next)
    #expect(wireNext.count == 4112 && Data(wireNext.dropFirst(16)) == next.output)
    #expect(throws: LinuxFailure(EINVAL)) { try LinuxReplyPayload.open(handle: 0) }
    await view.shutdown()
}

@Test func optInToolScriptAndExactMetadataKeepAuthority() async throws {
    let a = Backend(), b = Backend()
    let projection = try ToolScriptProjection(helperPath: "/opt/mcpfs/bin/mcpfs-invoke")
    let fs = try VirtualFilesystem(mounts: [mount("alpha", a), mount("beta", b, allow: false)], layout: .merged)
    let view = try await LinuxFilesystemView.create(vfs: fs, uid: 1001, gid: 1002, toolScripts: projection)
    let ino = try await inode(view, "/tools/alpha:run"), alias = try await inode(view, "/alpha/tools/run")
    let denied = try await inode(view, "/tools/beta:run")
    #expect(ino == alias && ino != denied)
    let attr = try await view.attributes(ino), deniedAttr = try await view.attributes(denied)
    #expect(attr.mode == 0o100500 && deniedAttr.mode == 0o100400 && attr.size > 8)
    let h = try await view.open(alias), d = try await view.open(denied)
    let body = try await view.read(ino, handle: h, offset: 0, count: 4096)
    #expect(body == Data("#!/bin/sh\nexec '/opt/mcpfs/bin/mcpfs-invoke' \"$0\" \"$@\"\n".utf8))
    #expect(attr.size == body.count)
    #expect(try await view.attributes(ino, handle: h).size == body.count)
    #expect(try await view.read(ino, handle: h, offset: 10, count: 5) == Data(body[10..<15]))
    #expect(try await view.read(denied, handle: d, offset: 0, count: 4096) == Data("metadata".utf8))
    #expect(try await view.extendedAttributeNames(ino) == ["user.mcp.kind", "user.mcp.mime_type", "user.mcp.name", "user.mcp.origin", "user.mcp.tool_metadata", "user.mcp.tool_metadata_size"])
    #expect(try await view.extendedAttribute(ino, name: "user.mcp.name") == Data("run".utf8))
    #expect(try await view.extendedAttribute(alias, name: "user.mcp.mime_type") == Data("text/x-shellscript".utf8))
    #expect(try await view.extendedAttributeNames(denied) == ["user.mcp.kind", "user.mcp.name", "user.mcp.origin", "user.mcp.tool_metadata", "user.mcp.tool_metadata_size"])
    let res = try await inode(view, "/alpha/resources/foo/a/b")
    #expect(try await view.extendedAttribute(res, name: "user.mcp.uri") == Data("foo://a/b".utf8))
    await #expect(throws: LinuxFailure(ENODATA)) { try await view.extendedAttribute(res, name: "user.mcp.mime_type") }
    #expect(await a.calls == 0)
    #expect(await b.calls == 0)
    #expect(await a.reads == 0)
    await #expect(throws: LinuxFailure(EACCES)) { try await view.ioctl(denied, handle: d, command: LinuxIOCTL.run) }
    _ = try await view.ioctl(ino, handle: h, command: LinuxIOCTL.append, input: InvocationFrame.encode(Data("{}".utf8)))
    #expect(try await view.ioctl(ino, handle: h, command: LinuxIOCTL.run).result == 1)
    #expect(await a.calls == 1)
    await view.shutdown()
}
