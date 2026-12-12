// SPDX-License-Identifier: Apache-2.0
import Foundation
import JSON
import MCPClient
import MCPProtocol
import MCPSkillsClient
import MCPFilesystem

/// Host chooses what to expose from an already-authorized, dedicated Client.
/// All exposure is opt-in. Tool visibility never implies permission to invoke.
public struct SDKProjectionPolicy: Sendable {
    public let resources: Bool, tools: Bool, skills: Bool
    public let allowedTools: Set<Data>
    public let maximumPages: Int
    public init(resources: Bool = false, tools: Bool = false, skills: Bool = false,
                allowedTools: Set<Data> = [], maximumPages: Int = 128) {
        self.resources = resources; self.tools = tools; self.skills = skills
        self.allowedTools = allowedTools; self.maximumPages = maximumPages
    }
}

public enum SDKProjectionError: Error, Equatable, Sendable {
    case ambiguousResourceContents
    case invalidArguments
    case invalidToolResult
    case invalidSkillManifest
    /// The call already happened. Never interpret this as rollback or retry automatically.
    case nonCompleteToolResult(String)
}

/// Frozen projection of a single SDK Client's catalog. No second protocol engine.
/// Host owns the client's transport lifetime and effective authorization context.
/// Do not share a Client with a different mount or independently refresh its tool catalog.
public struct SDKFilesystemBackend: FilesystemBackend {
    private let client: Client
    private let resourceKeys: Set<Data>
    private let skillFiles: [Data: SkillEntry]
    private let allowedTools: Set<Data>
    private let limits: FilesystemLimits

    /// Discovery publishes a Mount only after all selected listings finish successfully.
    /// No resource reads, tool calls, or skill file fetches occur during discovery.
    public static func discover(name: String, client: Client, policy: SDKProjectionPolicy,
                                limits: FilesystemLimits = .init()) async throws -> Mount {
        guard limits.fileBytes > 0, limits.toolBytes > 0, limits.openHandles > 0,
              limits.snapshotBytes >= limits.fileBytes, limits.concurrentCalls > 0 else {
            throw FilesystemError.invalidCatalog
        }
        let nameBytes = name.utf8
        guard (1...64).contains(nameBytes.count), nameBytes.allSatisfy({
            (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95
        }) else { throw FilesystemError.invalidCatalog }

        var budget = try CatalogDiscoveryBudget(maximumPages: policy.maximumPages,
            maximumEntries: limits.catalogEntries, maximumBytes: limits.catalogBytes)
        try budget.charge(nameBytes.count)
        // The SDK validates wire responses and its configured JSON limits.
        let server = try await client.discover()
        var items: [CatalogItem] = []
        var resources: Set<Data> = [], tools: Set<Data> = []
        var skillFiles: [Data: SkillEntry] = [:]
        let codecLimits = client.configuration.limits

        if policy.resources && server.capabilities["resources"] != nil {
            budget.beginListing()
            var cursor: String?
            repeat {
                try budget.beginPage()
                let page = try await client.listResources(cursor: cursor)
                for resource in page.items {
                    try budget.admit(.resource, key: resource.uri)
                    // Skill bytes must use the dedicated manifest-verified path.
                    // Exclude the reserved URI scheme (ASCII case insensitive).
                    if resource.uri.utf8.prefix(6).map({ (65...90).contains($0) ? $0 + 32 : $0 }) == Array("skill:".utf8) { continue }
                    resources.insert(Data(resource.uri.utf8))
                    try budget.charge(resource.name.utf8.count)
                    try budget.charge(resource.description?.utf8.count ?? 0)
                    items.append(.init(kind: .resource, key: resource.uri, displayName: resource.name, summary: resource.description))
                }
                cursor = try budget.continuation(page.nextCursor)
            } while cursor != nil
        }

        if policy.tools && server.capabilities["tools"] != nil {
            budget.beginListing()
            var cursor: String?
            repeat {
                try budget.beginPage()
                let page = try await client.listTools(cursor: cursor)
                for tool in page.items {
                    let metadata = try WireCodec.write(tool.raw, limits: codecLimits).result
                    guard metadata.count <= limits.fileBytes else { throw FilesystemError.limitExceeded }
                    try budget.admit(.tool, key: tool.name, metadataBytes: metadata.count)
                    let key = Data(tool.name.utf8)
                    if policy.allowedTools.contains(key) { tools.insert(key) }
                    try budget.charge(tool.name.utf8.count)
                    try budget.charge(tool.description?.utf8.count ?? 0)
                    items.append(.init(kind: .tool, key: tool.name, metadata: metadata, displayName: tool.name, summary: tool.description))
                }
                cursor = try budget.continuation(page.nextCursor)
            } while cursor != nil
        }

        if policy.skills && SkillsClient.isSupported(by: server) {
            let skills = SkillsClient(client: client)
            var authority = FixedSkillAuthority()
            var entries: [Data: SkillEntry] = [:]
            budget.beginListing()
            var cursor: String?
            repeat {
                try budget.beginPage()
                let page = try await skills.list(cursor: cursor)
                for entry in page.items {
                    // Retain the validated original entry; charge every manifest and claim.
                    try budget.charge(try WireCodec.write(entry.raw, limits: codecLimits).result.count)
                    let files = entry.files.map { FixedSkillFile(uri: $0.uri, digest: $0.digest, size: $0.size) }
                    try authority.register(root: entry.uri, files: files, maximumFileBytes: limits.fileBytes, budget: &budget)
                    entries[Data(entry.uri.utf8)] = entry
                }
                cursor = try budget.continuation(page.nextCursor)
            } while cursor != nil
            try authority.validateNestedCompleteness()
            // Only unique, consistently declared files become projection items.
            // A nested SKILL.md must be verified against its own declaring root.
            for selection in authority.selections.values.sorted(by: {
                $0.file.uri.utf8.lexicographicallyPrecedes($1.file.uri.utf8)
            }) {
                try Task.checkCancellation()
                guard let entry = entries[Data(selection.root.utf8)] else { throw SDKProjectionError.invalidSkillManifest }
                let uri = selection.file.uri
                let root = uri.utf8.elementsEqual(entry.uri.utf8)
                let name = root ? entry.name : nil, summary = root ? entry.description : nil
                try budget.charge(name?.utf8.count ?? 0)
                try budget.charge(summary?.utf8.count ?? 0)
                skillFiles[Data(uri.utf8)] = entry
                items.append(.init(kind: .skill, key: uri, displayName: name, summary: summary))
            }
        }
        try Task.checkCancellation()
        let backend = Self(client: client, resourceKeys: resources, skillFiles: skillFiles,
                           allowedTools: tools, limits: limits)
        return Mount(name: name, backend: backend, items: items, allowedTools: tools)
    }

    public func readResource(uri: String) async throws -> Data {
        guard resourceKeys.contains(Data(uri.utf8)) else { throw FilesystemError.denied }
        try Task.checkCancellation()
        let contents = try await client.readResource(uri)
        try Task.checkCancellation()
        // One file represents one exact URI; never concatenate or silently select foreign content.
        guard contents.count == 1, let content = contents.first,
              content.uri.utf8.elementsEqual(uri.utf8) else { throw SDKProjectionError.ambiguousResourceContents }
        switch content {
        case .text(_, _, let text):
            guard text.utf8.count <= limits.fileBytes else { throw FilesystemError.limitExceeded }
            return Data(text.utf8)
        case .blob(_, _, let bytes):
            guard bytes.count <= limits.fileBytes else { throw FilesystemError.limitExceeded }
            return bytes
        }
    }

    public func readSkill(uri: String) async throws -> Data {
        guard let entry = skillFiles[Data(uri.utf8)] else { throw FilesystemError.denied }
        try Task.checkCancellation()
        let skills = SkillsClient(client: client)
        // Verify root digest, size and frontmatter before delivering any skill file.
        // No cache yet; a supporting file open may fetch its root and then the file.
        let verified = try await skills.load(entry)
        try Task.checkCancellation()
        if entry.uri.utf8.elementsEqual(uri.utf8) {
            guard verified.markdown.utf8.count <= limits.fileBytes else { throw FilesystemError.limitExceeded }
            return Data(verified.markdown.utf8)
        }
        let bytes = try await skills.file(uri, of: verified)
        try Task.checkCancellation()
        guard bytes.count <= limits.fileBytes else { throw FilesystemError.limitExceeded }
        return Data(bytes)
    }

    public func callTool(name: String, arguments: Data) async throws -> ToolOutput {
        guard allowedTools.contains(Data(name.utf8)) else { throw FilesystemError.denied }
        guard arguments.count <= limits.toolBytes else { throw FilesystemError.limitExceeded }
        try Task.checkCancellation()
        // Preserve the SDK's exact JSON number and string semantics.
        let input = try WireCodec.parse(Array(arguments), limits: client.configuration.limits).result
        guard input.objectValue != nil else { throw SDKProjectionError.invalidArguments }
        let result = try await client.callTool(name, arguments: input)
        try Task.checkCancellation()
        guard result.resultType == "complete" else { throw SDKProjectionError.nonCompleteToolResult(result.resultType) }
        let bytes = try WireCodec.write(result.raw, limits: client.configuration.limits).result
        guard bytes.count <= limits.toolBytes else { throw FilesystemError.limitExceeded }
        // Keep the entire validated result object, including content and structuredContent.
        let projection = try SDKToolProjection.select(result, rawBytes: bytes, limits: client.configuration.limits)
        guard projection.bytes.count <= limits.toolBytes else { throw FilesystemError.limitExceeded }
        return .init(bytes: bytes, isError: result.isError, projection: projection)
    }
}
