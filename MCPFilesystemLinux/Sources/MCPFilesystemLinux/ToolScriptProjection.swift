// SPDX-License-Identifier: Apache-2.0
import Foundation
import Glibc

/// Explicit mount-owner policy. Never insert remote names, schemas or descriptions
/// into executable code. The owner must keep the trusted helper path stable.
public struct ToolScriptProjection: Sendable {
    let bytes: Data
    /// Creates the projection for an absolute helper path.
    ///
    /// - Parameter helperPath: An absolute path of 2 to 4096 bytes, made only
    ///   of ASCII letters, digits, `/`, `.`, `-` and `_`, without empty, `.` or
    ///   `..` components.
    /// - Throws: ``LinuxFailure`` with `EINVAL` for any other path.
    public init(helperPath: String) throws {
        let path = Array(helperPath.utf8)
        guard (2...4096).contains(path.count), path.first == 47,
              path.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) ||
                  (48...57).contains($0) || [UInt8(47), 46, 45, 95].contains($0) }),
              helperPath.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
                .allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { throw LinuxFailure(EINVAL) }
        bytes = Data("#!/bin/sh\nexec '\(helperPath)' \"$0\" \"$@\"\n".utf8)
    }
}
