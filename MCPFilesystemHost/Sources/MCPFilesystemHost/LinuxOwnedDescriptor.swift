// SPDX-License-Identifier: Apache-2.0
#if os(Linux)
import Glibc
import Synchronization

/// Why a descriptor operation failed.
public enum OwnedDescriptorError: Error, Equatable, Sendable {
    /// The descriptor is below 3 or not open.
    case invalidDescriptor
    /// Setting close-on-exec failed; the descriptor was closed.
    case closeOnExecFailed
    /// The descriptor was already taken or closed.
    case alreadyConsumed
    /// Closing the descriptor failed; it is not retried.
    case closeFailed
}

/// Owns an exclusively transferred fd >= 3, not a borrowed descriptor.
/// On success `take` transfers ownership exactly once. Closing never retries
/// a numeric fd (Linux may already have released it even when close fails).
/// This is descriptor custody, not proof of mount identity or device type.
public final class LinuxOwnedDescriptor: Sendable {
    private let owned: Mutex<Int32?>

    /// Takes ownership of `fd` and sets close-on-exec.
    public init(adopting fd: Int32) throws {
        guard fd >= 3 else { throw OwnedDescriptorError.invalidDescriptor }
        let flags = fcntl(fd, F_GETFD)
        guard flags >= 0 else { throw OwnedDescriptorError.invalidDescriptor }
        guard fcntl(fd, F_SETFD, flags | FD_CLOEXEC) == 0 else {
            _ = Glibc.close(fd)
            throw OwnedDescriptorError.closeOnExecFailed
        }
        owned = Mutex(fd)
    }

    deinit { owned.withLock { fd in if let fd { _ = Glibc.close(fd) } } }

    /// Transfers the descriptor to the caller, exactly once.
    /// - Throws: ``OwnedDescriptorError/alreadyConsumed`` on a second call.
    public func take() throws -> Int32 {
        try owned.withLock { fd in
            guard let value = fd else { throw OwnedDescriptorError.alreadyConsumed }
            fd = nil
            return value
        }
    }

    /// Retire an unconsumed handoff. Once taken, only the recipient can close it.
    public func closeIfUnconsumed() throws {
        let value = owned.withLock { fd in let value = fd; fd = nil; return value }
        if let value, Glibc.close(value) != 0 { throw OwnedDescriptorError.closeFailed }
    }
}
#endif
