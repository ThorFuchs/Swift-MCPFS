// SPDX-License-Identifier: Apache-2.0
import Foundation

/// Why the mount broker refused or stopped a mount.
///
/// ``cleanupHold`` is the one failure that leaves work for an operator: the
/// broker could not prove that the mount it created is gone, so it refused to
/// guess and left it in place.
public enum MountBrokerError: String, Error, Equatable, Sendable {
    /// The process runs as root or with differing real and effective IDs.
    case privilegedIdentity
    /// The mountpoint or one of its ancestors is not a safe, private path.
    case unsafePath
    /// The mount namespace changed while the broker was working.
    case namespaceChanged
    /// `/proc/self/mountinfo` could not be read or parsed within its limits.
    case mountTableInvalid
    /// Something is already mounted at or below the mountpoint.
    case alreadyMounted
    /// The mountpoint, its parent or the new mount does not match what the
    /// broker recorded.
    case identityMismatch
    /// The mountpoint's parent is a shared mount, so the mount could propagate.
    case sharedParent
    /// The trusted `fusermount3` helper is missing or not trusted.
    case helperUnavailable
    /// The helper ran but did not create the mount.
    case helperFailed
    /// The helper process could not be joined within its deadline.
    case helperNotJoined
    /// `/dev/fuse` or the received descriptor is not a FUSE device.
    case invalidDevice
    /// The broker could not prove its mount was removed and left it in place.
    case cleanupHold
    /// The broker was already used; each broker mounts exactly once.
    case alreadyUsed
    /// The plan has servers or tools that the broker does not support.
    case unsupportedPlan
}

/// Linux mountinfo observation, not a capability to unmount a path.
struct MountRecord: Equatable, Sendable {
    let id: UInt64, parent: UInt64
    let device: String, root: String, path: String, type: String, source: String
    let options: Set<String>, superOptions: Set<String>, optionalFields: Set<String>
}
struct MountTable: Sendable {
    let records: [MountRecord]
    init(_ bytes: Data) throws {
        guard bytes.count <= 4_194_304, let text = String(data: bytes, encoding: .utf8),
              !text.isEmpty, text.last == "\n" else { throw MountBrokerError.mountTableInvalid }
        var result: [MountRecord] = [], ids: Set<UInt64> = []
        for line in text.dropLast().split(separator: "\n", omittingEmptySubsequences: false) {
            let f = line.split(separator: " ", omittingEmptySubsequences: false)
            guard result.count < 65536, !f.contains(where: \.isEmpty), f.count >= 10,
                  let sep = f.firstIndex(of: "-"), sep >= 6, f.count == sep + 4,
                  let id = UInt64(f[0]), id > 0, ids.insert(id).inserted,
                  let parent = UInt64(f[1]), parent > 0 else { throw MountBrokerError.mountTableInvalid }
            let dev = f[2].split(separator: ":", omittingEmptySubsequences: false)
            guard dev.count == 2, UInt32(dev[0]) != nil, UInt32(dev[1]) != nil else { throw MountBrokerError.mountTableInvalid }
            let root = try Self.decode(f[3]), path = try Self.decode(f[4])
            guard root.hasPrefix("/"), path.hasPrefix("/") else { throw MountBrokerError.mountTableInvalid }
            result.append(.init(id: id, parent: parent, device: String(f[2]), root: root, path: path,
                type: String(f[sep+1]), source: try Self.decode(f[sep+2]),
                options: Set(f[5].split(separator: ",").map(String.init)),
                superOptions: Set(f[sep+3].split(separator: ",").map(String.init)),
                optionalFields: Set(f[6..<sep].map(String.init))))
        }
        records = result
    }
    private static func decode(_ value: Substring) throws -> String {
        let bytes = Array(value.utf8); var out: [UInt8] = [], i = 0
        while i < bytes.count {
            if bytes[i] != 92 { out.append(bytes[i]); i += 1; continue }
            guard bytes.count - i >= 4 else { throw MountBrokerError.mountTableInvalid }
            switch Array(bytes[(i+1)...(i+3)]) {
            case [48,52,48]: out.append(32)
            case [48,49,49]: out.append(9)
            case [48,49,50]: out.append(10)
            case [49,51,52]: out.append(92)
            default: throw MountBrokerError.mountTableInvalid
            }
            i += 4
        }
        guard let decoded = String(bytes: out, encoding: .utf8) else { throw MountBrokerError.mountTableInvalid }
        return decoded
    }
    func related(_ path: String) -> [MountRecord] {
        // Broker paths are restricted ASCII, so comparison is byte exact.
        records.filter { $0.path.utf8.elementsEqual(path.utf8) || $0.path.utf8.starts(with: (path + "/").utf8) }
    }
    private static func propagating(_ fields: Set<String>) -> Bool {
        fields.contains { $0.hasPrefix("shared:") || $0.hasPrefix("master:") || $0.hasPrefix("propagate_from:") }
    }
    func requirePrivateParent(_ id: UInt64) throws {
        guard let parent = records.first(where: { $0.id == id }) else { throw MountBrokerError.identityMismatch }
        guard !Self.propagating(parent.optionalFields) else { throw MountBrokerError.sharedParent }
    }
    func admit(path: String, source: String, parent: UInt64, uid: UInt32, gid: UInt32,
               previous: MountTable) throws -> MountRecord {
        try previous.requirePrivateParent(parent)
        try requirePrivateParent(parent)
        let matches = related(path), named = records.filter { $0.source == source }
        guard previous.related(path).isEmpty, !previous.records.contains(where: { $0.source == source }),
              matches.count == 1, named.count == 1, let r = matches.first, r == named[0],
              r.path.utf8.elementsEqual(path.utf8), r.parent == parent, r.root == "/", r.type == "fuse",
              !Self.propagating(r.optionalFields),
              !previous.records.contains(where: { $0.id == r.id }),
              r.options.isSuperset(of: ["ro", "nosuid", "nodev", "noexec"]),
              r.options.isDisjoint(with: ["rw", "suid", "dev", "exec"]),
              r.superOptions.contains("default_permissions"),
              r.superOptions.filter({ $0.hasPrefix("user_id=") }) == ["user_id=\(uid)"],
              r.superOptions.filter({ $0.hasPrefix("group_id=") }) == ["group_id=\(gid)"],
              r.options.union(r.superOptions).isDisjoint(with: ["allow_other", "allow_root"]) else {
            throw MountBrokerError.identityMismatch
        }
        return r
    }
    /// A vanished mount is only clean if neither its ID nor its source appears
    /// anywhere and no replacement/descendant mount occupies the path.
    func isAbsent(_ r: MountRecord) -> Bool {
        related(r.path).isEmpty && !records.contains { $0.id == r.id || $0.source == r.source }
    }
    func requireExact(_ r: MountRecord) throws {
        try requirePrivateParent(r.parent)
        let matches = related(r.path)
        guard matches == [r], records.filter({ $0.source == r.source }) == [r] else {
            throw MountBrokerError.identityMismatch
        }
    }
}
