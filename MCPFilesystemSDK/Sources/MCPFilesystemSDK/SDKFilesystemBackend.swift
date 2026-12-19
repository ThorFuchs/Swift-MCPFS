// SPDX-License-Identifier: Apache-2.0
import Foundation
import MCP
import MCPFilesystem

/// Explicit per-server options for resource projection.
///
/// The defaults project each listed resource as one exact file and perform no
/// extra exchanges: no templates, no watch, no cache, no dynamic skills.
public struct SDKResourceOptions: Sendable {
    /// How a resource read becomes file bytes.
    public let representation: ResourceRepresentation
    /// Concrete URIs of advertised templates that become files. Templates
    /// themselves never grant open-ended read authority.
    public let concreteResources: [ConcreteResourceGrant]
    /// Resource URIs to watch for `notifications/resources/updated`.
    public let watchURIs: [String]
    /// Whether to watch `notifications/resources/list_changed`.
    public let watchCatalogChanges: Bool
    /// Upper bound for caching a watched resource, at most 30 seconds.
    /// `nil` disables caching.
    public let maximumCacheTTL: Duration?
    /// Whether skills with `resources: "dynamic"` are projected. Their
    /// contents are not digest-verified.
    public let dynamicSkills: Bool

    /// Whether any watch is configured.
    public var watchesResources: Bool { watchCatalogChanges || !watchURIs.isEmpty }
    /// Whether all resource options are at their defaults.
    public var resourceDefaults: Bool {
        representation == .exactSingle && concreteResources.isEmpty && !watchesResources && maximumCacheTTL == nil
    }
    /// Whether all options are at their defaults.
    public var isDefault: Bool { resourceDefaults && !dynamicSkills }

    /// Checks that the cache bound is only used with a watched, exact projection.
    ///
    /// - Throws: ``FilesystemError/invalidCatalog`` for an invalid combination.
    public func validate() throws {
        if let maximumCacheTTL {
            guard maximumCacheTTL > .zero, maximumCacheTTL <= .seconds(30), representation == .exactSingle,
                  !watchURIs.isEmpty else {
                throw FilesystemError.invalidCatalog
            }
        }
    }

    /// Creates resource options. See the properties for each parameter.
    public init(representation: ResourceRepresentation = .exactSingle,
                concreteResources: [ConcreteResourceGrant] = [], watchURIs: [String] = [],
                watchCatalogChanges: Bool = false, maximumCacheTTL: Duration? = nil, dynamicSkills: Bool = false) {
        self.representation = representation; self.concreteResources = concreteResources
        self.watchURIs = watchURIs; self.watchCatalogChanges = watchCatalogChanges
        self.maximumCacheTTL = maximumCacheTTL; self.dynamicSkills = dynamicSkills
    }
}

/// What a host exposes from one dedicated, already connected ``MCP/Client``.
///
/// All exposure is opt-in. A visible tool is never permission to call it:
/// only names in ``allowedTools`` can be invoked.
public struct SDKProjectionPolicy: Sendable {
    /// Whether resources are listed.
    public let resources: Bool
    /// Whether tools are listed.
    public let tools: Bool
    /// Whether skills are listed.
    public let skills: Bool
    /// Exact UTF-8 tool names that may be invoked.
    public let allowedTools: Set<Data>
    /// Maximum number of pages per listing during discovery.
    public let maximumPages: Int
    /// Resource projection options.
    public let resourceOptions: SDKResourceOptions

    /// Creates a projection policy. See the properties for each parameter.
    public init(resources: Bool = false, tools: Bool = false, skills: Bool = false,
                allowedTools: Set<Data> = [], maximumPages: Int = 128, resourceOptions: SDKResourceOptions = .init()) {
        self.resources = resources; self.tools = tools; self.skills = skills
        self.allowedTools = allowedTools; self.maximumPages = maximumPages; self.resourceOptions = resourceOptions
    }
}

/// Errors of the SDK projection that the filesystem core does not define.
public enum SDKProjectionError: Error, Equatable, Sendable {
    /// A resource read returned more or fewer contents than the representation allows.
    case ambiguousResourceContents
    /// Tool arguments were not a JSON object.
    case invalidArguments
    /// A tool result could not be projected.
    case invalidToolResult
    /// A skill entry, manifest or dynamic directory failed verification.
    case invalidSkillManifest
    /// The server answered a tool call with something other than an inline
    /// result (`"task"` or `"inputRequired"`). The call already happened:
    /// never treat this as a rollback, and never retry automatically.
    case nonCompleteToolResult(String)
    /// The client is not connected.
    case notConnected
}

/// Permission to read the files of one dynamic skill, exactly as observed
/// during discovery.
public struct DynamicSkillReadAuthority: Sendable {
    /// The skill entry as listed by the server.
    public let skill: Skill
    let keys: Set<Data>
    /// Whether `uri` was observed in the skill's directory tree.
    public func permits(_ uri: String) -> Bool { keys.contains(Data(uri.utf8)) }
}

/// A frozen projection of one ``MCP/Client``'s catalog as an MCPFS backend.
///
/// The host owns the client's transport, lifetime and authorization. Do not
/// share the client with another mount, and do not refresh its catalog
/// independently: the projection does not change after discovery.
public struct SDKFilesystemBackend: FilesystemBackend {
    private let client: Client
    private let resourceKeys: Set<Data>
    private let skillFiles: [Data: Skill]
    private let dynamicFiles: [Data: DynamicSkillReadAuthority]
    private let maximumCacheTTL: Duration?
    private let allowedTools: Set<Data>
    private let limits: FilesystemLimits
    private let representation: ResourceRepresentation
    private let watchPlan: ResourceWatchPlan?
    private let watch: ResourceWatch?

    /// Lists the selected catalogs of `client` and returns a ``MCPFilesystem/Mount``.
    ///
    /// The mount is published only after every selected listing finished.
    /// Discovery reads no resource, calls no tool and fetches no skill file,
    /// except the directory listings of dynamic skills when
    /// ``SDKResourceOptions/dynamicSkills`` is set.
    ///
    /// - Parameters:
    ///   - name: The mount name: 1 to 64 bytes of `a-z`, `0-9`, `-` and `_`.
    ///   - client: A connected client, dedicated to this mount.
    ///   - policy: What to expose.
    ///   - limits: Catalog, file and call bounds.
    /// - Throws: ``MCPFilesystem/FilesystemError`` for denied or oversized
    ///   catalogs, ``SDKProjectionError`` for invalid skills, or any client error.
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
        guard (policy.resources || options.resourceDefaults) && (policy.skills || !options.dynamicSkills) else {
            throw FilesystemError.denied
        }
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

        guard let connection = await client.connectionInfo else { throw SDKProjectionError.notConnected }
        let capabilities = connection.capabilities
        guard options.resourceDefaults || capabilities.resources != nil else { throw FilesystemError.denied }
        if options.dynamicSkills {
            guard capabilities.resources != nil, capabilities.skills?.directoryRead == true else {
                throw FilesystemError.denied
            }
        }
        var items: [CatalogItem] = []
        var resources: Set<Data> = [], tools: Set<Data> = []
        var skillFiles: [Data: Skill] = [:]
        var dynamicFiles: [Data: DynamicSkillReadAuthority] = [:]

        if policy.resources && capabilities.resources != nil {
            budget.beginListing()
            var cursor: String?
            repeat {
                try budget.beginPage()
                let page = try await client.listResources(cursor: cursor)
                for resource in page.resources {
                    try budget.admit(.resource, key: resource.uri)
                    // Skill bytes go through the verified skill path only.
                    if ResourceFidelity.isSkillURI(resource.uri) { continue }
                    resources.insert(Data(resource.uri.utf8))
                    try budget.charge(resource.name.utf8.count)
                    try budget.charge(resource.description?.utf8.count ?? 0)
                    items.append(.init(kind: .resource, key: resource.uri, displayName: resource.name,
                                       summary: resource.description))
                }
                cursor = try budget.continuation(page.nextCursor)
            } while cursor != nil
        }

        // Only explicitly bound concrete URIs become files. Advertised
        // templates stay metadata, never open-ended remote read authority.
        if !options.concreteResources.isEmpty {
            guard capabilities.resources != nil else { throw FilesystemError.denied }
            let requested = Set(options.concreteResources.map { Data($0.template.utf8) })
            var templates: [Data: Resource.Template] = [:]
            budget.beginListing()
            var cursor: String?
            repeat {
                try budget.beginPage()
                let page = try await client.listResourceTemplates(cursor: cursor)
                for template in page.templates {
                    let bytes = try SDKJSON.encode(template)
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
                items.append(.init(kind: .resource, key: grant.uri, displayName: template.name,
                                   summary: template.description))
            }
        }
        let watchPlan: ResourceWatchPlan?
        if options.watchesResources {
            guard let resourceCapabilities = capabilities.resources,
                  options.watchURIs.isEmpty || resourceCapabilities.subscribe,
                  !options.watchCatalogChanges || resourceCapabilities.listChanged else {
                throw FilesystemError.denied
            }
            watchPlan = try ResourceWatchPlan(uris: options.watchURIs,
                catalogChanges: options.watchCatalogChanges, allowed: resources)
        } else { watchPlan = nil }

        if policy.tools && capabilities.tools != nil {
            budget.beginListing()
            var cursor: String?
            repeat {
                try budget.beginPage()
                let page = try await client.listTools(cursor: cursor)
                for tool in page.tools {
                    let metadata = try SDKJSON.encode(tool)
                    guard metadata.count <= limits.fileBytes else { throw FilesystemError.limitExceeded }
                    try budget.admit(.tool, key: tool.name, metadataBytes: metadata.count)
                    let key = Data(tool.name.utf8)
                    if policy.allowedTools.contains(key) { tools.insert(key) }
                    try budget.charge(tool.name.utf8.count)
                    try budget.charge(tool.description?.utf8.count ?? 0)
                    items.append(.init(kind: .tool, key: tool.name, metadata: metadata, displayName: tool.name,
                                       summary: tool.description))
                }
                cursor = try budget.continuation(page.nextCursor)
            } while cursor != nil
        }

        if policy.skills && capabilities.skills != nil {
            var authority = FixedSkillAuthority()
            var entries: [Data: Skill] = [:]
            var dynamicEntries: [Data: Skill] = [:]
            budget.beginListing()
            var cursor: String?
            repeat {
                try budget.beginPage()
                let page = try await client.listSkills(cursor: cursor)
                for skill in page.skills {
                    try budget.charge(try SDKJSON.encode(skill).count)
                    switch skill.resources {
                    case .dynamic:
                        // Dynamic skills are skipped unless the host opted in.
                        guard options.dynamicSkills else { continue }
                        let key = Data(skill.uri.utf8)
                        guard dynamicEntries[key] == nil else { throw SDKProjectionError.invalidSkillManifest }
                        dynamicEntries[key] = skill
                    case .manifest(let manifest):
                        let files = manifest.map { FixedSkillFile(uri: $0.uri, digest: $0.digest, size: $0.size) }
                        try authority.register(root: skill.uri, files: files, maximumFileBytes: limits.fileBytes,
                                               budget: &budget)
                        entries[Data(skill.uri.utf8)] = skill
                    case .unknown:
                        throw SDKProjectionError.invalidSkillManifest
                    }
                }
                cursor = try budget.continuation(page.nextCursor)
            } while cursor != nil
            try authority.validateNestedCompleteness()
            // Only unique, consistently declared files become items. A nested
            // SKILL.md is verified against its own declaring root.
            for selection in authority.selections.values.sorted(by: {
                $0.file.uri.utf8.lexicographicallyPrecedes($1.file.uri.utf8)
            }) {
                try Task.checkCancellation()
                guard let skill = entries[Data(selection.root.utf8)] else { throw SDKProjectionError.invalidSkillManifest }
                let uri = selection.file.uri
                let root = uri.utf8.elementsEqual(skill.uri.utf8)
                let name = root ? skill.name : nil, summary = root ? skill.description : nil
                try budget.charge(name?.utf8.count ?? 0)
                try budget.charge(summary?.utf8.count ?? 0)
                skillFiles[Data(uri.utf8)] = skill
                items.append(.init(kind: .skill, key: uri, displayName: name, summary: summary))
            }
            let origin = UUID()
            let fixedKeys = Set(skillFiles.keys)
            var registry = DynamicSkillRegistry(origin: origin, fixedKeys: fixedKeys)
            for skill in dynamicEntries.values.sorted(by: { $0.uri.utf8.lexicographicallyPrecedes($1.uri.utf8) }) {
                let pages = min(128, policy.maximumPages), bytes = min(4_194_304, limits.catalogBytes)
                // The reader proves containment and exact observed membership;
                // the core registry owns cross-skill collisions and the mount budget.
                var tree = try DynamicSkillDirectory(root: skill.uri, origin: origin, fixedKeys: fixedKeys,
                    maximumPages: pages, maximumBytes: bytes)
                let reader = try DynamicSkillDirectoryReader(client: client, skill: skill, maximumPages: pages,
                    maximumBytes: bytes)
                while let page = try await reader.nextPage() {
                    try budget.charge(page.encodedBytes)
                    try tree.admit(directory: page.directory, cursor: page.cursor,
                        children: page.children, nextCursor: page.nextCursor)
                }
                let permission = try await reader.finish()
                try registry.register(tree, budget: &budget)
                for uri in try tree.finish() {
                    guard permission.permits(uri) else { throw SDKProjectionError.invalidSkillManifest }
                    let key = Data(uri.utf8), root = uri.utf8.elementsEqual(skill.uri.utf8)
                    let name = root ? skill.name : nil, summary = root ? skill.description : nil
                    try budget.charge(name?.utf8.count ?? 0); try budget.charge(summary?.utf8.count ?? 0)
                    dynamicFiles[key] = permission
                    items.append(.init(kind: .skill, key: uri, displayName: name, summary: summary))
                }
            }
        }
        try Task.checkCancellation()
        let backend = Self(client: client, resourceKeys: resources, skillFiles: skillFiles, dynamicFiles: dynamicFiles,
                           maximumCacheTTL: options.maximumCacheTTL, allowedTools: tools, limits: limits,
                           representation: options.representation, watchPlan: watchPlan,
                           watch: watchPlan.map { ResourceWatch(plan: $0, representation: options.representation) })
        return Mount(name: name, backend: backend, items: items, allowedTools: tools)
    }

    /// Reads a projected resource and returns its file bytes.
    public func readResource(uri: String) async throws -> Data {
        try await resourceSnapshot(uri).bytes
    }

    /// Reads a projected resource or skill file as a snapshot.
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
        let result = try await client.readResource(uri: uri)
        let received = ContinuousClock.now
        let contents = result.contents
        try Task.checkCancellation()
        if representation == .exactSingle && contents.count != 1 { throw SDKProjectionError.ambiguousResourceContents }
        guard contents.count <= 256 else { throw FilesystemError.limitExceeded }
        let parts = contents.map { content -> ResourceContentPart in
            switch content.body {
            case .text(let text): return .init(uri: content.uri, mimeType: content.mimeType, payload: .text(text))
            case .blob(let data): return .init(uri: content.uri, mimeType: content.mimeType, payload: .blob(data))
            }
        }
        do {
            try ResourceFidelity.admit(requested: uri, allowed: resourceKeys, parts: parts,
                representation: representation, maximumBytes: limits.fileBytes)
        } catch ResourceFidelityError.ambiguousContents { throw SDKProjectionError.ambiguousResourceContents }
        switch representation {
        case .exactSingle:
            var deadline: ContinuousClock.Instant?
            if eligibleAtStart, let maximumCacheTTL, let watch {
                let ttl = result.timeToLive.flatMap { $0 > .zero ? min($0, .seconds(30)) : nil }
                if let lifetime = await watch.lifetime(uri: uri, validatedTTL: ttl, maximumTTL: maximumCacheTTL) {
                    deadline = received.advanced(by: lifetime)
                }
            }
            try Task.checkCancellation()
            return ResourceSnapshot(bytes: parts[0].payload.bytes, cacheDeadline: deadline)
        case .validatedEnvelope:
            let encoded = try SDKJSON.encode(result)
            guard encoded.count <= limits.fileBytes else { throw FilesystemError.limitExceeded }
            try Task.checkCancellation()
            return ResourceSnapshot(bytes: encoded)
        case .orderedContents:
            let encoded = try SDKJSON.decodedPartsDocument(requestedURI: uri, parts: parts)
            guard encoded.count <= limits.fileBytes else { throw FilesystemError.limitExceeded }
            try Task.checkCancellation()
            return ResourceSnapshot(bytes: encoded)
        }
    }

    /// Runs one supervised resource watch on the mount's client.
    ///
    /// At protocol 2026-07-28 this opens a `subscriptions/listen` stream; at
    /// handshake revisions it sends `resources/subscribe` for each watched
    /// URI. `onAcknowledged` runs once the server honored the whole filter.
    /// A catalog change ends the watch, because the catalog is frozen.
    ///
    /// The caller owns cancellation, invalidation and retirement on any
    /// termination. Caching additionally needs an explicit TTL bound and a
    /// prior full acknowledgement.
    ///
    /// - Throws: ``MCPFilesystem/ResourceFidelityError/watchEnded`` when the
    ///   stream ends, or the error that ended it.
    public func monitorResourceChanges(onAcknowledged: @escaping @Sendable () async throws -> Void = {},
                                       onChange: @escaping @Sendable (ResourceChange) async throws -> Void) async throws {
        guard let watchPlan, let watch else { throw FilesystemError.denied }
        try await watch.claim()
        let (events, sink) = AsyncStream<WatchEvent>.makeStream(bufferingPolicy: .bufferingNewest(1024))
        let updated = await client.addNotificationHandler(for: ResourceUpdatedNotification.self) { message in
            sink.yield(.updated(message.params.uri))
        }
        let listChanged = await client.addNotificationHandler(for: ResourceListChangedNotification.self) { _ in
            sink.yield(.catalogChanged)
        }
        var subscription: Client.Subscription?
        var finished: Task<Void, Never>?
        do {
            guard let connection = await client.connectionInfo else { throw SDKProjectionError.notConnected }
            if connection.isStateless {
                var filter = SubscriptionFilter()
                filter.resourcesListChanged = watchPlan.catalogChanges
                filter.resourceSubscriptions = watchPlan.uris.isEmpty ? nil : watchPlan.uris
                let opened = try await client.listen(for: filter)
                subscription = opened
                let honored = opened.notifications
                guard (honored.resourceSubscriptions?.count ?? 0) <= 256 else { throw ResourceFidelityError.watchMismatch }
                try await watch.acknowledge(uris: honored.resourceSubscriptions ?? [],
                                            catalogChanges: honored.resourcesListChanged)
                finished = Task {
                    _ = try? await opened.waitUntilFinished()
                    sink.yield(.streamEnded)
                }
            } else {
                for uri in watchPlan.uris { try await client.subscribeToResource(uri: uri) }
                try await watch.acknowledge(uris: watchPlan.uris, catalogChanges: watchPlan.catalogChanges)
            }
            try await onAcknowledged()
            for await event in events {
                try Task.checkCancellation()
                switch event {
                case .updated(let uri):
                    try await onChange(try await watch.updated(uri))
                case .catalogChanged:
                    try await onChange(try await watch.catalogChanged())
                    // Frozen catalog: end this generation instead of refreshing in place.
                    throw ResourceFidelityError.watchEnded
                case .streamEnded:
                    throw ResourceFidelityError.watchEnded
                }
            }
            try Task.checkCancellation()
            throw ResourceFidelityError.watchEnded
        } catch {
            sink.finish()
            finished?.cancel()
            await subscription?.cancel()
            await updated.remove()
            await listChanged.remove()
            await watch.end()
            throw error
        }
    }

    private enum WatchEvent: Sendable {
        case updated(String)
        case catalogChanged
        case streamEnded
    }

    /// Reads a projected skill file.
    ///
    /// A file of a fixed skill is verified against its manifest digest and
    /// size, after the skill's `SKILL.md` was verified. A file of a dynamic
    /// skill is read only after the root's frontmatter was checked again.
    public func readSkill(uri: String) async throws -> Data {
        if let dynamic = dynamicFiles[Data(uri.utf8)] {
            guard dynamic.permits(uri) else { throw FilesystemError.denied }
            try Task.checkCancellation()
            // Revalidate the root every time: an earlier load is no lasting authority.
            let loaded = try await client.loadSkill(dynamic.skill, options: .init(allowsDynamic: true))
            try Task.checkCancellation()
            let bytes = uri.utf8.elementsEqual(dynamic.skill.uri.utf8) ? Data(loaded.content.utf8)
                : try await loaded.read(uri: uri)
            guard bytes.count <= limits.fileBytes else { throw FilesystemError.limitExceeded }
            return bytes
        }
        guard let skill = skillFiles[Data(uri.utf8)] else { throw FilesystemError.denied }
        try Task.checkCancellation()
        // Verifies the root's digest, size and frontmatter before any file.
        let loaded = try await client.loadSkill(skill)
        try Task.checkCancellation()
        let bytes = uri.utf8.elementsEqual(skill.uri.utf8) ? Data(loaded.content.utf8) : try await loaded.read(uri: uri)
        try Task.checkCancellation()
        guard bytes.count <= limits.fileBytes else { throw FilesystemError.limitExceeded }
        return bytes
    }

    /// Calls an allowed tool with a JSON object of arguments.
    ///
    /// The output bytes are the JSON encoding of the complete result
    /// (sorted keys), and the projection follows the MCPFS reference
    /// selection (see ``SDKToolProjection``).
    ///
    /// - Throws: ``MCPFilesystem/FilesystemError/denied`` for a tool that is
    ///   not allowed, ``SDKProjectionError/invalidArguments`` for arguments
    ///   that are not a JSON object, ``SDKProjectionError/nonCompleteToolResult(_:)``
    ///   when the server started a task, or any client error.
    public func callTool(name: String, arguments: Data) async throws -> ToolOutput {
        guard allowedTools.contains(Data(name.utf8)) else { throw FilesystemError.denied }
        guard arguments.count <= limits.toolBytes else { throw FilesystemError.limitExceeded }
        try Task.checkCancellation()
        let input: [String: Value]
        do { input = try JSONDecoder().decode([String: Value].self, from: arguments) }
        catch { throw SDKProjectionError.invalidArguments }
        let submission = try await client.submitToolCall(name: name, arguments: input)
        guard case .completed(let result) = submission else {
            throw SDKProjectionError.nonCompleteToolResult("task")
        }
        try Task.checkCancellation()
        if result.inputRequirement != nil { throw SDKProjectionError.nonCompleteToolResult("inputRequired") }
        let bytes = try SDKJSON.encode(result)
        guard bytes.count <= limits.toolBytes else { throw FilesystemError.limitExceeded }
        let projection = try SDKToolProjection.select(result, rawBytes: bytes)
        guard projection.bytes.count <= limits.toolBytes else { throw FilesystemError.limitExceeded }
        return .init(bytes: bytes, isError: result.isError, projection: projection)
    }
}
