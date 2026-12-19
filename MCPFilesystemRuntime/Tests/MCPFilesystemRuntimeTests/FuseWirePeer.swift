// SPDX-License-Identifier: Apache-2.0
import Foundation
import Glibc
import Testing
import MCP
import MCPFilesystemLinux

/// The kernel transport is deliberately replaced only by a real Linux
/// SOCK_SEQPACKET peer, not the SDK Client/Server or production driver.
func word<T: FixedWidthInteger>(_ x: T) -> Data {
    var value = x
    return withUnsafeBytes(of: &value) { Data($0) }
}
func field<T: FixedWidthInteger>(_ type: T.Type, _ data: Data, _ offset: Int) throws -> T {
    guard offset >= 0, offset <= data.count, MemoryLayout<T>.size <= data.count - offset else { throw WitnessFailure.reply }
    return data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: T.self) }
}
func exchange(_ fd: Int32, opcode: UInt32, id: UInt64, inode: UInt64 = 1,
                      body: Data = Data(), expectedError: Int32 = 0) async throws -> Data {
    let packet = word(UInt32(40 + body.count)) + word(opcode) + word(id) + word(inode)
        + word(geteuid()) + word(getegid()) + word(UInt32(getpid())) + word(UInt32(0)) + body
    let sent = packet.withUnsafeBytes { Glibc.send(fd, $0.baseAddress, $0.count, Int32(MSG_NOSIGNAL)) }
    guard sent == packet.count else { throw WitnessFailure.socket }
    let deadline = ContinuousClock.now.advanced(by: .seconds(15))
    while ContinuousClock.now < deadline {
        try Task.checkCancellation()
        var event = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        let count = poll(&event, 1, 0)
        if count < 0 && errno == EINTR { continue }
        guard count >= 0 else { throw WitnessFailure.socket }
        if count == 0 { try await Task.sleep(for: .milliseconds(5)); continue }
        guard event.revents & Int16(POLLIN) != 0 else { throw WitnessFailure.socket }
        var bytes = Data(count: 8192)
        let n = bytes.withUnsafeMutableBytes { Glibc.recv(fd, $0.baseAddress, $0.count, Int32(MSG_TRUNC)) }
        guard (16...bytes.count).contains(n) else { throw WitnessFailure.reply }
        let reply = Data(bytes.prefix(n))
        guard try field(UInt32.self, reply, 0) == n,
              try field(UInt64.self, reply, 8) == id,
              try field(Int32.self, reply, 4) == -expectedError else { throw WitnessFailure.reply }
        return reply
    }
    throw WitnessFailure.deadline
}
func exercise(_ fd: Int32, witness: Witness, p03: Bool = false) async throws {
    let initReply = try await exchange(fd, opcode: 26, id: 1, inode: 0,
        body: word(UInt32(7)) + word(UInt32(31)) + word(UInt32(0)) + word(UInt32(0)))
    #expect(try field(UInt32.self, initReply, 16) == 7)
    #expect(try field(UInt32.self, initReply, 20) == 31)
    var inode: UInt64 = 1, id: UInt64 = 2
    for part in ["resources", "resource", "demo", "text"] {
        let reply = try await exchange(fd, opcode: 1, id: id, inode: inode, body: Data((part + "\0").utf8))
        inode = try field(UInt64.self, reply, 16); id += 1
    }
    #expect(await witness.counts() == [0, 0, 1, 0])
    let opened = try await exchange(fd, opcode: 14, id: id, inode: inode, body: word(Int32(O_RDONLY)) + word(UInt32(0)))
    let handle = try field(UInt64.self, opened, 16); id += 1
    let read = try await exchange(fd, opcode: 15, id: id, inode: inode,
        body: word(handle) + word(UInt64(0)) + word(UInt32(4096)) + Data(repeating: 0, count: 20))
    if p03 {
        let document = try JSONDecoder().decode([String: Value].self, from: Data(read.dropFirst(16)))
        #expect(document["format"]?.stringValue == "mcpfs.resource-contents.v1")
        #expect(document["requestedURI"]?.stringValue == "resource://demo/text")
        #expect(document["ttlMs"] == nil && document["cacheScope"] == nil)
        let parts = try #require(document["contents"]?.arrayValue)
        try #require(parts.count == 3)
        #expect(parts.map { $0.objectValue?["uri"]?.stringValue } == ["resource://demo/text", "resource://demo/binary", "resource://demo/text"])
        #expect(parts[0].objectValue?["text"]?.stringValue == "first")
        #expect(parts[0].objectValue?["mimeType"]?.stringValue == "text/plain")
        #expect(parts[1].objectValue?["blob"]?.stringValue == "AP8q")
        #expect(parts[1].objectValue?["mimeType"]?.stringValue == "application/octet-stream")
        #expect(parts[2].objectValue?["text"]?.stringValue == "last")
    } else { #expect(Data(read.dropFirst(16)) == Data("Hello MCPFS".utf8)) }
    id += 1
    _ = try await exchange(fd, opcode: 18, id: id, inode: inode, body: word(handle) + Data(repeating: 0, count: 16)); id += 1
    if p03 {
        // Exact concrete grant: the template expression itself is not a file.
        var concreteInode: UInt64 = 1
        for component in ["resources", "resource", "demo", "items", "a%2520b"] {
            let reply = try await exchange(fd, opcode: 1, id: id, inode: concreteInode, body: Data((component + "\0").utf8))
            concreteInode = try field(UInt64.self, reply, 16); id += 1
        }
        let concrete = try await exchange(fd, opcode: 14, id: id, inode: concreteInode, body: word(Int32(O_RDONLY)) + word(UInt32(0)))
        let h = try field(UInt64.self, concrete, 16); id += 1
        let data = try await exchange(fd, opcode: 15, id: id, inode: concreteInode,
            body: word(h) + word(UInt64(0)) + word(UInt32(4096)) + Data(repeating: 0, count: 20)); id += 1
        let doc = try JSONDecoder().decode([String: Value].self, from: Data(data.dropFirst(16)))
        #expect(doc["requestedURI"]?.stringValue == "resource://demo/items/a%20b")
        #expect(doc["contents"]?.arrayValue?.first?.objectValue?["text"]?.stringValue == "concrete")
        _ = try await exchange(fd, opcode: 18, id: id, inode: concreteInode, body: word(h) + Data(repeating: 0, count: 16)); id += 1
    }
    let tools = try await exchange(fd, opcode: 1, id: id, body: Data("tools\0".utf8)); id += 1
    let toolsInode = try field(UInt64.self, tools, 16)
    let tool = try await exchange(fd, opcode: 1, id: id, inode: toolsInode, body: Data("run\0".utf8)); id += 1
    let toolInode = try field(UInt64.self, tool, 16)
    let toolOpen = try await exchange(fd, opcode: 14, id: id, inode: toolInode, body: word(Int32(O_RDONLY)) + word(UInt32(0))); id += 1
    let toolHandle = try field(UInt64.self, toolOpen, 16)
    // Metadata visibility must not authorize dispatch. RUN fails before provider.
    let ioctl = word(toolHandle) + word(UInt32(0)) + word(LinuxIOCTL.run) + word(UInt64(0)) + word(UInt32(0)) + word(UInt32(0))
    _ = try await exchange(fd, opcode: 39, id: id, inode: toolInode, body: ioctl, expectedError: EACCES); id += 1
    _ = try await exchange(fd, opcode: 18, id: id, inode: toolInode, body: word(toolHandle) + Data(repeating: 0, count: 16)); id += 1
    #expect(await witness.counts() == [p03 ? 2 : 1, 0, 1, 0])
    _ = try await exchange(fd, opcode: 38, id: id, inode: 0)
}

