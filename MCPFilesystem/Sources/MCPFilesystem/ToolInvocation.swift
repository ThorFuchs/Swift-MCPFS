// SPDX-License-Identifier: Apache-2.0
import Foundation

/// OpenAI MCPFS-compatible frame payload, independent of OS ioctl numbers.
/// Fixed 4096 bytes; length is little endian; the remaining bytes are padding.
public enum InvocationFrame {
    /// The size of every frame, in bytes.
    public static let size = 4096
    /// The most payload bytes in one frame.
    public static let payloadCapacity = 4092
    /// Encodes up to ``payloadCapacity`` bytes into one frame.
    public static func encode(_ bytes: Data) throws -> Data {
        guard bytes.count <= payloadCapacity else { throw FilesystemError.limitExceeded }
        let n = UInt32(bytes.count)
        var frame = Data([UInt8(truncatingIfNeeded: n), UInt8(truncatingIfNeeded: n >> 8),
                          UInt8(truncatingIfNeeded: n >> 16), UInt8(truncatingIfNeeded: n >> 24)])
        frame.append(bytes); frame.append(Data(repeating: 0, count: size - frame.count))
        return frame
    }
    /// Decodes the payload of one frame.
    /// - Throws: ``InvocationError/invalidFrame`` for a malformed frame.
    public static func decode(_ frame: Data) throws -> Data {
        guard frame.count == size else { throw InvocationError.invalidFrame }
        let n = frame.prefix(4).enumerated().reduce(UInt32(0)) { $0 | (UInt32($1.element) << ($1.offset * 8)) }
        guard n <= UInt32(payloadCapacity) else { throw InvocationError.invalidFrame }
        return Data(frame.dropFirst(4).prefix(Int(n)))
    }
}

/// Why a tool-file operation was refused.
public enum InvocationError: Error, Equatable, Sendable {
    /// A frame is malformed or the arguments are not a JSON object.
    case invalidFrame
    /// The tool already ran on this handle; it runs at most once.
    case alreadyStarted
    /// No result is available yet.
    case notReady
    /// The tool result could not be projected to bytes.
    case missingProjection
}

/// The selected output representation. Text is still a JSON string on the wire;
/// the eventual helper decodes it before writing verbatim UTF-8 to stdout.
public struct ToolProjection: Sendable, Equatable {
    /// How to present the bytes.
    public enum Status: Int, Sendable {
        /// A JSON document: structured content or the content array.
        case json = 1
        /// The tool reported an error; the bytes describe it.
        case error = 2
        /// A single text block, as a JSON string.
        case text = 3
    }
    /// The projected result bytes.
    public let bytes: Data
    /// How to present the bytes.
    public let status: Status
    /// Creates a projection.
    public init(bytes: Data, status: Status) { self.bytes = bytes; self.status = status }
}
