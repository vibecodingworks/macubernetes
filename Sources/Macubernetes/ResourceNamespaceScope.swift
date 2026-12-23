import Foundation
import Transport

enum KubernetesNamespace {
    static func isValid(_ value: String) -> Bool {
        let bytes = value.utf8
        func alphanumeric(_ byte: UInt8) -> Bool { (48...57).contains(byte) || (97...122).contains(byte) }
        guard bytes.count <= 63, let first = bytes.first, let last = bytes.last,
            alphanumeric(first), alphanumeric(last)
        else { return false }
        return bytes.allSatisfy { $0 == 45 || alphanumeric($0) }
    }
}

struct NamespaceListScope: Equatable, Sendable {
    let requests: [String]

    init(profile: Profile, selection: Set<String>, clusterWide: Bool = false) {
        if clusterWide {
            requests = [""]
        } else if !profile.namespace.isEmpty {
            requests = [profile.namespace]
        } else if selection.isEmpty {
            requests = [""]
        } else {
            requests = selection.filter(KubernetesNamespace.isValid).sorted()
        }
    }
}

/// Keep Kubernetes namespace authorization on the server for every requested list.
func readNamespaceList<Value: Sendable>(
    scope: NamespaceListScope,
    stopWhen: @escaping @Sendable (Value) -> Bool = { _ in false },
    read: @escaping @Sendable (String) async throws -> Value
) async -> [(namespace: String, result: Result<Value, Error>)] {
    typealias Response = (namespace: String, result: Result<Value, Error>)
    return await withTaskGroup(of: Response.self, returning: [Response].self) { tasks in
        var waiting = scope.requests.makeIterator()
        func enqueue(_ namespace: String) {
            tasks.addTask {
                do {
                    try Task.checkCancellation()
                    return (namespace, .success(try await read(namespace)))
                } catch {
                    return (namespace, .failure(error))
                }
            }
        }
        for _ in 0..<4 {
            guard let namespace = waiting.next() else { break }
            enqueue(namespace)
        }
        var result: [Response] = []
        while let response = await tasks.next() {
            result.append(response)
            if Task.isCancelled || ((try? response.result.get()).map(stopWhen) ?? false) {
                tasks.cancelAll()
                break
            }
            if let namespace = waiting.next() { enqueue(namespace) }
        }
        return result.sorted { $0.namespace < $1.namespace }
    }
}

extension Workspace {
    func loadResourceNamespaces(in session: Session, route: Route) async {
        guard session.isOnline, session.profile.namespace.isEmpty, selection == session.id,
            session.route == route, session.currentDocument == nil, let rpc
        else { return }
        if let updated = session.directory[.groups]?.updated, Date().timeIntervalSince(updated) < 30 { return }
        let profile = session.profile
        guard let result = try? await DirectoryReply.fetch(rpc, profile: profile, route: .groups),
            !Task.isCancelled, selection == session.id, let index,
            sessions[index].route == route, sessions[index].currentDocument == nil,
            sessions[index].isOnline, sessions[index].connectionEpoch == session.connectionEpoch,
            sessions[index].accessEpoch == session.accessEpoch, sessions[index].profile == profile,
            self.rpc === rpc
        else { return }
        if result.stage == "auth" {
            sessions[index].clearSensitiveSnapshots()
        } else if result.error.isEmpty || result.stage == "rbac" {
            var listing = sessions[index].directory[.groups] ?? ResourceListing()
            listing.items = result.error.isEmpty && result.stage != "rbac" ? result.items : []
            listing.updated = result.error.isEmpty && result.stage != "rbac" ? Date() : nil
            listing.error = result.error
            listing.stage = result.stage
            sessions[index].directory[.groups] = listing
        }
    }
}
