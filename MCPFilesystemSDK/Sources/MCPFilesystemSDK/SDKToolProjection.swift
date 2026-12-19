// SPDX-License-Identifier: Apache-2.0
import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import JSON
import MCPClient
import MCPProtocol
import MCPFilesystem

/// Reuse the same platform crypto provider as the SDK's verified Skills client.
/// Passing this provider to VirtualFilesystem opts in to long-name hashing.
public extension NamespaceHashing {
    static var sdkSHA256: Self { .init { Data(SHA256.hash(data: $0)) } }
}

/// Select the reference MCPFS payload without losing the full result envelope.
/// Uses only the SDK's validated JSON and wire codec, never Foundation JSONSerialization.
enum SDKToolProjection {
    static func select(_ result: ToolResult, rawBytes: Data, limits: JSONLimits) throws -> ToolProjection {
        guard result.resultType == "complete" else { throw SDKProjectionError.nonCompleteToolResult(result.resultType) }
        if result.isError { return .init(bytes: rawBytes, status: .error) }
        guard let object = result.raw.objectValue, let content = object["content"]?.arrayValue else {
            throw SDKProjectionError.invalidToolResult
        }
        let value: JSON
        let status: ToolProjection.Status
        if let structured = object["structuredContent"] {
            value = structured; status = .json // an explicitly present null is not absence
        } else if content.count == 1, let block = content[0].objectValue,
                  block["type"]?.stringValue == "text", let text = block["text"]?.stringValue,
                  block["annotations"] == nil {
            value = .string(text); status = .text
        } else {
            value = .array(content); status = .json
        }
        return .init(bytes: try WireCodec.write(value, limits: limits).result, status: status)
    }
}
