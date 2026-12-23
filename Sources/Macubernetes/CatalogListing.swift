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

    func filter(namespace: String, search: String) -> [CatalogItem] {
        let term = search.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if namespace.isEmpty && term.isEmpty { return items }
        var result: [CatalogItem] = []
        for (i, item) in items.enumerated() {
            if !namespace.isEmpty && item.namespace != namespace { continue }
            if term.isEmpty || terms[i].contains(term) { result.append(item) }
        }
        return result
    }
}

/// Each Session owns a separate listing per route. A complete list can be
/// narrowed offline, but a namespace-only response cannot stand in for it.
struct CatalogListing {
    private(set) var revision: UUID?
    mutating func invalidate() {
        revision = UUID()
        snapshots.removeAll()
        updateItems()
    }
    private var snapshots: [String: CatalogSnapshot] = [:]
    private(set) var namespace = ""
    private(set) var items: [CatalogItem] = []
    private(set) var filtered: [CatalogItem] = []
    private(set) var updated: Date?
    private(set) var error = "", stage = ""
    var search = "" { didSet { if oldValue != search { refilter() } } }
    var selected: String?

    var namespaces: Set<String> {
        snapshots[""]?.namespaces.union(snapshots.keys) ?? Set(snapshots.keys)
    }

    private var snapshot: CatalogSnapshot? {
        snapshots[namespace] ?? snapshots[""]
    }

    mutating func selectNamespace(_ value: String) {
        guard value != namespace else { return }
        namespace = value
        error = ""
        stage = ""
        selected = nil
        updateItems()
    }

    mutating func accept(_ response: CatalogResponse) {
        stage = response.stage
        error = response.error
        if stage == "auth" || stage == "rbac" {
            snapshots.removeAll()
            selected = nil
            search = ""
        } else if let snapshot = response.snapshot {
            // A successful full list supersedes every older scoped copy.
            if namespace.isEmpty { snapshots.removeAll() }
            snapshots[namespace] = snapshot
            // Bound memory when browsing many large namespaces.
            if snapshots.count > 4,
                let oldest = snapshots.filter({ !$0.key.isEmpty && $0.key != namespace })
                    .min(by: { $0.value.updated < $1.value.updated })
            {
                snapshots[oldest.key] = nil
            }
        }
        updateItems()
    }

    private mutating func updateItems() {
        updated = snapshot?.updated
        items =
            snapshots[namespace]?.items ?? snapshots[""]?.filter(namespace: namespace, search: "") ?? []
        refilter()
    }

    private mutating func refilter() {
        filtered = search.isEmpty ? items : snapshot?.filter(namespace: namespace, search: search) ?? []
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
        // runtimePayload decrypts a managed kubeconfig only for the outgoing request.
        let runtime = try await profile.runtimePayload()
        try Task.checkCancellation()
        let profileObject = try JSONSerialization.jsonObject(with: Data(runtime.utf8))
        let body = try JSONSerialization.data(withJSONObject: [
            "profile": profileObject, "resource": resource, "namespace": namespace,
        ])
        let raw = try await rpc.call("catalog", String(decoding: body, as: UTF8.self), timeout: 12)
        try Task.checkCancellation()
        let reply = try JSONDecoder().decode(Reply.self, from: Data(raw.utf8))
        guard reply.error.isEmpty, reply.stage != "auth", reply.stage != "rbac" else {
            return Self(snapshot: nil, error: reply.error, stage: reply.stage)
        }
        let scope = profile.namespace.isEmpty ? namespace : profile.namespace
        let cluster = CatalogScope.clusterWide(resource)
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
