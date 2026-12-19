// SPDX-License-Identifier: Apache-2.0
#if os(Linux)
import Foundation
import Glibc
import Testing
@testable import MCPFilesystemHost

private func withPrivateDirectory(_ body: (String) throws -> Void) throws {
    var template = Array("/tmp/mcpfs-p01b-XXXXXX".utf8CString)
    let path = try #require(template.withUnsafeMutableBufferPointer { buffer -> String? in
        guard let directory = mkdtemp(buffer.baseAddress!) else { return nil }
        return String(cString: directory)
    })
    defer {
        do { try FileManager.default.removeItem(atPath: path) }
        catch { Issue.record("temporary fixture cleanup failed") }
    }
    try body(path)
}
private func plan(_ path: String) throws -> MountPlan { try .parse(["https://example.test", path]) }
private func mkdirPrivate(_ path: String) throws {
    try #require(Glibc.mkdir(path, 0o700) == 0)
    try #require(Glibc.chmod(path, 0o700) == 0)
}

@Test func privateDirectoryIsPinnedAndRechecked() throws {
    try withPrivateDirectory { root in
        let lease = try LinuxMountpointLease(plan: plan(root))
        try lease.verifyCurrentPath(); try lease.verifyCurrentPath()
        #expect(FileManager.default.createFile(atPath: root + "/added", contents: Data()))
        #expect(throws: MountpointError.notEmpty) { try lease.verifyCurrentPath() }
    }
}

@Test func rejectsSymlinkAtLeafAndIntermediateComponent() throws {
    try withPrivateDirectory { root in
        try mkdirPrivate(root + "/real")
        try mkdirPrivate(root + "/real/leaf")
        try #require(Glibc.symlink(root + "/real", root + "/alias") == 0)
        #expect(throws: MountpointError.inaccessible) { try LinuxMountpointLease(plan: plan(root + "/alias")) }
        #expect(throws: MountpointError.inaccessible) { try LinuxMountpointLease(plan: plan(root + "/alias/leaf")) }
    }
}

@Test func rejectsNonPrivateAndNonemptyDirectories() throws {
    try withPrivateDirectory { root in
        try #require(Glibc.chmod(root, 0o755) == 0)
        #expect(throws: MountpointError.notPrivate) { try LinuxMountpointLease(plan: plan(root)) }
        try #require(Glibc.chmod(root, 0o700) == 0)
        try mkdirPrivate(root + "/entry")
        #expect(throws: MountpointError.notEmpty) { try LinuxMountpointLease(plan: plan(root)) }
    }
}

@Test func detectsReplacementAndPermissionDrift() throws {
    try withPrivateDirectory { root in
        let target = root + "/mount"
        try mkdirPrivate(target)
        let lease = try LinuxMountpointLease(plan: plan(target))
        try #require(Glibc.chmod(target, 0o750) == 0)
        #expect(throws: MountpointError.notPrivate) { try lease.verifyCurrentPath() }
        try #require(Glibc.chmod(target, 0o700) == 0)
        try #require(Glibc.rename(target, root + "/retired") == 0)
        try mkdirPrivate(target)
        #expect(throws: MountpointError.identityChanged) { try lease.verifyCurrentPath() }
    }
}

@Test func refusesMissingAndRegularFileMountpoints() throws {
    try withPrivateDirectory { root in
        let missing = root + "/missing"
        #expect(throws: MountpointError.inaccessible) { try LinuxMountpointLease(plan: plan(missing)) }
        #expect(FileManager.default.createFile(atPath: missing, contents: Data()))
        #expect(throws: MountpointError.inaccessible) { try LinuxMountpointLease(plan: plan(missing)) }
    }
}
#endif
