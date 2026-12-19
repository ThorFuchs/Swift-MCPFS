// SPDX-License-Identifier: Apache-2.0
import Foundation
import Glibc
import CLinuxMCPFS
import MCPFilesystem

/// The outcome of one tool invocation through a mounted tool file.
public struct ToolCommandResult: Equatable, Sendable {
    /// The bytes the tool file returned: the projected tool result.
    public let stdout: Data
    /// `0` when the tool succeeded, otherwise the projected error exit code.
    public let exitCode: Int32
}

/// Why a tool invocation through a mounted tool file failed.
public enum ToolCommandFailure: Error, Equatable, Sendable {
    /// The arguments are not a UTF-8 JSON object.
    case invalidInput
    /// The arguments exceed ``ToolCommand/maximumBytes``.
    case inputLimit
    /// The mount returned a malformed result frame.
    case invalidResult
    /// The result exceeds ``ToolCommand/maximumBytes``.
    case outputLimit
    /// Opening the tool file failed with this `errno`.
    case open(Int32)
    /// The ioctl with this command number failed with this `errno`.
    case ioctl(UInt32, Int32)
}

/// One explicitly requested invocation per open file. No ioctl retries, including
/// EINTR: after RUN is submitted, remote side effects may already have occurred.
public enum ToolCommand {
    /// The largest arguments and result, in bytes (1 MiB).
    public static let maximumBytes = 1_048_576
    private static func validate(_ input: Data) throws {
        guard input.count <= maximumBytes else { throw ToolCommandFailure.inputLimit }
        guard String(data: input, encoding: .utf8) != nil else { throw ToolCommandFailure.invalidInput }
        do {
            guard try JSONSerialization.jsonObject(with: input) is [String: Any] else { throw ToolCommandFailure.invalidInput }
        } catch { throw ToolCommandFailure.invalidInput }
    }
    /// Foundation is only an admission check, not a serializer. Original JSON
    /// bytes (including exact integer lexemes) are passed unchanged to the SDK.
    static func run(arguments: Data, exchange: (UInt32, Data) throws -> LinuxIOCTLReply) throws -> ToolCommandResult {
        try validate(arguments)
        return try perform(arguments, exchange: exchange)
    }
    private static func perform(_ arguments: Data, exchange: (UInt32, Data) throws -> LinuxIOCTLReply) throws -> ToolCommandResult {
        for start in stride(from: 0, to: arguments.count, by: InvocationFrame.payloadCapacity) {
            let end = min(start + InvocationFrame.payloadCapacity, arguments.count)
            let reply = try exchange(LinuxIOCTL.append, InvocationFrame.encode(Data(arguments.dropFirst(start).prefix(end - start))))
            guard reply.result == 0, reply.output.isEmpty else { throw ToolCommandFailure.invalidResult }
        }
        let run = try exchange(LinuxIOCTL.run, Data())
        guard run.output.isEmpty, let status = ToolProjection.Status(rawValue: Int(run.result)) else { throw ToolCommandFailure.invalidResult }
        var result = Data()
        while true {
            let reply = try exchange(LinuxIOCTL.next, Data())
            guard reply.result == 0 else { throw ToolCommandFailure.invalidResult }
            let chunk = try InvocationFrame.decode(reply.output)
            if chunk.isEmpty { break }
            guard chunk.count <= maximumBytes - result.count else { throw ToolCommandFailure.outputLimit }
            result.append(chunk)
        }
        guard String(data: result, encoding: .utf8) != nil else { throw ToolCommandFailure.invalidResult }
        if status == .text {
            let text: String
            do { text = try JSONDecoder().decode(String.self, from: result) }
            catch { throw ToolCommandFailure.invalidResult }
            return .init(stdout: Data(text.utf8), exitCode: 0)
        }
        do { _ = try JSONSerialization.jsonObject(with: result, options: [.fragmentsAllowed]) }
        catch { throw ToolCommandFailure.invalidResult }
        result.append(10)
        return .init(stdout: result, exitCode: status == .error ? 1 : 0)
    }
    /// Open a regular FUSE file advertising user.mcp.name. This verifies the
    /// expected interface, not the identity or trustworthiness of a remote server.
    public static func invoke(path: String, arguments: Data) throws -> ToolCommandResult {
        try validate(arguments)
        guard !path.utf8.contains(0) else { throw ToolCommandFailure.invalidInput }
        var fd: Int32 = -1
        let admission = path.withCString { mcpfs_open_tool($0, &fd) }
        guard admission == 0 else { throw ToolCommandFailure.open(admission) }
        defer { _ = Glibc.close(fd) }
        return try perform(arguments) { command, input in
            var buffer = command == LinuxIOCTL.next ? Data(count: InvocationFrame.size) : input
            var status: Int32 = 0
            let count = buffer.count
            let error = buffer.withUnsafeMutableBytes { p in
                mcpfs_tool_ioctl(fd, command, p.bindMemory(to: UInt8.self).baseAddress, count, &status)
            }
            guard error == 0 else { throw ToolCommandFailure.ioctl(command, error) }
            return .init(result: status, output: command == LinuxIOCTL.next ? buffer : Data())
        }
    }
}
