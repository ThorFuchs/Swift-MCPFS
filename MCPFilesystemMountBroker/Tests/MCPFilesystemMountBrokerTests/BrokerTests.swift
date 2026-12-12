// SPDX-License-Identifier: Apache-2.0
import Foundation
import Glibc
import Testing
import MCPFilesystemHost
@testable import MCPFilesystemMountBroker

private let path = "/tmp/private/mnt", token = "mcpfs-test"
private let base = "10 1 8:1 / / rw,relatime - ext4 /dev/sda rw\n"
private let mount = "20 10 0:44 / /tmp/private/mnt ro,nosuid,nodev,noexec,relatime - fuse mcpfs-test ro,user_id=1000,group_id=1000,default_permissions\n"
private func table(_ s: String) throws -> MountTable { try .init(Data(s.utf8)) }
private func admitted(_ s: String) throws -> MountRecord {
    try table(s).admit(path: path, source: token, parent: 10, uid: 1000, gid: 1000, previous: table(base))
}
@Test func exactMountAdmissionAndRemoval() throws {
    let r = try admitted(base + mount)
    #expect(r.id == 20 && r.parent == 10 && r.source == token)
    try table(base + mount).requireExact(r)
    #expect(try table(base).isAbsent(r))
    #expect(try !table(base + mount).isAbsent(r))
}
@Test(arguments: ["wrongSource", "wrongParent", "wrongOwner", "wrongGroup", "writable", "exec", "suid", "dev", "noPermissions", "allowOther", "foreignType", "bindRoot", "stacked", "nested", "duplicateSource", "reusedID"])
func refusesAmbiguousOrUnsafeMounts(kind: String) throws {
    let modified: String
    switch kind {
    case "wrongSource": modified = mount.replacingOccurrences(of: token, with: "foreign")
    case "wrongParent": modified = mount.replacingOccurrences(of: "20 10", with: "20 11")
    case "wrongOwner": modified = mount.replacingOccurrences(of: "user_id=1000", with: "user_id=1001")
    case "wrongGroup": modified = mount.replacingOccurrences(of: "group_id=1000", with: "group_id=1001")
    case "writable": modified = mount.replacingOccurrences(of: "ro,nosuid", with: "rw,nosuid")
    case "exec": modified = mount.replacingOccurrences(of: "noexec", with: "exec")
    case "suid": modified = mount.replacingOccurrences(of: "nosuid", with: "suid")
    case "dev": modified = mount.replacingOccurrences(of: "nodev", with: "dev")
    case "noPermissions": modified = mount.replacingOccurrences(of: ",default_permissions", with: "")
    case "allowOther": modified = mount.replacingOccurrences(of: "default_permissions", with: "default_permissions,allow_other")
    case "foreignType": modified = mount.replacingOccurrences(of: "- fuse ", with: "- tmpfs ")
    case "bindRoot": modified = mount.replacingOccurrences(of: "0:44 / ", with: "0:44 /sub ")
    case "stacked": modified = mount + "21 20 0:45 / \(path) rw - tmpfs tmpfs rw\n"
    case "nested": modified = mount + "21 20 0:45 / \(path)/child rw - tmpfs tmpfs rw\n"
    case "duplicateSource": modified = mount + mount.replacingOccurrences(of: "20 10", with: "21 10").replacingOccurrences(of: path, with: "/elsewhere")
    default:
        let previous = try table(base + "20 10 0:99 / /other rw - tmpfs tmpfs rw\n")
        #expect(throws: MountBrokerError.identityMismatch) {
            try table(base + mount).admit(path: path, source: token, parent: 10, uid: 1000, gid: 1000, previous: previous)
        }; return
    }
    #expect(throws: MountBrokerError.identityMismatch) { try admitted(base + modified) }
}
@Test func noUnmountWhenIdentityChangesOrMountMoves() throws {
    let r = try admitted(base + mount)
    for variant in [mount.replacingOccurrences(of: "20 10", with: "21 10"),
                    mount.replacingOccurrences(of: path, with: "/moved"),
                    mount.replacingOccurrences(of: token, with: "foreign"),
                    "21 10 0:45 / \(path) rw - tmpfs tmpfs rw\n",
                    "20 10 0:45 / /elsewhere rw - tmpfs tmpfs rw\n"] {
        let t = try table(base + variant)
        #expect(!t.isAbsent(r))
        #expect(throws: MountBrokerError.identityMismatch) { try t.requireExact(r) }
    }
}
@Test func mountinfoEscapesAndMalformedInput() throws {
    let t = try table(base + "21 10 0:45 / /tmp/a\\040b\\134c rw shared:3 - tmpfs tmpfs rw\n")
    #expect(t.records.last?.path == "/tmp/a b\\c")
    for invalid in ["", String(base.dropLast()), base + base, base.replacingOccurrences(of: "8:1", with: "oops"),
                    base.replacingOccurrences(of: " / / ", with: " / /bad\\999 ")] {
        #expect(throws: MountBrokerError.mountTableInvalid) { try table(invalid) }
    }
}
private func withPrivateParent(_ body: (String, String) throws -> Void) throws {
    var template = Array("/tmp/mcpfs-broker-XXXXXX".utf8CString)
    let root = try #require(template.withUnsafeMutableBufferPointer { ptr -> String? in
        guard let value = mkdtemp(ptr.baseAddress!) else { return nil }; return String(cString: value)
    })
    defer { do { try FileManager.default.removeItem(atPath: root) } catch { Issue.record("fixture cleanup failed") } }
    let parent = root + "/private", leaf = parent + "/mnt"
    try #require(mkdir(parent, 0o700) == 0)
    try #require(mkdir(leaf, 0o700) == 0)
    try body(parent, leaf)
}
@Test func actualPinnedDirectoryAndMountTable() throws {
    try withPrivateParent { _, leaf in
        let anchor = try BrokerAnchor(path: leaf, uid: geteuid())
        try anchor.verifyUncovered()
        let t = try anchor.table()
        #expect(t.records.contains { $0.id == anchor.parentID })
        #expect(t.related(leaf).isEmpty)
    }
}
@Test func rejectsParentReplacementAndModeDrift() throws {
    try withPrivateParent { parent, leaf in
        let anchor = try BrokerAnchor(path: leaf, uid: geteuid())
        try #require(chmod(parent, 0o750) == 0)
        #expect(throws: MountBrokerError.unsafePath) { try anchor.verifyParent() }
        try #require(chmod(parent, 0o700) == 0)
        try #require(rename(parent, parent + "-old") == 0)
        try #require(mkdir(parent, 0o700) == 0)
        try #require(mkdir(leaf, 0o700) == 0)
        #expect(throws: MountBrokerError.identityMismatch) { try anchor.verifyParent() }
    }
}
@Test func rejectsLeafReplacementSymlinkAndContents() throws {
    try withPrivateParent { parent, leaf in
        let anchor = try BrokerAnchor(path: leaf, uid: geteuid())
        #expect(FileManager.default.createFile(atPath: leaf + "/entry", contents: Data()))
        #expect(throws: MountBrokerError.unsafePath) { try anchor.verifyUncovered() }
        try #require(rename(leaf, leaf + "-old") == 0)
        try #require(symlink(leaf + "-old", leaf) == 0)
        #expect(throws: MountBrokerError.unsafePath) { try anchor.verifyUncovered() }
        try #require(unlink(leaf) == 0)
        try #require(mkdir(leaf, 0o700) == 0)
        #expect(throws: MountBrokerError.identityMismatch) { try anchor.verifyUncovered() }
        #expect(throws: MountBrokerError.unsafePath) { try BrokerAnchor(path: parent + "/a b", uid: geteuid()) }
    }
}
@Test func rejectsUnsafeIntermediateDirectory() throws {
    try withPrivateParent { parent, leaf in
        let grandparent = String(parent.dropLast("/private".count))
        try #require(chmod(grandparent, 0o777) == 0)
        defer { _ = chmod(grandparent, 0o700) }
        #expect(throws: MountBrokerError.unsafePath) { try BrokerAnchor(path: leaf, uid: geteuid()) }
    }
}

@Test func sharedParentAndPropagationDriftRefused() throws {
    let shared = base.replacingOccurrences(of: " - ext4", with: " shared:5 - ext4")
    #expect(throws: MountBrokerError.sharedParent) { try admitted(shared + mount) }
    let r = try admitted(base + mount)
    #expect(throws: MountBrokerError.sharedParent) { try table(shared + mount).requireExact(r) }
    let slave = base.replacingOccurrences(of: " - ext4", with: " master:5 - ext4")
    #expect(throws: MountBrokerError.sharedParent) { try admitted(slave + mount) }
    #expect(throws: MountBrokerError.identityMismatch) {
        try admitted(base + mount.replacingOccurrences(of: " - fuse", with: " shared:9 - fuse"))
    }
}

@Test func publicBrokerRefusesPrivilegedOrUnsupportedPlanBeforeHelper() throws {
    let plan = try MountPlan.parse(["stdio://", "/tmp/private/mnt", "--", "/bin/false"])
    let expected: MountBrokerError = geteuid() == 0 ? .privilegedIdentity : .unsupportedPlan
    #expect(throws: expected) { try LinuxMountBroker(plan: plan) }
}
