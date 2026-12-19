// SPDX-License-Identifier: Apache-2.0
#if os(Linux)
import Glibc
import Testing
@testable import MCPFilesystemHost

private func ownedPipe() throws -> (Int32, LinuxOwnedDescriptor) {
    var fds: [Int32] = [-1, -1]
    try #require(pipe(&fds) == 0)
    do { return (fds[0], try LinuxOwnedDescriptor(adopting: fds[1])) }
    catch { _ = Glibc.close(fds[0]); throw error }
}
private func requireEOF(_ fd: Int32) throws {
    var event = pollfd(fd: fd, events: Int16(POLLIN | POLLHUP), revents: 0)
    try #require(poll(&event, 1, 1000) == 1)
    var byte: UInt8 = 0
    #expect(Glibc.read(fd, &byte, 1) == 0)
}

@Test func ownedDescriptorTransferExactlyOnceAndCloexec() throws {
    let (reader, lease) = try ownedPipe()
    defer { _ = Glibc.close(reader) }
    let writer = try lease.take()
    defer { _ = Glibc.close(writer) }
    #expect(fcntl(writer, F_GETFD) & FD_CLOEXEC != 0)
    #expect(throws: OwnedDescriptorError.alreadyConsumed) { try lease.take() }
    try lease.closeIfUnconsumed()
    var byte: UInt8 = 42
    #expect(Glibc.write(writer, &byte, 1) == 1)
    byte = 0
    #expect(Glibc.read(reader, &byte, 1) == 1 && byte == 42)
}

@Test func unconsumedDescriptorRetiresAndCannotBeTaken() throws {
    let (reader, lease) = try ownedPipe()
    defer { _ = Glibc.close(reader) }
    try lease.closeIfUnconsumed(); try lease.closeIfUnconsumed()
    #expect(throws: OwnedDescriptorError.alreadyConsumed) { try lease.take() }
    try requireEOF(reader)
}

@Test func competingDescriptorConsumersHaveOneWinner() async throws {
    let (reader, lease) = try ownedPipe()
    defer { _ = Glibc.close(reader) }
    let winners = await withTaskGroup(of: Int.self) { group in
        for _ in 0..<32 {
            group.addTask {
                do { let fd = try lease.take(); _ = Glibc.close(fd); return 1 }
                catch OwnedDescriptorError.alreadyConsumed { return 0 }
                catch { Issue.record("unexpected descriptor error"); return 0 }
            }
        }
        var total = 0
        for await n in group { total += n }
        return total
    }
    #expect(winners == 1)
    try lease.closeIfUnconsumed()
    try requireEOF(reader)
}

@Test func reservedDescriptorNumbersNotAdopted() {
    for fd: Int32 in [-1, 0, 1, 2] {
        #expect(throws: OwnedDescriptorError.invalidDescriptor) { try LinuxOwnedDescriptor(adopting: fd) }
    }
}
#endif
