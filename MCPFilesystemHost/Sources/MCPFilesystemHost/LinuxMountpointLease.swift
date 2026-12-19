// SPDX-License-Identifier: Apache-2.0
#if os(Linux)
import Glibc

/// Why a mountpoint was refused.
public enum MountpointError: String, Error, Equatable, Sendable {
    /// The path is not an absolute, clean path.
    case invalidPath
    /// A component could not be opened without following a symbolic link.
    case inaccessible
    /// The directory is not owned by the caller with owner-only permissions.
    case notPrivate
    /// The directory is not empty.
    case notEmpty
    /// The directory changed after it was pinned.
    case identityChanged
    /// Inspecting the directory failed.
    case inspectionFailed
}

/// Non-Sendable, descriptor-owned Linux preflight. Walk every component with
/// openat/O_NOFOLLOW, pin the final directory, and check its actual uid/mode
/// and contents. This is not permission to mount: the later mount owner must
/// bind the mount operation to the admitted descriptor and verify mount identity.
public final class LinuxMountpointLease {
    private let descriptor: Int32
    private let path: String
    private let device: dev_t, inode: ino_t

    /// Opens and checks the plan's mountpoint, keeping it pinned.
    /// - Throws: ``MountpointError``.
    public init(plan: MountPlan) throws {
        let fd = try Self.openDirectory(plan.mountpoint)
        do {
            let info = try Self.inspect(fd)
            descriptor = fd; path = plan.mountpoint
            device = info.st_dev; inode = info.st_ino
        } catch {
            _ = Glibc.close(fd)
            throw error
        }
    }

    deinit { _ = Glibc.close(descriptor) }

    /// A snapshot check, not a race-free path-based mount authorization.
    /// The pinned fd remains owned by this lease until deinit.
    public func verifyCurrentPath() throws {
        let fd = try Self.openDirectory(path)
        defer { _ = Glibc.close(fd) }
        var current = stat()
        guard fstat(fd, &current) == 0 else { throw MountpointError.inspectionFailed }
        guard current.st_dev == device, current.st_ino == inode else { throw MountpointError.identityChanged }
        _ = try Self.inspect(descriptor)
    }

    private static func openDirectory(_ path: String) throws -> Int32 {
        // MountPlan is lexically checked, but don't depend on that for traversal.
        guard path.hasPrefix("/"), !path.utf8.contains(0) else { throw MountpointError.invalidPath }
        let parts = path.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
        guard !parts.isEmpty, parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw MountpointError.invalidPath
        }
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        var fd = Glibc.open("/", flags)
        guard fd >= 0 else { throw MountpointError.inaccessible }
        for part in parts {
            let next = String(part).withCString { openat(fd, $0, flags) }
            _ = Glibc.close(fd)
            guard next >= 0 else { throw MountpointError.inaccessible }
            fd = next
        }
        return fd
    }

    private static func inspect(_ fd: Int32) throws -> stat {
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw MountpointError.inspectionFailed }
        guard info.st_uid == geteuid(), info.st_mode & mode_t(0o7777) == mode_t(0o700) else {
            throw MountpointError.notPrivate
        }
        // Use an independent directory open description, not dup(), whose
        // shared directory offset could hide entries on repeated inspection.
        let scan = openat(fd, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard scan >= 0 else { throw MountpointError.inspectionFailed }
        guard let directory = fdopendir(scan) else {
            _ = Glibc.close(scan)
            throw MountpointError.inspectionFailed
        }
        defer { _ = closedir(directory) }
        while true {
            errno = 0
            guard let entry = readdir(directory) else {
                guard errno == 0 else { throw MountpointError.inspectionFailed }
                return info
            }
            let name = entry.pointee.d_name
            // Exact raw bytes for dot and dot-dot; no lossy name decoding.
            if name.0 == 46 && (name.1 == 0 || (name.1 == 46 && name.2 == 0)) { continue }
            throw MountpointError.notEmpty
        }
    }
}
#endif
