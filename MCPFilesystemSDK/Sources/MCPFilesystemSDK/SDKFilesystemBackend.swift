// SPDX-License-Identifier: Apache-2.0
import Foundation
import JSON
import MCPClient
import MCPProtocol
import MCPSkillsClient
import MCPFilesystem

/// Explicit per-server options for the experimental P03 consumer. Defaults
/// retain the accepted P02-B projection and perform no extra exchanges.
public struct SDKResourceOptions: Sendable {
    public let representation: ResourceRepresentation
    public let concreteResources: [ConcreteResourceGrant]
    public let watchURIs: [String]
    public let watchCatalogChanges: Bool
    public let maximumCacheTTL: Duration?
    public let dynamicSkills: Bool
    public var watchesResources: Bool { watchCatalogChanges || !watchURIs.isEmpty }
    public var resourceDefaults: Bool { representation == .exactSingle && concreteResources.isEmpty && !watchesResources && maximumCacheTTL == nil }
    public var isDefault: Bool { resourceDefaults && !dynamicSkills }
    public func validate() throws {
        if let maximumCacheTTL {
            guard maximumCacheTTL > .zero, maximumCacheTTL <= .seconds(30), representation == .exactSingle, !watchURIs.isEmpty else {
                throw FilesystemError.invalidCatalog
            }
        }
    }
    public init(representation: ResourceRepresentation = .exactSingle,
                concreteResources: [ConcreteResourceGrant] = [], watchURIs: [String] = [],
                watchCatalogChanges: Bool = false, maximumCacheTTL: Duration? = nil, dynamicSkills: Bool = false) {
        self.representation = representation; self.concreteResources = concreteResources
        self.watchURIs = watchURIs; self.watchCatalogChanges = watchCatalogChanges
        self.maximumCacheTTL = maximumCacheTTL; self.dynamicSkills = dynamicSkills
    }
}

/// Host chooses what to expose from an already-authorized, dedicated Client.
/// All exposure is opt-in. Tool visibility never implies permission to invoke.
public struct SDKProjectionPolicy: Sendable {
    public let resources: Bool, tools: Bool, skills: Bool
    public let allowedTools: Set<Data>
    public let maximumPages: Int
    public let resourceOptions: SDKResourceOptions
    public init(resources: Bool = false, tools: Bool = false, skills: Bool = false,
                allowedTools: Set<Data> = [], maximumPages: Int = 128, resourceOptions: SDKResourceOptions = .init()) {
        self.resources = resources; self.tools = tools; self.skills = skills
        self.allowedTools = allowedTools; self.maximumPages = maximumPages; self.resourceOptions = resourceOptions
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
    private let dynamicFiles: [Data: DynamicSkillReadAuthority]
    private let maximumCacheTTL: Duration?
    private let allowedTools: Set<Data>
    private let limits: FilesystemLimits
    private let representation: ResourceRepresentation
    private let watchPlan: ResourceWatchPlan?
    private let watch: ResourceWatch?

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
        let options = policy.resourceOptions
        try options.validate()
        guard (policy.resources || options.resourceDefaults) && (policy.skills || !options.dynamicSkills) else { throw FilesystemError.denied }
        guard options.concreteResources.count <= min(256, limits.catalogEntries),
              options.watchURIs.count <= 256 else { throw FilesystemError.limitExceeded }
        var grantKeys = Set<Data>()
        for grant in options.concreteResources {
            guard grantKeys.insert(Data(grant.uri.utf8)).inserted else { throw FilesystemError.duplicateIdentity }
            try budget.charge(grant.template.utf8.count)
            try budget.charge(grant.uri.utf8.count)
            for (name, value) in grant.arguments { try budget.charge(name.utf8.count); try budget.charge(value.utf8.count) }
        }
        for uri in options.watchURIs { try budget.charge(uri.utf8.count) }
        // The SDK validates wire responses and its configured JSON limits.
        let server = try await client.discover()
        guard options.resourceDefaults || server.capabilities["resources"] != nil else { throw FilesystemError.denied }
        if options.dynamicSkills {
            guard server.capabilities["resources"] != nil, server.extensionSettings(SkillsClient.extensionIdentifier)?.objectValue?["directoryRead"]?.booleanValue == true else { throw FilesystemError.denied }
        }
        var items: [CatalogItem] = []
        var resources: Set<Data> = [], tools: Set<Data> = []
        var skillFiles: [Data: SkillEntry] = [:]
        var dynamicFiles: [Data: DynamicSkillReadAuthority] = [:]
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
                    if ResourceFidelity.isSkillURI(resource.uri) { continue }
                    resources.insert(Data(resource.uri.utf8))
                    try budget.charge(resource.name.utf8.count)
                    try budget.charge(resource.description?.utf8.count ?? 0)
                    items.append(.init(kind: .resource, key: resource.uri, displayName: resource.name, summary: resource.description))
                }
                cursor = try budget.continuation(page.nextCursor)
            } while cursor != nil
        }

        // Only explicitly bound concrete URIs become files. Advertised
        // templates remain metadata, never open-ended remote read authority.
        if !options.concreteResources.isEmpty {
            guard server.capabilities["resources"] != nil else { throw FilesystemError.denied }
            let requested = Set(options.concreteResources.map { Data($0.template.utf8) })
            var templates: [Data: ResourceTemplate] = [:]
            budget.beginListing()
            var cursor: String?
            repeat {
                try budget.beginPage()
                let page = try await client.listResourceTemplates(cursor: cursor)
                for template in page.items {
                    let bytes = try WireCodec.write(template.raw, limits: codecLimits).result
                    try budget.admitTemplate(template.uriTemplate, metadataBytes: bytes.count)
                    let key = Data(template.uriTemplate.utf8)
                    if requested.contains(key) { templates[key] = template }
                }
                cursor = try budget.continuation(page.nextCursor)
            } while cursor != nil
            guard Set(templates.keys) == requested else { throw ResourceFidelityError.unadmittedURI }
            for grant in options.concreteResources {
                guard let template = templates[Data(grant.template.utf8)],
                      !resources.contains(Data(grant.uri.utf8)) else { throw FilesystemError.duplicateIdentity }
                try budget.admit(.resource, key: grant.uri)
                try budget.charge(template.name.utf8.count)
                try budget.charge(template.description?.utf8.count ?? 0)
                resources.insert(Data(grant.uri.utf8))
                items.append(.init(kind: .resource, key: grant.uri, displayName: template.name, summary: template.description))
            }
        }
        let watchPlan: ResourceWatchPlan?
        if options.watchesResources {
            guard let capabilities = server.capabilities["resources"]?.objectValue,
                  options.watchURIs.isEmpty || capabilities["subscribe"]?.booleanValue == true,
                  !options.watchCatalogChanges || capabilities["listChanged"]?.booleanValue == true else {
                throw FilesystemError.denied
            }
            watchPlan = try ResourceWatchPlan(uris: options.watchURIs,
                catalogChanges: options.watchCatalogChanges, allowed: resources)
        } else { watchPlan = nil }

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
            var dynamicEntries: [Data: SkillEntry] = [:]
            budget.beginListing()
            var cursor: String?
            repeat {
                try budget.beginPage()
                let page = try await skills.list(cursor: cursor, includeDynamic: options.dynamicSkills)
                for entry in page.items {
                    // Retain the validated original entry; charge every manifest and claim.
                    try budget.charge(try WireCodec.write(entry.raw, limits: codecLimits).result.count)
                    if entry.isDynamic {
                        let key = Data(entry.uri.utf8)
                        guard options.dynamicSkills, dynamicEntries[key] == nil else { throw SDKProjectionError.invalidSkillManifest }
                        dynamicEntries[key] = entry; continue
                    }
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
            let origin = UUID()
            let fixedKeys = Set(skillFiles.keys)
            var registry = DynamicSkillRegistry(origin: origin, fixedKeys: fixedKeys)
            for entry in dynamicEntries.values.sorted(by: { $0.uri.utf8.lexicographicallyPrecedes($1.uri.utf8) }) {
                // SDK reader proves origin and exact observed membership; the
                // portable registry owns cross-skill collision and mount budget.
                var tree = try DynamicSkillDirectory(root: entry.uri, origin: origin, fixedKeys: fixedKeys,
                    maximumPages: min(128, policy.maximumPages), maximumBytes: min(4_194_304, limits.catalogBytes))
                let reader = try await skills.openDynamicDirectory(entry, maximumPages: min(128, policy.maximumPages),
                    maximumBytes: min(4_194_304, limits.catalogBytes))
                while let page = try await reader.nextPage() {
                    try budget.charge(try WireCodec.write(page.raw, limits: codecLimits).result.count)
                    try tree.admit(directory: page.directory, cursor: page.cursor,
                        children: page.children.map { .init(uri: $0.uri, mimeType: $0.mimeType) }, nextCursor: page.nextCursor)
                }
                let permission = try await reader.finish()
                try registry.register(tree, budget: &budget)
                for uri in try tree.finish() {
                    guard permission.permits(uri) else { throw SDKProjectionError.invalidSkillManifest }
                    let key = Data(uri.utf8), root = uri.utf8.elementsEqual(entry.uri.utf8)
                    let name = root ? entry.name : nil, summary = root ? entry.description : nil
                    try budget.charge(name?.utf8.count ?? 0); try budget.charge(summary?.utf8.count ?? 0)
                    dynamicFiles[key] = permission
                    items.append(.init(kind: .skill, key: uri, displayName: name, summary: summary))
                }
            }
        }
        try Task.checkCancellation()
        let backend = Self(client: client, resourceKeys: resources, skillFiles: skillFiles, dynamicFiles: dynamicFiles, maximumCacheTTL: options.maximumCacheTTL,
                           allowedTools: tools, limits: limits, representation: options.representation,
                           watchPlan: watchPlan, watch: watchPlan.map { ResourceWatch(plan: $0, representation: options.representation) })
        return Mount(name: name, backend: backend, items: items, allowedTools: tools)
    }

    public func readResource(uri: String) async throws -> Data {
        try await resourceSnapshot(uri).bytes
    }

    public func readSnapshot(uri: String, kind: CatalogItem.Kind) async throws -> ResourceSnapshot {
        switch kind {
        case .resource: return try await resourceSnapshot(uri)
        case .skill: return ResourceSnapshot(bytes: try await readSkill(uri: uri))
        case .tool: throw FilesystemError.notTool
        }
    }

    private func resourceSnapshot(_ uri: String) async throws -> ResourceSnapshot {
        guard resourceKeys.contains(Data(uri.utf8)) else { throw FilesystemError.denied }
        try Task.checkCancellation()
        let eligibleAtStart: Bool
        if maximumCacheTTL != nil, let watch { eligibleAtStart = await watch.permitsCache(uri: uri) }
        else { eligibleAtStart = false }
        let result = try await client.readResourceResult(uri)
        let received = ContinuousClock.now
        let contents = result.contents
        try Task.checkCancellation()
        if representation == .exactSingle && contents.count != 1 { throw SDKProjectionError.ambiguousResourceContents }
        guard contents.count <= 256 else { throw FilesystemError.limitExceeded }
        let parts = contents.map { content -> ResourceContentPart in
            switch content {
            case .text(let uri, let mime, let text): return .init(uri: uri, mimeType: mime, payload: .text(text))
            case .blob(let uri, let mime, let data): return .init(uri: uri, mimeType: mime, payload: .blob(data))
            }
        }
        do {
            try ResourceFidelity.admit(requested: uri, allowed: resourceKeys, parts: parts,
                representation: representation, maximumBytes: limits.fileBytes)
        } catch ResourceFidelityError.ambiguousContents { throw SDKProjectionError.ambiguousResourceContents }
        if representation == .exactSingle {
            var deadline: ContinuousClock.Instant?
            if eligibleAtStart, let maximumCacheTTL, let watch {
                // Preserve exact wire integer in the envelope. Conversion for
                // local policy is bounded; an unrepresentable hint is uncached.
                let ttl: Duration?
                do { let ms = try result.ttlMs.integer(as: Int64.self); ttl = ms > 0 ? .milliseconds(min(ms, 30_000)) : nil }
                catch { ttl = nil }
                if let lifetime = await watch.lifetime(uri: uri, validatedTTL: ttl, maximumTTL: maximumCacheTTL) {
                    deadline = received.advanced(by: lifetime)
                }
            }
            try Task.checkCancellation()
            return ResourceSnapshot(bytes: parts[0].payload.bytes, cacheDeadline: deadline)
        }
        if representation == .validatedEnvelope {
            let encoded = try WireCodec.write(result.raw, limits: client.configuration.limits).result
            guard encoded.count <= limits.fileBytes else { throw FilesystemError.limitExceeded }
            try Task.checkCancellation()
            return ResourceSnapshot(bytes: encoded)
        }
        // Preserve the explicitly selected R0 decoded-parts document format.
        let entries = try parts.map { part -> JSON in
            try Task.checkCancellation()
            var fields: [JSONMember] = [.init("uri", value: .string(part.uri))]
            if let mime = part.mimeType { fields.append(.init("mimeType", value: .string(mime))) }
            switch part.payload {
            case .text(let text): fields.append(.init("text", value: .string(text)))
            case .blob(let bytes): fields.append(.init("blob", value: .string(bytes.base64EncodedString())))
            }
            return .object(try JSONObject(members: fields))
        }
        let document = JSON.object(try JSONObject(members: [
            .init("format", value: .string("mcpfs.resource-contents.v1")),
            .init("requestedURI", value: .string(uri)), .init("contents", value: .array(entries))]))
        let encoded = try WireCodec.write(document, limits: client.configuration.limits).result
        guard encoded.count <= limits.fileBytes else { throw FilesystemError.limitExceeded }
        try Task.checkCancellation()
        return ResourceSnapshot(bytes: encoded)
    }

    /// One supervised subscription on the same dedicated Client. The caller
    /// owns cancellation, invalidation and retirement on *any* termination.
    /// Cache admission additionally requires explicit TTL policy and prior full acknowledgement.
    public func monitorResourceChanges(onAcknowledged: @escaping @Sendable () async throws -> Void = {},
                                       onChange: @escaping @Sendable (ResourceChange) async throws -> Void) async throws {
        guard let watchPlan, let watch else { throw FilesystemError.denied }
        try await watch.claim()
        do {
            try await client.listen(.init(resourcesListChanged: watchPlan.catalogChanges,
                                          resourceSubscriptions: watchPlan.uris)) { event in
                switch event {
                case .acknowledged(let raw):
                    guard let filter = raw.objectValue else { throw ResourceFidelityError.watchMismatch }
                    var uris: [String] = []
                    if let values = filter["resourceSubscriptions"] {
                        guard let list = values.arrayValue, list.count <= 256 else { throw ResourceFidelityError.watchMismatch }
                        for value in list {
                            guard let uri = value.stringValue else { throw ResourceFidelityError.watchMismatch }
                            uris.append(uri)
                        }
                    }
                    try await watch.acknowledge(uris: uris, catalogChanges: filter["resourcesListChanged"]?.booleanValue == true)
                    try await onAcknowledged()
                case .resourceUpdated(let uri):
                    let change = try await watch.updated(uri)
                    try await onChange(change)
                case .resourcesChanged:
                    let change = try await watch.catalogChanged()
                    try await onChange(change)
                    // Frozen catalog: terminate this generation rather than
                    // refresh in place or pretend a remote atomic snapshot.
                    throw ResourceFidelityError.watchEnded
                default: throw ResourceFidelityError.unexpectedEvent
                }
            }
            await watch.end()
            throw ResourceFidelityError.watchEnded
        } catch {
            await watch.end()
            throw error
        }
    }

    public func readSkill(uri: String) async throws -> Data {
        if let dynamic = dynamicFiles[Data(uri.utf8)] {
            return try await SkillsClient(client: client).dynamicFile(uri, of: dynamic, maximumBytes: limits.fileBytes)
        }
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
