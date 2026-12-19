// SPDX-License-Identifier: Apache-2.0
import Foundation
import Glibc
import Testing
import MCPFilesystem
@testable import MCPFilesystemLinux

private func replay(_ input: Data, status: Int32, output: Data) throws -> ToolCommandResult {
    var collected = Data(), offset = 0, runs = 0, frames = 0
    let result = try ToolCommand.run(arguments: input) { command, frame in
        switch command {
        case LinuxIOCTL.append:
            #expect(runs == 0); collected.append(try InvocationFrame.decode(frame)); frames += 1
            return .init(result: 0, output: Data())
        case LinuxIOCTL.run:
            #expect(collected == input); runs += 1
            return .init(result: status, output: Data())
        case LinuxIOCTL.next:
            #expect(runs == 1)
            let chunk = Data(output.dropFirst(offset).prefix(InvocationFrame.payloadCapacity)); offset += chunk.count
            return .init(result: 0, output: try InvocationFrame.encode(chunk))
        default: throw LinuxFailure(ENOTTY)
        }
    }
    #expect(runs == 1 && frames == (input.count + 4091) / 4092 && offset == output.count)
    return result
}

@Test func toolCommandPreservesExactInputAndMultiFrameOutput() throws {
    let input = Data(("{\"integer\":9007199254740993,\"large\":18446744073709551615,\"padding\":\"" + String(repeating: "z", count: 8300) + "\"}").utf8)
    let result = try replay(input, status: 1, output: input)
    #expect(result.exitCode == 0 && result.stdout == input + Data([10]))
    let null = try replay(Data("{}".utf8), status: 1, output: Data("null".utf8))
    #expect(null.stdout == Data("null\n".utf8))
}

@Test func toolCommandTextAndErrorStatus() throws {
    let text = try replay(Data("{}".utf8), status: 3, output: Data(#""one\ntwo\\three""#.utf8))
    #expect(text.exitCode == 0 && text.stdout == Data("one\ntwo\\three".utf8))
    let error = try replay(Data("{}".utf8), status: 2, output: Data(#"{"isError":true}"#.utf8))
    #expect(error.exitCode == 1 && error.stdout == Data("{\"isError\":true}\n".utf8))
}

@Test func toolCommandRejectsInputBeforeExchange() throws {
    for input in [Data(), Data("[]".utf8), Data("{oops".utf8), Data([0xff])] {
        #expect(throws: ToolCommandFailure.invalidInput) {
            try ToolCommand.run(arguments: input) { _,_ in Issue.record("unexpected ioctl"); throw LinuxFailure(EIO) }
        }
    }
    #expect(throws: ToolCommandFailure.inputLimit) {
        try ToolCommand.run(arguments: Data(count: ToolCommand.maximumBytes + 1)) { _,_ in Issue.record("unexpected ioctl"); throw LinuxFailure(EIO) }
    }
}

@Test func toolCommandNeverRetriesRunOrMalformedReply() throws {
    var commands: [UInt32] = []
    #expect(throws: ToolCommandFailure.ioctl(LinuxIOCTL.run, EINTR)) {
        try ToolCommand.run(arguments: Data("{}".utf8)) { command,_ in
            commands.append(command)
            if command == LinuxIOCTL.run { throw ToolCommandFailure.ioctl(command, EINTR) }
            return .init(result: 0, output: Data())
        }
    }
    #expect(commands == [LinuxIOCTL.append, LinuxIOCTL.run])
    commands.removeAll()
    #expect(throws: InvocationError.invalidFrame) {
        try ToolCommand.run(arguments: Data("{}".utf8)) { command,_ in
            commands.append(command)
            return .init(result: command == LinuxIOCTL.run ? 1 : 0, output: Data())
        }
    }
    #expect(commands == [LinuxIOCTL.append, LinuxIOCTL.run, LinuxIOCTL.next])
    #expect(throws: ToolCommandFailure.invalidResult) { try replay(Data("{}".utf8), status: 9, output: Data()) }
}

@Test func toolCommandBoundsOutputEvenWithoutEOF() throws {
    var chunks = 0, runs = 0
    let full = try InvocationFrame.encode(Data(repeating: 65, count: InvocationFrame.payloadCapacity))
    #expect(throws: ToolCommandFailure.outputLimit) {
        try ToolCommand.run(arguments: Data("{}".utf8)) { command,_ in
            if command == LinuxIOCTL.next { chunks += 1; return .init(result: 0, output: full) }
            if command == LinuxIOCTL.run { runs += 1; return .init(result: 1, output: Data()) }
            return .init(result: 0, output: Data())
        }
    }
    #expect(runs == 1 && chunks == ToolCommand.maximumBytes / InvocationFrame.payloadCapacity + 1)
}

@Test func nativeHelperRejectsNonFuseAndFinalSymlink() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { do { try FileManager.default.removeItem(at: root) } catch { Issue.record("temporary fixture cleanup: \(error)") } }
    let path = root.appendingPathComponent("ordinary")
    try Data("ordinary file".utf8).write(to: path)
    #expect(throws: ToolCommandFailure.open(ENOTTY)) { try ToolCommand.invoke(path: path.path, arguments: Data("{}".utf8)) }
    let link = root.appendingPathComponent("link")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: path)
    #expect(throws: ToolCommandFailure.open(ELOOP)) { try ToolCommand.invoke(path: link.path, arguments: Data("{}".utf8)) }
}

@Test func toolScriptRejectsUnsafeHelperPaths() throws {
    for path in ["helper", "/", "/a/../b", "/a//b", "/a/./b", "/a'b", "/a\nb", "/a b", "/a/$HOME", "/a/", "/a/é"] {
        #expect(throws: LinuxFailure(EINVAL)) { try ToolScriptProjection(helperPath: path) }
    }
    let script = try ToolScriptProjection(helperPath: "/opt/mcpfs/bin/mcpfs-invoke")
    #expect(script.bytes == Data("#!/bin/sh\nexec '/opt/mcpfs/bin/mcpfs-invoke' \"$0\" \"$@\"\n".utf8))
}
