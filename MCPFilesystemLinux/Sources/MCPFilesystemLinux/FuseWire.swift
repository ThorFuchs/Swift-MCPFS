// SPDX-License-Identifier: Apache-2.0
import Foundation
import Glibc

/// Restricted native-endian Linux FUSE 7.31 wire subset. Layouts are checked
/// against installed UAPI headers by FuseABIAssertions.c.
public enum FuseWire {
    /// The largest FUSE packet the driver reads or writes: 1 MiB plus header room.
    public static let maximumPacket = 1_048_576 + 4096
    static func value<T: FixedWidthInteger>(_ type: T.Type, _ bytes: Data, _ offset: Int) throws -> T {
        guard offset >= 0, offset <= bytes.count, MemoryLayout<T>.size <= bytes.count - offset else { throw LinuxFailure(EPROTO) }
        return bytes.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: T.self) }
    }
    static func append<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        var copy = value; withUnsafeBytes(of: &copy) { data.append(contentsOf: $0) }
    }
    struct Request: Sendable {
        let opcode: UInt32, unique: UInt64, inode: UInt64, uid: UInt32
        let body: Data
        init(_ packet: Data) throws {
            guard (40...maximumPacket).contains(packet.count), try value(UInt32.self, packet, 0) == packet.count,
                  try value(UInt32.self, packet, 36) == 0 else { throw LinuxFailure(EPROTO) }
            opcode = try value(UInt32.self, packet, 4); unique = try value(UInt64.self, packet, 8)
            inode = try value(UInt64.self, packet, 16); uid = try value(UInt32.self, packet, 24)
            guard unique != 0 else { throw LinuxFailure(EPROTO) }
            body = Data(packet.dropFirst(40))
        }
        func size(_ n: Int) throws { guard body.count == n else { throw LinuxFailure(EPROTO) } }
        func u32(_ i: Int) throws -> UInt32 { try value(UInt32.self, body, i) }
        func u64(_ i: Int) throws -> UInt64 { try value(UInt64.self, body, i) }
        func name() throws -> String {
            guard (2...256).contains(body.count), body.last == 0,
                  body.dropLast().allSatisfy({ $0 > 0 && $0 < 128 && $0 != 47 }) else { throw LinuxFailure(EINVAL) }
            return String(decoding: body.dropLast(), as: UTF8.self)
        }
    }
    static func reply(_ id: UInt64, error: Int32 = 0, body: Data = Data()) -> Data {
        let code = (0...4095).contains(error) ? error : EIO
        precondition(body.count <= maximumPacket - 16)
        var result = Data(); append(UInt32(16 + (code == 0 ? body.count : 0)), to: &result)
        append(-code, to: &result); append(id, to: &result)
        if code == 0 { result.append(body) }; return result
    }
    static func negotiate(_ r: Request) throws -> Data {
        // Accept Linux 7.31+ (including extended INIT input), advertise only
        // 7.31, no optional flags, no writeback or security extensions.
        guard r.body.count == 16 || r.body.count == 64, try r.u32(0) == 7,
              try r.u32(4) >= 31 else { throw LinuxFailure(EPROTO) }
        var out = Data()
        for x: UInt32 in [7, 31, 0, 0] { append(x, to: &out) }
        append(UInt16(16), to: &out); append(UInt16(12), to: &out)
        append(UInt32(65_536), to: &out); append(UInt32(1), to: &out)
        out.append(Data(repeating: 0, count: 64 - out.count)); return out
    }
}
