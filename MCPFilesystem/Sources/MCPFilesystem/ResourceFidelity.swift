// SPDX-License-Identifier: Apache-2.0
import Foundation

/// Representation is chosen explicitly, before discovery. Never sniff a result
/// and silently change a raw-byte file into a document.
public enum ResourceRepresentation: Sendable, Equatable {
    /// Exactly one content part with the requested URI, as its raw bytes.
    case exactSingle
    /// All content parts in order, as a JSON document.
    case orderedContents
    /// Exact validated semantic ReadResourceResult, not decoded-part projection.
    case validatedEnvelope
}

/// These are the typed, already-decoded contents, not a raw protocol envelope.
/// The SDK adapter remains responsible for method validation and JSON encoding.
public struct ResourceContentPart: Sendable {
    /// The decoded content of a part.
    public enum Payload: Sendable {
        /// Text content.
        case text(String)
        /// Binary content, already decoded from base64.
        case blob(Data)
        /// The payload size in bytes (UTF-8 for text).
        public var byteCount: Int {
            switch self { case .text(let s): s.utf8.count; case .blob(let d): d.count }
        }
        /// The payload bytes (UTF-8 for text).
        public var bytes: Data {
            switch self { case .text(let s): Data(s.utf8); case .blob(let d): d }
        }
    }
    /// The URI the server gave the part.
    public let uri: String
    /// The part's MIME type, if any.
    public let mimeType: String?
    /// The part's content.
    public let payload: Payload
    /// Creates a content part.
    public init(uri: String, mimeType: String? = nil, payload: Payload) {
        self.uri = uri; self.mimeType = mimeType; self.payload = payload
    }
}

/// Why resource contents, a grant, a watch or a dynamic skill was refused.
public enum ResourceFidelityError: Error, Equatable, Sendable {
    /// An exact-single read returned more or other parts than the one requested.
    case ambiguousContents
    /// A URI is not admitted for this mount, or is a skill URI.
    case unadmittedURI
    /// A template uses syntax beyond whole-path-segment variables.
    case unsupportedTemplate
    /// A grant's template, arguments and URI do not agree.
    case invalidBinding
    /// The server honored a different watch filter than requested.
    case watchMismatch
    /// The watch ended; it cannot be reopened in this generation.
    case watchEnded
    /// An event arrived before the watch was acknowledged.
    case watchNotAcknowledged
    /// An event arrived outside the acknowledged filter.
    case unexpectedEvent
    /// A dynamic skill directory listing is malformed or inconsistent.
    case invalidDynamicDirectory
    /// A dynamic skill claims a file that another skill owns.
    case conflictingSkillAuthority
}

/// Admission checks for resource contents before they become file bytes.
public enum ResourceFidelity {
    /// A returned part cannot expand the mount's authority. Preserve order and
    /// repeated identities in document mode, without interpreting them as paths.
    /// A requested resource may contain multiple *already admitted* resource URIs.
    /// Skill content must continue through its separate verification path.
    public static func admit(requested: String, allowed: Set<Data>, parts: [ResourceContentPart],
                             representation: ResourceRepresentation, maximumBytes: Int,
                             maximumParts: Int = 256) throws {
        guard maximumBytes > 0, (1...256).contains(maximumParts) else { throw FilesystemError.invalidCatalog }
        guard allowed.contains(Data(requested.utf8)), !isSkillURI(requested) else {
            throw ResourceFidelityError.unadmittedURI
        }
        if representation == .exactSingle {
            guard parts.count == 1, parts[0].uri.utf8.elementsEqual(requested.utf8) else {
                throw ResourceFidelityError.ambiguousContents
            }
            // Preserve the established raw-byte limit for singleton files.
            guard parts[0].payload.byteCount <= maximumBytes else { throw FilesystemError.limitExceeded }
            try Task.checkCancellation()
            return
        }
        guard parts.count <= maximumParts else { throw FilesystemError.limitExceeded }
        var remaining = maximumBytes
        for part in parts {
            try Task.checkCancellation()
            guard !isSkillURI(part.uri), allowed.contains(Data(part.uri.utf8)) else {
                throw ResourceFidelityError.unadmittedURI
            }
            for size in [part.uri.utf8.count, part.mimeType?.utf8.count ?? 0, part.payload.byteCount] {
                guard size <= remaining else { throw FilesystemError.limitExceeded }
                remaining -= size
            }
        }
        // Encoding overhead (including base64 and JSON escaping) is charged by
        // the adapter against the same file limit after bounded encoding.
        try Task.checkCancellation()
    }

    /// Whether `uri` has the `skill:` scheme, ignoring case.
    public static func isSkillURI(_ uri: String) -> Bool {
        uri.utf8.prefix(6).map { (65...90).contains($0) ? $0 + 32 : $0 } == Array("skill:".utf8)
    }
}

/// A host chooses explicit concrete URIs, never an open-ended template matcher.
/// This first profile accepts literal absolute hierarchical URIs and whole-path-
/// segment {var} substitutions only. No authority/query/fragment substitution,
/// RFC6570 operators, lists, explode, prefix modifiers or percent-decoding.
public struct ConcreteResourceGrant: Sendable {
    /// The resource template, such as `resource://demo/items/{id}`.
    public let template: String
    /// The value of each template variable.
    public let arguments: [String: String]
    /// The concrete URI: the template with every variable replaced.
    public let uri: String

    /// Creates a grant and checks that `uri` is exactly `template` expanded
    /// with `arguments`.
    /// - Throws: ``ResourceFidelityError/unsupportedTemplate`` or
    ///   ``ResourceFidelityError/invalidBinding``.
    public init(template: String, arguments: [String: String], uri: String) throws {
        guard template.utf8.count <= 3000, uri.utf8.count <= 3000,
              arguments.count <= 32, !ResourceFidelity.isSkillURI(template),
              !ResourceFidelity.isSkillURI(uri),
              !template.utf8.contains(0), !uri.utf8.contains(0) else {
            throw ResourceFidelityError.invalidBinding
        }
        let source = Array(template.utf8)
        guard let colon = source.firstIndex(of: 58), colon > 0,
              Self.alpha(source[0]), source[..<colon].allSatisfy({ Self.alpha($0) || Self.digit($0) || [43,45,46].contains($0) }),
              source.dropFirst(colon + 1).starts(with: [47,47]),
              !source.contains(63), !source.contains(35) else { throw ResourceFidelityError.unsupportedTemplate }
        // Literal authority, then at least one path segment; file:/// is valid.
        let tail = source.dropFirst(colon + 3)
        guard let slash = tail.firstIndex(of: 47),
              tail[..<slash].allSatisfy({ Self.literal($0) && $0 != 123 && $0 != 125 }) else {
            throw ResourceFidelityError.unsupportedTemplate
        }
        let segments = tail.dropFirst(slash - tail.startIndex + 1).split(separator: 47, omittingEmptySubsequences: false)
        var used = Set<String>(), output = Array(source[...slash])
        let hex = Array("0123456789ABCDEF".utf8)
        for (i, segment) in segments.enumerated() {
            if i != 0 { output.append(47) }
            if segment.first == 123 && segment.last == 125 {
                let nameBytes = segment.dropFirst().dropLast()
                guard let first = nameBytes.first, Self.alpha(first) || first == 95,
                      nameBytes.count <= 64,
                      nameBytes.allSatisfy({ Self.alpha($0) || Self.digit($0) || $0 == 95 }) else {
                    throw ResourceFidelityError.unsupportedTemplate
                }
                let name = String(decoding: nameBytes, as: UTF8.self)
                guard let value = arguments[name], !value.isEmpty, value.utf8.count <= 1024,
                      !value.utf8.contains(0), !value.utf8.elementsEqual([46]), !value.utf8.elementsEqual([46,46]) else {
                    throw ResourceFidelityError.invalidBinding
                }
                used.insert(name)
                for b in value.utf8 {
                    if Self.unreserved(b) { output.append(b) }
                    else { output.append(contentsOf: [37, hex[Int(b >> 4)], hex[Int(b & 15)]]) }
                    guard output.count <= 3000 else { throw FilesystemError.limitExceeded }
                }
            } else {
                guard !segment.contains(123), !segment.contains(125),
                      segment.allSatisfy(Self.literal), !segment.elementsEqual([46]), !segment.elementsEqual([46,46]) else {
                    throw ResourceFidelityError.unsupportedTemplate
                }
                output.append(contentsOf: segment)
            }
            guard output.count <= 3000 else { throw FilesystemError.limitExceeded }
        }
        guard !used.isEmpty, used == Set(arguments.keys), output.elementsEqual(uri.utf8) else {
            throw ResourceFidelityError.invalidBinding
        }
        self.template = template; self.arguments = arguments; self.uri = uri
    }

    private static func alpha(_ b: UInt8) -> Bool { (65...90).contains(b) || (97...122).contains(b) }
    private static func digit(_ b: UInt8) -> Bool { (48...57).contains(b) }
    private static func unreserved(_ b: UInt8) -> Bool { alpha(b) || digit(b) || [45,46,95,126].contains(b) }
    // Existing literal URI spelling is retained. The SDK validates wire URIs;
    // this host profile also excludes whitespace, backslash and non-ASCII literals.
    private static func literal(_ b: UInt8) -> Bool { (33...126).contains(b) && b != 92 }
}
