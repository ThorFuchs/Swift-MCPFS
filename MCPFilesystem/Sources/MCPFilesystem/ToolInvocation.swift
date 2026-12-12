// SPDX-License-Identifier: Apache-2.0
import Foundation

/// OpenAI MCPFS-compatible frame payload, independent of OS ioctl numbers.
/// Fixed 4096 bytes; length is little endian; the remaining bytes are padding.
public enum InvocationFrame {
    public static let size = 4096, payloadCapacity = 4092
    public static func encode(_ bytes: Data) throws -> Data {
        guard bytes.count <= payloadCapacity else { throw FilesystemError.limitExceeded }
        let n = UInt32(bytes.count)
        var frame = Data([UInt8(truncatingIfNeeded: n), UInt8(truncatingIfNeeded: n >> 8),
                          UInt8(truncatingIfNeeded: n >> 16), UInt8(truncatingIfNeeded: n >> 24)])
        frame.append(bytes); frame.append(Data(repeating: 0, count: size - frame.count))
        return frame
    }
    public static func decode(_ frame: Data) throws -> Data {
        guard frame.count == size else { throw InvocationError.invalidFrame }
        let n = frame.prefix(4).enumerated().reduce(UInt32(0)) { $0 | (UInt32($1.element) << ($1.offset * 8)) }
        guard n <= UInt32(payloadCapacity) else { throw InvocationError.invalidFrame }
        return Data(frame.dropFirst(4).prefix(Int(n)))
    }
}

public enum InvocationError: Error, Equatable, Sendable {
    case invalidFrame, alreadyStarted, notReady, missingProjection
}

/// The selected output representation. Text is still a JSON string on the wire;
/// the eventual helper decodes it before writing verbatim UTF-8 to stdout.
public struct ToolProjection: Sendable, Equatable {
    public enum Status: Int, Sendable { case json = 1, error = 2, text = 3 }
    public let bytes: Data
    public let status: Status
    public init(bytes: Data, status: Status) { self.bytes = bytes; self.status = status }
}
