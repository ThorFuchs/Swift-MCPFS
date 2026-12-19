// SPDX-License-Identifier: Apache-2.0
import Foundation

/// Why tool arguments were refused.
public enum InvocationInputError: String, Error, Equatable, Sendable {
    /// The argument flags are not recognized.
    case invalidSyntax
    /// A value is not valid JSON, or the whole input is not a JSON object.
    case invalidJSON
    /// The input exceeds a size or count limit.
    case inputLimit
    /// An argument name is empty, too long or not acceptable.
    case invalidName
    /// An argument name appears twice.
    case duplicateName
}

/// Input admission and assembly only. Parsing never reads stdin, opens a tool,
/// or submits RUN. Foundation validates JSON; original value bytes are retained.
public enum InvocationInput: Equatable, Sendable {
    /// A JSON object assembled from the command line.
    case bytes(Data)
    /// The JSON object is read from standard input.
    case standardInput

    /// The largest input, in bytes (1 MiB).
    public static let maximumBytes = 1_048_576
    /// The most named arguments.
    public static let maximumNamedArguments = 256
    /// The longest argument name, in bytes.
    public static let maximumNameBytes = 1024

    /// Parses `--stdin`, `--json OBJECT` or named arguments.
    public static func parse(_ args: [String]) throws -> Self {
        if args == ["--stdin"] { return .standardInput }
        if args.count == 2, args[0] == "--json" {
            let bytes = Data(args[1].utf8)
            try validateObject(bytes)
            return .bytes(bytes)
        }
        guard !args.isEmpty, args.count.isMultiple(of: 3),
              args.count / 3 <= maximumNamedArguments else {
            throw InvocationInputError.invalidSyntax
        }
        var object = Data([123]), names: Set<Data> = []
        for offset in stride(from: 0, to: args.count, by: 3) {
            guard args[offset] == "--arg" else { throw InvocationInputError.invalidSyntax }
            let name = args[offset + 1], key = Data(name.utf8)
            guard !key.isEmpty, key.count <= maximumNameBytes,
                  !key.contains(0) else { throw InvocationInputError.invalidName }
            guard names.insert(key).inserted else { throw InvocationInputError.duplicateName }
            let value = Data(args[offset + 2].utf8)
            try validateValue(value)
            // JSONEncoder escapes the key only. It never sees the value, so
            // integers, decimal scales, exponents and nested JSON remain exact.
            let quotedKey = try JSONEncoder().encode(name)
            let extra = (offset == 0 ? 0 : 1) + quotedKey.count + 1 + value.count
            guard extra <= maximumBytes - object.count - 1 else {
                throw InvocationInputError.inputLimit
            }
            if offset != 0 { object.append(44) }
            object.append(quotedKey); object.append(58); object.append(value)
        }
        object.append(125)
        return .bytes(object)
    }

    /// Caller supplies the read operation only at explicit invocation time.
    /// A complete bounded JSON object is required before the tool is opened.
    public func arguments(read: (Int) throws -> Data?) throws -> Data {
        switch self {
        case .bytes(let bytes):
            try Self.validateObject(bytes)
            return bytes
        case .standardInput:
            var bytes = Data()
            while let chunk = try read(min(32_768, Self.maximumBytes - bytes.count + 1)), !chunk.isEmpty {
                guard chunk.count <= Self.maximumBytes - bytes.count else {
                    throw InvocationInputError.inputLimit
                }
                bytes.append(chunk)
            }
            try Self.validateObject(bytes)
            return bytes
        }
    }

    private static func validateObject(_ bytes: Data) throws {
        try validateValue(bytes)
        do {
            guard try JSONSerialization.jsonObject(with: bytes) is [String: Any] else {
                throw InvocationInputError.invalidJSON
            }
        } catch { throw InvocationInputError.invalidJSON }
    }

    private static func validateValue(_ bytes: Data) throws {
        guard bytes.count <= maximumBytes else { throw InvocationInputError.inputLimit }
        guard !bytes.isEmpty, String(data: bytes, encoding: .utf8) != nil else {
            throw InvocationInputError.invalidJSON
        }
        do { _ = try JSONSerialization.jsonObject(with: bytes, options: [.fragmentsAllowed]) }
        catch { throw InvocationInputError.invalidJSON }
    }
}
