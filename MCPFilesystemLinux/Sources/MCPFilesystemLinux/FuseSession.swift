// SPDX-License-Identifier: Apache-2.0
import Foundation
import Glibc

/// Single ingress owner, bounded concurrent operation tasks, synchronous
/// nonblocking packet sink. One reply attempt per accepted ordinary request;
/// kernel FORGETs and matched INTERRUPTs intentionally have no reply.
public actor FuseSession {
    private enum State { case awaitingInit, ready, stopping, stopped }
    private struct Work { let task: Task<Void, Never>; var interrupted = false; var terminal = false }
    private struct Result: Sendable {
        var payload = Data(), error: Int32 = 0
        var opened: UInt64? = nil, directory = false
    }
    private let view: LinuxFilesystemView, owner: UInt32, maximum: Int
    private let sink: @Sendable (Data) throws -> Void
    private var state = State.awaitingInit, active: [UInt64: Work] = [:]
    private var failure: LinuxFailure?, shutdownTask: Task<Void, Never>?
    /// Whether `FUSE_INIT` completed.
    public private(set) var negotiated = false
    /// Whether the kernel sent `FUSE_DESTROY`.
    public private(set) var destroyed = false
    /// Creates a session.
    ///
    /// - Parameters:
    ///   - view: The filesystem view to serve.
    ///   - owner: The only user ID whose requests are answered.
    ///   - maximumRequests: Concurrent operations, 1 to 64.
    ///   - sink: Writes one reply packet. A failed write is never retried.
    public init(view: LinuxFilesystemView, owner: UInt32, maximumRequests: Int = 16,
                sink: @escaping @Sendable (Data) throws -> Void) throws {
        guard (1...64).contains(maximumRequests) else { throw LinuxFailure(EINVAL) }
        self.view = view; self.owner = owner; maximum = maximumRequests; self.sink = sink
    }
    /// Whether the session still accepts packets.
    public var accepting: Bool { state == .awaitingInit || state == .ready }
    /// The number of operations still running.
    public var outstanding: Int { active.count }
    private func stop(_ error: LinuxFailure? = nil) {
        if let error, failure == nil { failure = error }
        if accepting { state = .stopping }
        for work in active.values { work.task.cancel() }
    }
    /// A failed write is never replayed. ENOENT is kernel abandonment; otherwise
    /// fail the session and retire all handles at shutdown.
    @discardableResult private func send(_ id: UInt64, _ result: Result) -> Bool {
        do { try sink(FuseWire.reply(id, error: result.error, body: result.payload)); return true }
        catch {
            let error = LinuxFailure.translate(error)
            if error.errno != ENOENT { stop(error) }; return false
        }
    }
    /// Accepts one packet read from the kernel and starts its operation.
    /// - Throws: ``LinuxFailure`` when the packet is malformed or the session
    ///   no longer accepts packets.
    public func accept(_ packet: Data) throws {
        guard accepting else { throw LinuxFailure(ENODEV) }
        do {
            let r = try FuseWire.Request(packet)
            guard active[r.unique] == nil else { throw LinuxFailure(EPROTO) }
            if state == .awaitingInit {
                guard r.opcode == 26 else { throw LinuxFailure(EPROTO) }
                let payload = try FuseWire.negotiate(r)
                guard send(r.unique, .init(payload: payload)) else { throw LinuxFailure(EIO) }
                negotiated = true; state = .ready; return
            }
            switch r.opcode {
            case 26: throw LinuxFailure(EPROTO)
            case 2: try r.size(8); return // frozen inode inventory, no reclamation
            case 42:
                guard r.body.count >= 8, (r.body.count - 8) % 16 == 0,
                      try r.u32(0) == (r.body.count - 8) / 16 else { throw LinuxFailure(EPROTO) }
                return
            case 36:
                try r.size(8); let id = try r.u64(0)
                if let target = active[id], !target.terminal {
                    active[id]!.interrupted = true; target.task.cancel()
                } else { send(r.unique, .init(error: EAGAIN)) }
                return
            case 38:
                try r.size(0); destroyed = true; send(r.unique, .init()); stop(); return
            case 41: throw LinuxFailure(EPROTO) // no notify-retrieve negotiated
            default: break
            }
            // Releases are cleanup, even if a different caller closed the fd.
            let release = r.opcode == 18 || r.opcode == 29
            guard r.uid == owner || release else { send(r.unique, .init(error: EACCES)); return }
            // Reserve a small separate control margin. Losing RELEASE would
            // leak handles; fail the whole session instead if margin exhausted.
            if active.count >= maximum {
                if !release { send(r.unique, .init(error: EAGAIN)); return }
                guard active.count < maximum + 8 else { throw LinuxFailure(ENOSPC) }
            }
            let task = Task {
                let result = await Self.perform(r, view: self.view)
                await self.complete(r, result)
            }
            active[r.unique] = Work(task: task)
        } catch { let e = LinuxFailure.translate(error); stop(e); throw e }
    }
    private func complete(_ r: FuseWire.Request, _ result: Result) async {
        guard let work = active[r.unique] else { return }
        active[r.unique]!.terminal = true
        let interrupted = work.interrupted && r.opcode != 18 && r.opcode != 29
        let delivered = state == .ready && send(r.unique, interrupted ? .init(error: EINTR) : result)
        if (!delivered || interrupted), let handle = result.opened {
            do {
                if result.directory { try await view.releaseDirectory(r.inode, handle: handle) }
                else { try await view.release(r.inode, handle: handle) }
            } catch { stop(LinuxFailure.translate(error)) }
        }
        active.removeValue(forKey: r.unique)
    }
    /// Stop admission, cancel and join all owned cooperative tasks, then retire
    /// the view. A noncooperative backend can delay this join.
    public func shutdown() async throws {
        if let shutdownTask { await shutdownTask.value; if let failure { throw failure }; return }
        stop(); let tasks = active.values.map(\.task)
        let join = Task {
            for task in tasks { await task.value }
            await self.view.shutdown()
            self.state = .stopped
        }
        shutdownTask = join; await join.value
        if let failure { throw failure }
    }
    private static func perform(_ r: FuseWire.Request, view: LinuxFilesystemView) async -> Result {
        do {
            if r.opcode != 18 && r.opcode != 29 { try Task.checkCancellation() }
            let ino = r.inode
            switch r.opcode {
            case 1:
                let child = try await view.lookup(parent: ino, name: r.name())
                return .init(payload: try LinuxReplyPayload.entry(await view.attributes(child)))
            case 3:
                try r.size(16); let flags = try r.u32(0)
                guard flags <= 1 else { throw LinuxFailure(EINVAL) }
                return .init(payload: try LinuxReplyPayload.attributes(await view.attributes(ino, handle: flags == 1 ? r.u64(8) : nil)))
            case 14, 27:
                try r.size(8); let flags = Int32(bitPattern: try r.u32(0)), dir = r.opcode == 27
                let handle: UInt64
                if dir {
                    guard flags & O_ACCMODE == O_RDONLY, flags & (O_CREAT | O_TRUNC | O_APPEND) == 0 else { throw LinuxFailure(EROFS) }
                    handle = try await view.openDirectory(ino)
                } else { handle = try await view.open(ino, flags: flags) }
                return .init(payload: try LinuxReplyPayload.open(handle: handle, directory: dir), opened: handle, directory: dir)
            case 15, 28:
                try r.size(40); let fh = try r.u64(0), off = try r.u64(8), count = Int(try r.u32(16))
                if r.opcode == 28 { return .init(payload: try await view.readDirectory(ino, handle: fh, offset: off, maximumBytes: count)) }
                return .init(payload: try await view.read(ino, handle: fh, offset: off, count: count))
            case 18, 29:
                try r.size(24); let fh = try r.u64(0)
                if r.opcode == 29 { try await view.releaseDirectory(ino, handle: fh) }
                else { try await view.release(ino, handle: fh) }; return .init()
            case 17:
                try r.size(0); _ = try await view.attributes(ino)
                // Synthetic capacity: this is not a storage-backed filesystem.
                var out = Data(repeating: 0, count: 40)
                for value: UInt32 in [4096, 255, 4096, 0, 0, 0, 0, 0, 0, 0] { FuseWire.append(value, to: &out) }
                return .init(payload: out)
            case 22, 23:
                guard r.body.count >= 8, try r.u32(4) == 0 else { throw LinuxFailure(EPROTO) }
                let size = Int(try r.u32(0)), bytes: Data
                if r.opcode == 22 {
                    let name = r.body.dropFirst(8)
                    guard (2...256).contains(name.count), name.last == 0,
                          name.dropLast().allSatisfy({ $0 > 0 && $0 < 128 }) else { throw LinuxFailure(EINVAL) }
                    bytes = try await view.extendedAttribute(ino, name: String(decoding: name.dropLast(), as: UTF8.self))
                } else {
                    try r.size(8)
                    bytes = Data(try await view.extendedAttributeNames(ino).flatMap { Array($0.utf8) + [0] })
                }
                if size == 0 {
                    var out = Data(); FuseWire.append(UInt32(bytes.count), to: &out); FuseWire.append(UInt32(0), to: &out)
                    return .init(payload: out)
                }
                guard size >= bytes.count else { throw LinuxFailure(ERANGE) }
                return .init(payload: bytes)
            case 25:
                try r.size(24); _ = try await view.attributes(ino, handle: r.u64(0)); return .init()
            case 34:
                try r.size(8); let mask = try r.u32(0), attr = try await view.attributes(ino)
                guard mask & ~UInt32(7) == 0, mask & ((attr.mode >> 6) & 7) == mask else { throw LinuxFailure(EACCES) }
                return .init()
            case 39:
                guard r.body.count >= 32, try r.u32(24) == r.body.count - 32 else { throw LinuxFailure(EPROTO) }
                let result = try await view.ioctl(ino, handle: r.u64(0), command: r.u32(12), flags: r.u32(8), input: Data(r.body.dropFirst(32)), outputSize: Int(r.u32(28)))
                return .init(payload: try LinuxReplyPayload.ioctl(result))
            case 4, 6, 8, 9, 10, 11, 12, 13, 16, 21, 24, 35, 43, 45, 47, 51: throw LinuxFailure(EROFS)
            default: throw LinuxFailure(ENOSYS)
            }
        } catch { return .init(error: LinuxFailure.translate(error).errno) }
    }
}
