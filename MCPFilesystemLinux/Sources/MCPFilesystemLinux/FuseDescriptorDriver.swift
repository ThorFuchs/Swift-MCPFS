// SPDX-License-Identifier: Apache-2.0
import Foundation
import Glibc

/// The mount owner supplies an already-mounted /dev/fuse descriptor. This
/// driver takes ownership, uses one reader and serialized single-packet writes,
/// and closes only after the session has joined its admitted work. The owner
/// remains responsible for mount and unmount. No libfuse or privileged syscall.
public enum FuseDescriptorDriver {
    /// What kind of descriptor the driver serves.
    public enum Channel: Sendable {
        /// A descriptor opened on `/dev/fuse`. The driver checks the device identity.
        case device
        /// A `SOCK_SEQPACKET` socket for tests. Never use it for a real mount.
        case testSocket
    }
    /// How a served session ended.
    public struct Receipt: Sendable {
        /// Whether the kernel completed `FUSE_INIT`.
        public let negotiated: Bool
        /// Whether the kernel sent `FUSE_DESTROY`.
        public let destroyed: Bool
    }
    /// Serves `view` on the descriptor until the kernel ends the session or the
    /// task is cancelled, then closes the descriptor.
    ///
    /// - Parameters:
    ///   - fd: The descriptor to adopt. The driver closes it in every case.
    ///   - view: The filesystem view to serve.
    ///   - owner: The only user ID whose requests are answered.
    ///   - channel: The kind of descriptor; ``Channel/device`` in production.
    /// - Returns: Whether the session was negotiated and destroyed.
    public static func serveOwned(_ fd: Int32, view: LinuxFilesystemView, owner: UInt32,
                                  channel: Channel = .device) async throws -> Receipt {
        guard fd >= 3 else { throw LinuxFailure(EINVAL) }
        defer { _ = Glibc.close(fd) }
        let session: FuseSession
        do {
            var actual = stat()
            guard fstat(fd, &actual) == 0 else { throw LinuxFailure(errno) }
            switch channel {
            case .device:
                var expected = stat()
                guard fstatat(AT_FDCWD, "/dev/fuse", &expected, 0) == 0 else { throw LinuxFailure(errno) }
                guard actual.st_mode & S_IFMT == S_IFCHR, actual.st_rdev == expected.st_rdev else { throw LinuxFailure(ENODEV) }
            case .testSocket:
                var kind: Int32 = 0, length = socklen_t(MemoryLayout<Int32>.size)
                guard getsockopt(fd, SOL_SOCKET, SO_TYPE, &kind, &length) == 0,
                      kind == Int32(SOCK_SEQPACKET.rawValue) else { throw LinuxFailure(EINVAL) }
            }
            let flags = fcntl(fd, F_GETFL)
            guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0,
                  fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 else { throw LinuxFailure(errno) }
            session = try FuseSession(view: view, owner: owner) { packet in
                let n = packet.withUnsafeBytes { p in
                    switch channel {
                    case .device: return Glibc.write(fd, p.baseAddress, p.count)
                    case .testSocket: return Glibc.send(fd, p.baseAddress, p.count, Int32(MSG_NOSIGNAL))
                    }
                }
                if n < 0 { throw LinuxFailure(errno) }
                guard n == packet.count else { throw LinuxFailure(EIO) }
            }
        } catch { await view.shutdown(); throw error }
        var firstFailure: (any Error)?
        do {
            var buffer = Data(count: FuseWire.maximumPacket + 1)
            while await session.accepting {
                try Task.checkCancellation()
                var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                let ready = poll(&p, 1, 50)
                if ready < 0 { if errno == EINTR { continue }; throw LinuxFailure(errno) }
                if ready == 0 { await Task.yield(); continue }
                if p.revents & Int16(POLLNVAL) != 0 { throw LinuxFailure(EBADF) }
                if p.revents & Int16(POLLIN) == 0 {
                    if p.revents & Int16(POLLHUP | POLLERR) != 0 { break }
                    continue
                }
                let n = buffer.withUnsafeMutableBytes { p in
                    switch channel {
                    case .device: return Glibc.read(fd, p.baseAddress, p.count)
                    case .testSocket: return Glibc.recv(fd, p.baseAddress, p.count, Int32(MSG_TRUNC))
                    }
                }
                if n == 0 { break }
                if n < 0 {
                    if errno == ENODEV { break }
                    if errno == EINTR || errno == EAGAIN || errno == ENOENT { continue }
                    throw LinuxFailure(errno)
                }
                guard n <= FuseWire.maximumPacket else { throw LinuxFailure(EPROTO) }
                try await session.accept(Data(buffer.prefix(n)))
            }
        } catch { firstFailure = error }
        do { try await session.shutdown() } catch { if firstFailure == nil { firstFailure = error } }
        if let firstFailure { throw firstFailure }
        let receipt = await Receipt(negotiated: session.negotiated, destroyed: session.destroyed)
        guard receipt.negotiated else { throw LinuxFailure(EPROTO) }
        return receipt
    }
}
