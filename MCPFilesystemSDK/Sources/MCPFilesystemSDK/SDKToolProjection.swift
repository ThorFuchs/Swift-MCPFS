// SPDX-License-Identifier: Apache-2.0
import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import MCP
import MCPFilesystem

public extension NamespaceHashing {
    /// SHA-256 from the platform crypto provider (CryptoKit, or swift-crypto
    /// on Linux). Passing it to ``MCPFilesystem/VirtualFilesystem`` opts in to
    /// hashing of names longer than a path component allows.
    static var sdkSHA256: Self { .init { Data(SHA256.hash(data: $0)) } }
}

/// Selects the MCPFS reference payload of a tool result, keeping the full
/// result next to it.
///
/// - An error result projects the whole result, status `.error`.
/// - `structuredContent` projects as JSON, status `.json`.
/// - A single text block without annotations projects as a JSON string,
///   status `.text`.
/// - Anything else projects the `content` array as JSON, status `.json`.
enum SDKToolProjection {
    static func select(_ result: CallTool.Result, rawBytes: Data) throws -> ToolProjection {
        if result.isError { return .init(bytes: rawBytes, status: .error) }
        if let structured = result.structuredContent {
            return .init(bytes: try SDKJSON.encode(structured), status: .json)
        }
        if result.content.count == 1, case .text(let text, let annotations, _) = result.content[0], annotations == nil {
            return .init(bytes: try SDKJSON.encode(text), status: .text)
        }
        return .init(bytes: try SDKJSON.encode(result.content), status: .json)
    }
}

/// The one JSON encoding the adapter writes: sorted keys, unescaped slashes.
enum SDKJSON {
    static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }

    /// The `mcpfs.resource-contents.v1` document, with its fields in the
    /// documented order: `format`, `requestedURI`, `contents`; each part
    /// `uri`, `mimeType` (when present), then `text` or `blob` (base64).
    static func decodedPartsDocument(requestedURI: String, parts: [ResourceContentPart]) throws -> Data {
        var out = Data(#"{"format":"mcpfs.resource-contents.v1","requestedURI":"#.utf8)
        out.append(try encode(requestedURI))
        out.append(contentsOf: Data(#","contents":["#.utf8))
        for (index, part) in parts.enumerated() {
            try Task.checkCancellation()
            if index > 0 { out.append(UInt8(ascii: ",")) }
            out.append(contentsOf: Data(#"{"uri":"#.utf8)); out.append(try encode(part.uri))
            if let mime = part.mimeType {
                out.append(contentsOf: Data(#","mimeType":"#.utf8)); out.append(try encode(mime))
            }
            switch part.payload {
            case .text(let text): out.append(contentsOf: Data(#","text":"#.utf8)); out.append(try encode(text))
            case .blob(let bytes):
                out.append(contentsOf: Data(#","blob":"#.utf8)); out.append(try encode(bytes.base64EncodedString()))
            }
            out.append(UInt8(ascii: "}"))
        }
        out.append(contentsOf: Data("]}".utf8))
        return out
    }
}
