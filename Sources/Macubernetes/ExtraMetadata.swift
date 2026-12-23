import Foundation
import Transport

struct ExtraMetadata: Decodable, Identifiable, Sendable {
    let uid, name, namespace, status: String
    let revision: Int
    let created: Int64
    let helm: Bool
    var id: String { uid }
    var group: String { namespace + "/" + name }
    var timestamp: String {
        guard created > 0 else { return "—" }
        return Date(timeIntervalSince1970: TimeInterval(created)).formatted(
            date: .numeric, time: .shortened)
    }

    func matches(_ query: String) -> Bool {
        query.isEmpty || name.localizedCaseInsensitiveContains(query)
            || namespace.localizedCaseInsensitiveContains(query)
            || status.localizedCaseInsensitiveContains(query)
    }
}

/// A metadata response has no storage for Secret values, annotations, or arbitrary labels.
struct ExtraListing: Sendable {
    var latest: [ExtraMetadata] = []
    var history: [String: [ExtraMetadata]] = [:]
    var error = "", stage = ""

    static func read(_ client: EngineRPC, profile: Profile, namespace: String, helm: Bool)
        async throws -> Self
    {
        struct Response: Decodable {
            let items: [ExtraMetadata]
            let error, stage: String
        }
        let payload = try await extraPayload(profile, namespace: namespace)
        try Task.checkCancellation()
        let raw = try await client.call(helm ? "helm" : "secrets", payload, timeout: 12)
        try Task.checkCancellation()
        let response = try JSONDecoder().decode(Response.self, from: Data(raw.utf8))
        if !response.error.isEmpty || !response.stage.isEmpty {
            return Self(error: response.error, stage: response.stage)
        }
        let scope = profile.namespace.isEmpty ? namespace : profile.namespace
        var result = Self()
        var seen = Set<String>()
        for item in response.items {
            guard !item.namespace.isEmpty, scope.isEmpty || item.namespace == scope,
                !item.name.isEmpty, !item.uid.isEmpty, seen.insert(item.uid).inserted
            else { throw Failure("元数据身份或命名空间异常。") }
            if helm {
                guard item.helm, item.revision > 0 else { throw Failure("Helm 版本元数据无效。") }
                // The engine orders revisions newest first within each namespace/name.
                if result.history[item.group] == nil { result.latest.append(item) }
                result.history[item.group, default: []].append(item)
            } else {
                result.latest.append(item)
            }
        }
        return result
    }
}

private func extraPayload(_ profile: Profile, namespace: String, reveal: ExtraMetadata? = nil)
    async throws
    -> String
{
    let runtime = try await profile.runtimePayload()
    try Task.checkCancellation()
    var body: [String: Any] = [
        "profile": try JSONSerialization.jsonObject(with: Data(runtime.utf8)), "namespace": namespace,
    ]
    if let reveal {
        body["name"] = reveal.name
        body["uid"] = reveal.uid
        body["confirm"] = true
    }
    return String(decoding: try JSONSerialization.data(withJSONObject: body), as: UTF8.self)
}

// Decodable only. The short-lived reveal subview is the sole owner of these fields.
struct ExplicitReveal: Decodable, Sendable {
    struct Field: Decodable, Identifiable, Sendable {
        let key, value, encoding: String
        var id: String { key }
    }
    let values: [Field]?
    let error, stage: String

    static func request(_ item: ExtraMetadata, client: EngineRPC, profile: Profile) async throws
        -> Self
    {
        guard !item.helm, !item.namespace.isEmpty, !item.name.isEmpty, !item.uid.isEmpty,
            profile.namespace.isEmpty || profile.namespace == item.namespace
        else { throw Failure("请选择此连接范围内的普通 Secret。") }
        let payload = try await extraPayload(profile, namespace: item.namespace, reveal: item)
        try Task.checkCancellation()
        let raw = try await client.call("revealSecret", payload, timeout: 6)
        try Task.checkCancellation()
        return try JSONDecoder().decode(Self.self, from: Data(raw.utf8))
    }
}
