// SPDX-License-Identifier: Apache-2.0
import Foundation
import Glibc
import JSON
import MCPProtocol
import MCPClient
import MCPServer
import MCPInProcess
import MCPSkills
import MCPFilesystem
import MCPFilesystemSDK
import MCPFilesystemLinux

// A deterministic qualification fixture, not a production server or launcher.
enum FixtureFailure: Error, Sendable {
    case witness(String)
    case cleanup(original: String, cleanup: String)
}
func require(_ condition: Bool, _ label: String) throws {
    guard condition else { throw FixtureFailure.witness(label) }
}
private func json(_ text: String) throws -> JSON {
    try WireCodec.parse(Array(text.utf8), limits: .balanced).result
}
private func decode(_ data: Data) throws -> JSON {
    try WireCodec.parse(Array(data), limits: .balanced).result
}
private let integer: Int64 = 9_007_199_254_740_993
private let hello = Data("hello from MCPFS\n".utf8)
private let binary = Data([0, 255, 42])
private let demo = "---\nname: demo\ndescription: A demo skill\n---\nRead the reference.\n"
private let extra = "---\nname: extra\ndescription: Another skill\n---\nExtra.\n"

actor Providers {
    private var counts: [String: Int] = [:]
    func record(_ key: String) { counts[key, default: 0] += 1 }
    func snapshot() -> [String: Int] { counts }
}

/// Count actual public Client requests at the transport boundary; delegate the
/// original request/body and backpressure callback without rewriting either.
actor AuditedTransport: ClientTransport {
    private let session: any ClientTransport
    nonisolated let mirrorsToolParameters: Bool
    private var requests: [String: Int] = [:]
    private var named: [String: Int] = [:]
    private var attempts = 0, completed = 0
    init(_ session: any ClientTransport) {
        self.session = session; self.mirrorsToolParameters = session.mirrorsToolParameters
    }
    func exchange(_ request: OutgoingRequest, receive: @escaping @Sendable (Data) async throws -> Void) async throws {
        guard attempts < 128 else { throw FixtureFailure.witness("exchange budget") }
        attempts += 1
        requests[request.method, default: 0] += 1
        if let name = request.name { named[request.method + ":" + name, default: 0] += 1 }
        try await session.exchange(request, receive: receive)
        completed += 1
    }
    struct Snapshot: Sendable {
        let methods: [String: Int], names: [String: Int]
        let attempts: Int, completed: Int
    }
    func snapshot() -> Snapshot {
        .init(methods: requests, names: named, attempts: attempts, completed: completed)
    }
}

func makeFixtureServer(_ providers: Providers) async throws -> Server {
    let echo = ToolRegistration(definition: try json(#"{"name":"echo","inputSchema":{"type":"object"}}"#)) { input, context in
        try context.checkCancellation(); await providers.record("echo")
        guard case .value(let value) = input, value.objectValue != nil else { throw CoreFailure.invalidInput }
        return .object(try JSONObject(members: [
            .init("resultType", value: .string("complete")),
            .init("content", value: .array([])), .init("structuredContent", value: value)
        ]))
    }
    let text = ToolRegistration(definition: try json(#"{"name":"text","inputSchema":{"type":"object"}}"#)) { _, context in
        try context.checkCancellation(); await providers.record("text")
        return try json(#"{"resultType":"complete","content":[{"type":"text","text":"one\ntwo"}]}"#)
    }
    let fail = ToolRegistration(definition: try json(#"{"name":"fail","inputSchema":{"type":"object"}}"#)) { _, context in
        try context.checkCancellation(); await providers.record("fail")
        return try json(#"{"resultType":"complete","content":[{"type":"text","text":"fixture failure"}],"isError":true}"#)
    }
    let denied = ToolRegistration(definition: try json(#"{"name":"denied","inputSchema":{"type":"object"}}"#)) { _, _ in
        await providers.record("denied"); throw FixtureFailure.witness("denied provider entered")
    }
    let resource = ResourceProvider(definition: try json(#"{"uri":"foo://a/b","name":"hello","mimeType":"text/plain"}"#)) { _, context in
        try context.checkCancellation(); await providers.record("hello")
        return try json(#"{"resultType":"complete","contents":[{"uri":"foo://a/b","mimeType":"text/plain","text":"hello from MCPFS\n"}]}"#)
    }
    let blob = ResourceProvider(definition: try json(#"{"uri":"foo://a/binary","name":"binary","mimeType":"application/octet-stream"}"#)) { _, context in
        try context.checkCancellation(); await providers.record("binary")
        return try json(#"{"resultType":"complete","contents":[{"uri":"foo://a/binary","blob":"AP8q"}]}"#)
    }
    let skills = try SkillCatalog([
        SkillSource(path: "demo", files: [SkillFile(path: "SKILL.md", text: demo),
            SkillFile(path: "references/data.bin", contents: Array(binary))]),
        SkillSource(path: "extra", files: [SkillFile(path: "SKILL.md", text: extra)])
    ], configuration: SkillCatalogConfiguration(pageSize: 1))
    return try await Server.make(info: json(#"{"name":"mcpfs-sdk-fixture","version":"1"}"#),
        catalog: ServerCatalog(tools: [echo, text, fail, denied], resources: [resource, blob] + skills.resources(),
            extensions: [skills.registration()]),
        cursors: CursorProtector(keys: [.init(identifier: ScalarText("fixture"), material: Data(repeating: 1, count: 32))],
            active: ScalarText("fixture"), clock: { 1000 }), configuration: ServerConfiguration(pageEntries: 1))
}

func makeFixtureFilesystem(client: Client, audit: AuditedTransport) async throws -> VirtualFilesystem {
    let mount = try await SDKFilesystemBackend.discover(name: "fixture", client: client,
        policy: .init(resources: true, tools: true, skills: true,
                      allowedTools: Set(["echo", "text", "fail"].map { Data($0.utf8) })))
    let expected = Set(["resource:foo://a/b", "resource:foo://a/binary",
        "tool:echo", "tool:text", "tool:fail", "tool:denied",
        "skill:skill://demo/SKILL.md", "skill:skill://demo/references/data.bin", "skill:skill://extra/SKILL.md"])
    try require(mount.items.count == expected.count && Set(mount.items.map { $0.kind.rawValue + ":" + $0.key }) == expected, "exact catalog")
    let discovery = await audit.snapshot()
    try require(discovery.methods == ["server/discover": 1, "tools/list": 4, "resources/list": 5, "skills/list": 2]
                && discovery.attempts == 12 && discovery.completed == 12, "complete paginated catalog")
    return try VirtualFilesystem(mounts: [mount], layout: .merged, hashing: .sdkSHA256)
}

func verifyFixtureAudit(_ a: AuditedTransport.Snapshot) throws {
    try require(a.methods == ["server/discover": 1, "tools/list": 4, "resources/list": 5, "skills/list": 2,
                              "resources/read": 7, "tools/call": 5] && a.attempts == 24 && a.completed == 24, "exact transport counts")
    try require(a.names == ["resources/read:foo://a/b": 2, "resources/read:foo://a/binary": 1,
        "resources/read:skill://demo/SKILL.md": 2, "resources/read:skill://demo/references/data.bin": 1,
        "resources/read:skill://extra/SKILL.md": 1, "tools/call:echo": 3, "tools/call:text": 1, "tools/call:fail": 1], "exact routed identities")
}

private struct Fixture: Sendable {
    let providers: Providers, audit: AuditedTransport
    let session: InProcessSession, client: Client, fs: VirtualFilesystem

    static func make() async throws -> Self {
        let providers = Providers()
        let server = try await makeFixtureServer(providers)
        let principal = VerifiedPrincipal(subject: ScalarText("fixture"), issuer: ScalarText("local"),
            resource: ScalarText("local"), scopes: [])
        let session = try InProcessSession(server: server, principal: principal)
        let audit = AuditedTransport(session), client = Client(transport: audit)
        do {
            let fs = try await makeFixtureFilesystem(client: client, audit: audit)
            try require(await providers.snapshot().isEmpty, "no discovery provider calls")
            return Self(providers: providers, audit: audit, session: session, client: client, fs: fs)
        } catch {
            let original = error
            do { try await session.close() } catch { throw FixtureFailure.cleanup(original: String(describing: original), cleanup: String(describing: error)) }
            throw original
        }
    }

    func finish() async throws {
        // The FUSE driver or self-test has already retired the VFS and joined
        // its request tasks. Close the dedicated SDK session, then prove it is closed.
        try await session.close()
        let p = await providers.snapshot(), a = await audit.snapshot()
        try require(p == ["hello": 2, "binary": 1, "echo": 3, "text": 1, "fail": 1], "exact provider call counts")
        try verifyFixtureAudit(a)
        do {
            _ = try await client.discover()
            throw FixtureFailure.witness("closed session accepted discover")
        } catch InProcessSession.Failure.closed { /* explicit post-close public Client witness */ }
        print("FS02D_SDK_JOIN closed=true discover=1 toolPages=4 resourcePages=5 skillPages=2 resourceReads=7 reads=3 calls=5 echo=3 text=1 fail=1 denied=0")
    }

    func retire(after original: any Error) async throws -> Never {
        await fs.shutdown()
        do { try await session.close() }
        catch { throw FixtureFailure.cleanup(original: String(describing: original), cleanup: String(describing: error)) }
        throw original
    }
}

private func inode(_ view: LinuxFilesystemView, _ path: String) async throws -> UInt64 {
    var result = LinuxFilesystemView.root
    for part in path.split(separator: "/") { result = try await view.lookup(parent: result, name: String(part)) }
    return result
}
private func read(_ view: LinuxFilesystemView, _ ino: UInt64) async throws -> Data {
    let h = try await view.open(ino)
    let bytes = try await view.read(ino, handle: h, offset: 0, count: 1_048_576)
    try await view.release(ino, handle: h)
    return bytes
}
private func invoke(_ view: LinuxFilesystemView, _ ino: UInt64, _ input: Data, status: Int32) async throws -> Data {
    let h = try await view.open(ino)
    for i in stride(from: 0, to: input.count, by: InvocationFrame.payloadCapacity) {
        let bytes = Data(input.dropFirst(i).prefix(InvocationFrame.payloadCapacity))
        _ = try await view.ioctl(ino, handle: h, command: LinuxIOCTL.append, input: InvocationFrame.encode(bytes))
    }
    let result = try await view.ioctl(ino, handle: h, command: LinuxIOCTL.run)
    try require(result.result == status && result.output.isEmpty, "RUN status")
    var bytes = Data()
    while true {
        let next = try await view.ioctl(ino, handle: h, command: LinuxIOCTL.next, outputSize: InvocationFrame.size)
        let chunk = try InvocationFrame.decode(next.output)
        if chunk.isEmpty { break }
        try require(chunk.count <= 1_048_576 - bytes.count, "bounded result")
        bytes.append(chunk)
    }
    do { _ = try await view.ioctl(ino, handle: h, command: LinuxIOCTL.run); throw FixtureFailure.witness("duplicate RUN") }
    catch let error as LinuxFailure where error.errno == EALREADY { }
    try await view.release(ino, handle: h)
    return bytes
}

/// Real public SDK exchange through the Linux view, without a kernel mount.
func selfTest(_ view: LinuxFilesystemView) async throws {
    let first = try await inode(view, "/resources/foo/a/b"), alias = try await inode(view, "/fixture/resources/foo/a/b")
    try require(first == alias, "resource alias")
    try require(try await read(view, first) == hello, "text resource")
    try require(try await read(view, alias) == hello, "alias read")
    try require(try await read(view, inode(view, "/resources/foo/a/binary")) == binary, "binary resource")
    let root = try await inode(view, "/skills/demo/SKILL.md")
    try require(root == (try await inode(view, "/fixture/resources/skill/demo/SKILL.md")), "skill alias")
    try require(try await read(view, root) == Data(demo.utf8), "verified skill")
    try require(try await read(view, inode(view, "/skills/demo/references/data.bin")) == binary, "verified supporting file")
    try require(try await read(view, inode(view, "/skills/extra/SKILL.md")) == Data(extra.utf8), "second skill page")
    let echo = try await inode(view, "/tools/echo")
    let script = try await read(view, echo)
    try require(script == Data("#!/bin/sh\nexec '/opt/mcpfs/bin/mcpfs-invoke' \"$0\" \"$@\"\n".utf8), "script read")
    let d = try await inode(view, "/tools/denied"), dh = try await view.open(d)
    do { _ = try await view.ioctl(d, handle: dh, command: LinuxIOCTL.run); throw FixtureFailure.witness("denied RUN") }
    catch let error as LinuxFailure where error.errno == EACCES { }
    try await view.release(d, handle: dh)
    let simple = try await invoke(view, echo, Data(#"{"fixture":true}"#.utf8), status: 1)
    try require(try decode(simple).objectValue?["fixture"]?.booleanValue == true, "echo")
    let padding = String(repeating: "z", count: 8300)
    let input = Data(("{\"n\":9007199254740993,\"padding\":\"" + padding + "\"}").utf8)
    let output = try decode(await invoke(view, echo, input, status: 1))
    try require(try output.objectValue?["n"]?.numberValue?.integer(as: Int64.self) == integer, "exact large integer")
    try require(output.objectValue?["padding"]?.stringValue == padding, "multiple frames")
    let exact = try decode(await invoke(view, echo, Data(#"{"n":9007199254740993}"#.utf8), status: 1))
    try require(try exact.objectValue?["n"]?.numberValue?.integer(as: Int64.self) == integer, "second integer")
    let text = try decode(await invoke(view, inode(view, "/tools/text"), Data("{}".utf8), status: 3))
    try require(text.stringValue == "one\ntwo", "text status")
    let error = try decode(await invoke(view, inode(view, "/tools/fail"), Data("{}".utf8), status: 2))
    try require(error.objectValue?["isError"]?.booleanValue == true, "tool error envelope")
}

@main struct Probe {
    static func main() async {
        do {
            let args = CommandLine.arguments
            if try await LifecycleFixture.dispatch(Array(args.dropFirst())) { return }
            if try await ExternalFixture.dispatch(Array(args.dropFirst())) { return }
            if args == [args[0], "--self-test"] {
                let fixture = try await Fixture.make()
                do {
                    let view = try await LinuxFilesystemView.create(vfs: fixture.fs, uid: getuid(), gid: getgid(),
                        toolScripts: ToolScriptProjection(helperPath: "/opt/mcpfs/bin/mcpfs-invoke"))
                    try await selfTest(view)
                    await view.shutdown()
                    try await fixture.finish()
                    print("FS02D_SDK_SELFTEST_PASS")
                } catch { try await fixture.retire(after: error) }
                return
            }
            guard args.count == 5, args[1] == "--fuse-fd", args[3] == "--tool-helper",
                  let fd = Int32(args[2]), fd >= 3 else { throw LinuxFailure(EINVAL) }
            var owned = true
            defer { if owned { _ = Glibc.close(fd) } }
            let fixture = try await Fixture.make()
            do {
                let view = try await LinuxFilesystemView.create(vfs: fixture.fs, uid: getuid(), gid: getgid(),
                    toolScripts: ToolScriptProjection(helperPath: args[4]))
                owned = false // serveOwned closes, even on failure
                let receipt = try await FuseDescriptorDriver.serveOwned(fd, view: view, owner: getuid())
                try await fixture.finish()
                print("FS02B_DESCRIPTOR_JOIN negotiated=\(receipt.negotiated) destroyed=\(receipt.destroyed) reads=3 calls=5")
            } catch { try await fixture.retire(after: error) }
        } catch {
            Foundation.FileHandle.standardError.write(Data("FS02D_PROBE_ERROR \(error)\n".utf8)); exit(1)
        }
    }
}
