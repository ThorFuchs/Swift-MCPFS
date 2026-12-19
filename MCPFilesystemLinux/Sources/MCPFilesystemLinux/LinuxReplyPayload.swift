// SPDX-License-Identifier: Apache-2.0
import Foundation
import Glibc
import CLinuxMCPFS

/// Native Linux FUSE reply payloads for a future negotiated dispatcher.
/// No request header, session negotiation, syscall, or mount is performed here.
public enum LinuxReplyPayload {
    private static func encode(kind: Int, _ writer: (UnsafeMutablePointer<UInt8>?, Int) -> Int32) throws -> Data {
        let count = mcpfs_reply_size(UInt32(kind))
        guard count > 0 else { throw LinuxFailure(EINVAL) }
        var bytes = Data(count: count)
        let status = bytes.withUnsafeMutableBytes { writer($0.bindMemory(to: UInt8.self).baseAddress, count) }
        guard status == 0 else { throw LinuxFailure(status) }
        return bytes
    }
    /// Encodes a `fuse_entry_out` reply body.
    public static func entry(_ attr: LinuxAttributes) throws -> Data {
        try attributes(attr, kind: Int(MCPFS_ENTRY_REPLY))
    }
    /// Encodes a `fuse_attr_out` reply body.
    public static func attributes(_ attr: LinuxAttributes) throws -> Data {
        try attributes(attr, kind: Int(MCPFS_ATTR_REPLY))
    }
    private static func attributes(_ attr: LinuxAttributes, kind: Int) throws -> Data {
        try encode(kind: kind) { out, count in
            mcpfs_encode_attributes(out, count, UInt32(kind), attr.inode, attr.size, attr.mode, attr.links, attr.uid, attr.gid)
        }
    }
    /// Encodes a `fuse_open_out` reply body for a file or directory handle.
    public static func open(handle: UInt64, directory: Bool = false) throws -> Data {
        try encode(kind: Int(MCPFS_OPEN_REPLY)) { mcpfs_encode_open($0, $1, handle, directory ? 1 : 0) }
    }
    /// Encodes a `fuse_ioctl_out` reply body followed by the output frame.
    public static func ioctl(_ reply: LinuxIOCTLReply) throws -> Data {
        // Only a NEXT reply may contain one fixed-size frame.
        guard reply.output.isEmpty || (reply.result == 0 && reply.output.count == 4096) else { throw LinuxFailure(EINVAL) }
        var result = try encode(kind: Int(MCPFS_IOCTL_REPLY)) { mcpfs_encode_ioctl($0, $1, reply.result) }
        result.append(reply.output)
        return result
    }
}
