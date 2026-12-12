// SPDX-License-Identifier: Apache-2.0
import Foundation

/// Plans merged aliases from already admitted named trees. The caller retains
/// origin authority and charges each alias and structural directory.
struct MergedNamespace {
    struct Origin {
        let label: String
        let entry: Entry
    }
    static let reserved: Set<String> = ["resources", "skills", "tools", "search"]
    static func root(_ label: String) -> String {
        "/" + (reserved.contains(label) ? "~server-" + label : label)
    }

    static func project(labels: [String], children: [String: [Entry]], hashing: NamespaceHashing?,
                        emit: (String, Entry?) throws -> Void) throws {
        func name(_ entry: Entry) -> String { String(entry.path.split(separator: "/").last!) }
        for namespace in ["resources", "skills", "tools"] {
            let origins = labels.compactMap { label -> Origin? in
                let path = root(label) + "/" + namespace
                guard children[path] != nil else { return nil }
                return Origin(label: label, entry: Entry(path: path, kind: .directory, remoteKey: nil))
            }
            guard !origins.isEmpty else { continue }
            let rootPath = "/" + namespace
            try emit(rootPath, nil)
            var pending: [(String, [Origin])] = [(rootPath, origins)]
            while let (parent, parents) = pending.popLast() {
                try Task.checkCancellation()
                var groups: [String: [Origin]] = [:]
                for origin in parents {
                    for entry in children[origin.entry.path] ?? [] {
                        groups[name(entry), default: []].append(.init(label: origin.label, entry: entry))
                    }
                }
                func add(_ basename: String, _ candidates: [Origin]) throws {
                    let path = parent + "/" + basename
                    guard basename.utf8.count <= 255, path.utf8.count <= 3000 else { throw FilesystemError.limitExceeded }
                    if candidates[0].entry.kind == .directory {
                        try emit(path, nil)
                        pending.append((path, candidates))
                    } else {
                        guard candidates.count == 1 else { throw FilesystemError.duplicateIdentity }
                        try emit(path, candidates[0].entry)
                    }
                }
                for basename in groups.keys.sorted() {
                    try Task.checkCancellation()
                    let candidates = groups[basename]!.sorted { $0.label < $1.label }
                    let conflict = candidates.count > 1 && candidates.contains { origin in
                        origin.entry.kind != .directory || (namespace == "skills" &&
                            (children[origin.entry.path] ?? []).contains { name($0) == "SKILL.md" })
                    }
                    if conflict {
                        for origin in candidates { try add(NamespaceProjection.boundedName(origin.label + ":" + basename, hashing: hashing), [origin]) }
                    } else { try add(basename, candidates) }
                }
            }
        }
    }
}
