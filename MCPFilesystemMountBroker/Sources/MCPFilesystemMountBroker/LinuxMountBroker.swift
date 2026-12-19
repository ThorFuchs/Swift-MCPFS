// SPDX-License-Identifier: Apache-2.0
import Foundation
import Glibc
import CMCPFSMountBroker
import MCPFilesystemHost

private final class PinnedFD: Sendable {
    let fd: Int32
    init(_ fd: Int32) throws {
        guard fd >= 0 else { throw MountBrokerError.unsafePath }; self.fd = fd
    }
    deinit { _ = Glibc.close(fd) }
}

/// Pin namespace, private parent and original empty leaf. Restricts the path
/// to ASCII components and trusted ancestry. Same-UID/root actors and ACLs or
/// mutable mount namespaces outside the trust boundary are not isolated here.
struct BrokerAnchor: Sendable {
    let path: String, name: String, uid: UInt32, parentID: UInt64
    private let parent: PinnedFD, leaf: PinnedFD, namespace: PinnedFD
    init(path: String, uid: UInt32) throws {
        guard !path.utf8.contains(0), let name = path.split(separator: "/").last else { throw MountBrokerError.unsafePath }
        let ns = try PinnedFD(open("/proc/self/ns/mnt", O_RDONLY | O_CLOEXEC))
        let parent = try PinnedFD(mcpfs_open_parent(path, uid))
        let initial = try Self.readTable()
        guard initial.related(path).isEmpty else { throw MountBrokerError.alreadyMounted }
        let leaf = try PinnedFD(mcpfs_open_leaf(parent.fd, String(name), uid))
        var p: UInt64 = 0, l: UInt64 = 0
        guard mcpfs_mount_id(parent.fd, &p) == 0, mcpfs_mount_id(leaf.fd, &l) == 0, p == l else {
            throw MountBrokerError.alreadyMounted
        }
        self.path = path; self.name = String(name); self.uid = uid
        self.parent = parent; self.leaf = leaf; namespace = ns; parentID = p
    }
    func verifyParent() throws {
        let currentNS = try PinnedFD(open("/proc/self/ns/mnt", O_RDONLY | O_CLOEXEC))
        guard mcpfs_same_inode(namespace.fd, currentNS.fd) != 0 else { throw MountBrokerError.namespaceChanged }
        let current = try PinnedFD(mcpfs_open_parent(path, uid))
        var id: UInt64 = 0
        guard mcpfs_same_inode(parent.fd, current.fd) != 0, mcpfs_mount_id(current.fd, &id) == 0,
              id == parentID else { throw MountBrokerError.identityMismatch }
    }
    func verifyUncovered() throws {
        try verifyParent()
        let current = try PinnedFD(mcpfs_open_leaf(parent.fd, name, uid))
        var id: UInt64 = 0
        guard mcpfs_same_inode(leaf.fd, current.fd) != 0, mcpfs_mount_id(current.fd, &id) == 0,
              id == parentID else { throw MountBrokerError.identityMismatch }
    }
    func table() throws -> MountTable {
        try verifyParent()
        let observed = try Self.readTable()
        try verifyParent()
        return observed
    }
    private static func readTable() throws -> MountTable {
        let fd = try PinnedFD(open("/proc/self/mountinfo", O_RDONLY | O_CLOEXEC | O_NOFOLLOW))
        var bytes = Data(), buffer = [UInt8](repeating: 0, count: 8192)
        while true {
            let n = buffer.withUnsafeMutableBytes { Glibc.read(fd.fd, $0.baseAddress, $0.count) }
            if n < 0 && errno == EINTR { continue }
            guard n >= 0, n <= 4_194_304 - bytes.count else { throw MountBrokerError.mountTableInvalid }
            if n == 0 { break }; bytes.append(contentsOf: buffer.prefix(n))
        }
        return try MountTable(bytes)
    }
}

/// The result of a successful ``LinuxMountBroker/acquire()``.
public struct BrokerHandoff: Sendable {
    /// The FUSE device descriptor for the new mount. Hand it to the driver.
    public let descriptor: LinuxOwnedDescriptor
    /// Removes the mount. Call it once, after the device is closed and the
    /// driver has joined. It throws ``MountBrokerError/cleanupHold`` when the
    /// mount cannot be proven gone.
    public let finalize: @Sendable () async throws -> Void
}

/// Creates and removes exactly one FUSE mount through the trusted
/// `fusermount3` helper, for an unprivileged foreground process.
///
/// One foreground mount, no lazy/forced unmount, no path-based standalone
/// unmount. The caller must close the device and join the driver before finalize.
/// OS helper success and mountinfo identity jointly authorize the handoff;
/// there is no independent kernel proof of the connection ID on the device fd.
public actor LinuxMountBroker {
    private let anchor: BrokerAnchor
    private let gid: UInt32
    private let source = "mcpfs-" + UUID().uuidString.lowercased()
    private var used = false, finalized = false
    private var record: MountRecord?
    /// The last failure of ``acquire()`` or of the handoff's finalize, if any.
    public private(set) var failure: MountBrokerError?
    private static let helper = "/usr/bin/fusermount3"
    /// Checks the identity, the helper, `/dev/fuse` and the mountpoint.
    ///
    /// - Parameter plan: The mount plan. Only HTTP servers without executable
    ///   tools are supported.
    /// - Throws: ``MountBrokerError`` when any check fails.
    public init(plan: MountPlan) throws {
        guard getuid() == geteuid(), getgid() == getegid(), geteuid() != 0 else {
            throw MountBrokerError.privilegedIdentity
        }
        guard !plan.servers.contains(where: \.executableTools), plan.servers.allSatisfy({
            if case .http = $0.endpoint { return true }; return false
        }) else { throw MountBrokerError.unsupportedPlan }
        guard mcpfs_trusted_helper() != 0 else { throw MountBrokerError.helperUnavailable }
        var device = stat()
        guard lstat("/dev/fuse", &device) == 0, device.st_mode & S_IFMT == S_IFCHR,
              access("/dev/fuse", R_OK | W_OK) == 0 else { throw MountBrokerError.invalidDevice }
        // Anchor inspection assumes trusted, responsive local ancestry.
        // Inspect mountinfo before opening the leaf and recheck afterwards.
        let a = try BrokerAnchor(path: plan.mountpoint, uid: geteuid())
        let table = try a.table()
        try table.requirePrivateParent(a.parentID)
        guard table.related(plan.mountpoint).isEmpty else { throw MountBrokerError.alreadyMounted }
        anchor = a; gid = getegid()
    }
    /// Mounts the plan's mountpoint and returns the device descriptor.
    ///
    /// Call it at most once. On failure the broker removes any mount it
    /// created, or throws ``MountBrokerError/cleanupHold`` when it cannot.
    public func acquire() throws -> BrokerHandoff {
        do { return try performAcquire() }
        catch {
            if let error = error as? MountBrokerError { failure = error }
            throw error
        }
    }
    private func performAcquire() throws -> BrokerHandoff {
        guard !used else { throw MountBrokerError.alreadyUsed }; used = true
        try Task.checkCancellation()
        let before = try anchor.table()
        try before.requirePrivateParent(anchor.parentID)
        guard before.related(anchor.path).isEmpty, !before.records.contains(where: { $0.source == source }) else {
            throw MountBrokerError.alreadyMounted
        }
        try anchor.verifyUncovered()
        guard mcpfs_trusted_helper() != 0 else { throw MountBrokerError.helperUnavailable }
        let options = "ro,nosuid,nodev,noexec,default_permissions,fsname=" + source
        var fd: Int32 = -1, joined: Int32 = 0
        let status = mcpfs_run_helper(Self.helper, anchor.path, options, 15000, &fd, &joined)
        // We may have a residual mount even when helper/descriptor receipt failed.
        defer { if fd >= 0 { _ = Glibc.close(fd) } }
        guard joined != 0 else { throw MountBrokerError.helperNotJoined }
        do {
            let after = try anchor.table()
            if after.related(anchor.path).isEmpty && !after.records.contains(where: { $0.source == source }) {
                try anchor.verifyUncovered()
                throw MountBrokerError.helperFailed
            }
            let mounted = try after.admit(path: anchor.path, source: source, parent: anchor.parentID,
                uid: anchor.uid, gid: gid, previous: before)
            record = mounted
            guard status == 0, fd >= 3, mcpfs_is_fuse_device(fd) != 0 else {
                throw MountBrokerError.invalidDevice
            }
            try Task.checkCancellation()
            let transferring = fd; fd = -1
            let descriptor = try LinuxOwnedDescriptor(adopting: transferring)
            return BrokerHandoff(descriptor: descriptor, finalize: { try await self.finish() })
        } catch {
            // Closing the device precedes unmount; never use a guessed path if
            // the actual mount could not be admitted. HOLD rather than risk a
            // foreign unmount. Preserve the original failure if cleanup succeeds.
            if fd >= 0 { _ = Glibc.close(fd); fd = -1 }
            if record != nil {
                do { try finish() } catch { throw MountBrokerError.cleanupHold }
                throw error
            }
            if let e = error as? MountBrokerError, e == .helperFailed { throw e }
            throw MountBrokerError.cleanupHold
        }
    }
    private func finish() throws {
        do { try performFinish() }
        catch { failure = .cleanupHold; throw error }
    }
    private func performFinish() throws {
        guard !finalized, let mounted = record else { throw MountBrokerError.alreadyUsed }
        finalized = true
        let current = try anchor.table()
        if current.isAbsent(mounted) { try anchor.verifyUncovered(); return }
        try current.requireExact(mounted)
        try anchor.verifyParent()
        guard mcpfs_trusted_helper() != 0 else { throw MountBrokerError.helperUnavailable }
        var fd: Int32 = -1, joined: Int32 = 0
        let status = mcpfs_run_helper(Self.helper, anchor.path, nil, 15000, &fd, &joined)
        if fd >= 0 { _ = Glibc.close(fd) }
        guard status == 0, joined != 0, try anchor.table().isAbsent(mounted) else { throw MountBrokerError.cleanupHold }
        try anchor.verifyUncovered()
    }
}

/// Install process-global stop handlers only in the dedicated foreground CLI.
/// They latch INT/TERM and never run Swift or mutate descriptors in a handler.
public enum ForegroundStop {
    /// Installs the SIGINT and SIGTERM handlers. Call it once, early.
    public static func install() throws {
        guard mcpfs_install_stop_signals() == 0 else { throw MountBrokerError.helperFailed }
    }
    /// Whether SIGINT or SIGTERM arrived since ``install()``.
    public static var requested: Bool { mcpfs_stop_requested() != 0 }
}
