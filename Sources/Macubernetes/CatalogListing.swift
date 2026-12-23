import Foundation
import Transport

enum CatalogScope {
    static func clusterWide(_ resource: String) -> Bool {
        switch resource {
        case "persistentvolumes", "storageclasses", "clusterroles", "clusterrolebindings",
            "customresourcedefinitions":
            return true
        default:
            return false
        }
    }
}

struct CatalogItem: Decodable, Identifiable, Equatable, Sendable {
    let uid, name, namespace, status, detail, ready: String
    let created: Int64
    let cpuMillis, memoryMiB: Double?
    var id: String { uid.isEmpty ? namespace + "/" + name : uid }

    var age: String {
        guard created > 0 else { return "—" }
        let seconds = max(0, Int64(Date().timeIntervalSince1970) - created)
        if seconds >= 86400 { return "\(seconds / 86400)d" }
        if seconds >= 3600 { return "\(seconds / 3600)h" }
        if seconds >= 60 { return "\(seconds / 60)m" }
        return "\(seconds)s"
    }
}

/// Built on the RPC task. Searching doesn't re-decode JSON or rebuild a search index on Pod updates.
struct CatalogSnapshot: Sendable {
    let items: [CatalogItem]
    let updated = Date()
    let namespaces: Set<String>
    private let terms: [String]

    init(_ items: [CatalogItem]) {
        self.items = items
        namespaces = Set(items.map(\.namespace))
        terms = items.map {
            [$0.name, $0.namespace, $0.status, $0.ready, $0.detail].joined(separator: "\u{0}")
                .lowercased()
        }
    }

    func filter(search: String) -> [CatalogItem] {
        let term = search.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if term.isEmpty { return items }
        return items.enumerated().compactMap { terms[$0.offset].contains(term) ? $0.element : nil }
    }
}

/// Each instance owns separate resource snapshots. Only a complete response
/// can stand in for all namespaces, while it may also be narrowed offline.
struct CatalogListing {
    private(set) var revision: UUID?
    private var snapshots: [String: CatalogSnapshot] = [:]
    private var projection: CatalogSnapshot?
    private(set) var scopes: [String] = [""]
    private(set) var filtered: [CatalogItem] = []
    private(set) var updated: Date?
    private(set) var error = "", stage = ""
    var search = "" { didSet { if oldValue != search { refilter() } } }
    var selected: String?

    var items: [CatalogItem] { projection?.items ?? [] }
    var hasExactSnapshot: Bool { !scopes.isEmpty && scopes.allSatisfy { snapshots[$0] != nil } }
    var namespaces: Set<String> {
        (snapshots[""]?.namespaces ?? []).union(snapshots.keys).subtracting([""])
    }

    mutating func invalidate() {
        revision = UUID()
        snapshots.removeAll()
        error = ""
        stage = ""
        project()
    }

    mutating func selectScopes(_ values: [String], newestFirst: Bool = false) {
        guard values != scopes else { return }
        scopes = values
        error = ""
        stage = ""
        selected = nil
        project(newestFirst: newestFirst)
    }

    mutating func accept(
        _ responses: [(namespace: String, result: Result<CatalogResponse, Error>)],
        newestFirst: Bool = false
    ) {
        error = ""
        stage = ""
        var failures: [(namespace: String, stage: String, message: String)] = []
        for (namespace, result) in responses {
            switch result {
            case .success(let response):
                if response.stage == "auth" {
                    snapshots.removeAll()
                    search = ""
                    selected = nil
                    stage = "auth"
                    error = response.error
                    project(newestFirst: newestFirst)
                    return
                }
                if let snapshot = response.snapshot {
                    // A complete response supersedes previous namespace snapshots.
                    if namespace.isEmpty { snapshots.removeAll() }
                    snapshots[namespace] = snapshot
                } else {
                    if response.stage == "rbac" {
                        // The complete snapshot can no longer serve this namespace.
                        if namespace.isEmpty {
                            snapshots.removeAll()
                            search = ""
                        } else {
                            snapshots[""] = nil
                            snapshots[namespace] = nil
                        }
                    }
                    failures.append((namespace, response.stage, response.error))
                }
            case .failure:
                failures.append((namespace, "rpc", "读取列表失败，请稍后刷新。"))
            }
        }
        // Keep active scopes and a few recent inactive scopes for offline navigation.
        let inactive = snapshots.filter { !$0.key.isEmpty && !scopes.contains($0.key) }
            .sorted { $0.value.updated > $1.value.updated }
        for entry in inactive.dropFirst(3) { snapshots[entry.key] = nil }
        if !failures.isEmpty {
            stage = failures.contains { $0.stage == "rbac" } ? "rbac" : failures[0].stage
            error =
                scopes.count > 1
                ? failures.map { "\($0.namespace) · \($0.message.isEmpty ? "无法读取" : $0.message)" }.joined(
                    separator: "；")
                : failures[0].message
        }
        project(newestFirst: newestFirst)
    }

    private mutating func project(newestFirst: Bool = false) {
        let complete = snapshots[""]
        if scopes == [""] {
            projection = complete
            updated = complete?.updated
        } else {
            let scoped = scopes.compactMap { snapshots[$0] }
            let missing = Set(scopes.filter { snapshots[$0] == nil })
            let fallback = missing.isEmpty ? nil : complete
            let rows = scoped.flatMap(\.items) + (fallback?.items.filter { missing.contains($0.namespace) } ?? [])
            var timestamps = scoped.map(\.updated)
            if let date = fallback?.updated { timestamps.append(date) }
            if Set(rows.map(\.id)).count != rows.count
                || Set(rows.map({ $0.namespace + "/" + $0.name })).count != rows.count
            {
                // Refuse ambiguous identities across independent namespace responses.
                snapshots.removeAll()
                projection = nil
                updated = nil
                stage = "api"
                error = "资源列表包含重复身份，请刷新。"
            } else {
                updated = timestamps.min()
                projection =
                    updated == nil
                    ? nil
                    : CatalogSnapshot(
                        rows.sorted {
                            if newestFirst && $0.created != $1.created { return $0.created > $1.created }
                            if $0.name != $1.name { return $0.name < $1.name }
                            return $0.namespace < $1.namespace
                        })
            }
        }
        refilter()
    }

    private mutating func refilter() {
        filtered = projection?.filter(search: search) ?? []
        if let selected, !filtered.contains(where: { $0.id == selected }) { self.selected = nil }
    }
}

struct CatalogResponse: Sendable {
    let snapshot: CatalogSnapshot?
    let error: String
    let stage: String

    private struct Reply: Decodable {
        let items: [CatalogItem]?
        let error: String
        let stage: String
    }

    static func fetch(_ rpc: EngineRPC, profile: Profile, resource: String, namespace: String)
        async throws -> Self
    {
        try Task.checkCancellation()
        let body = try await profile.scopedPayload(["resource": resource, "namespace": namespace])
        let raw = try await rpc.call("catalog", body, timeout: 12)
        try Task.checkCancellation()
        let reply = try JSONDecoder().decode(Reply.self, from: Data(raw.utf8))
        guard reply.error.isEmpty, reply.stage != "auth", reply.stage != "rbac" else {
            return Self(snapshot: nil, error: reply.error, stage: reply.stage)
        }
        let cluster = CatalogScope.clusterWide(resource)
        // A fixed namespace still permits CRD definition discovery. The
        // namespace restriction applies when listing the custom instances.
        let scope = cluster ? "" : (profile.namespace.isEmpty ? namespace : profile.namespace)
        guard let rows = reply.items,
            rows.allSatisfy({
                !$0.uid.isEmpty && !$0.name.isEmpty && $0.namespace.isEmpty == cluster
                    && (scope.isEmpty || $0.namespace == scope)
            }),
            Set(rows.map(\.id)).count == rows.count
        else { throw Failure("资源列表无效。") }
        try Task.checkCancellation()
        return Self(snapshot: CatalogSnapshot(rows), error: "", stage: reply.stage)
    }
}
