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
        let payload = try await profile.scopedPayload(["namespace": namespace])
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

struct SecretKeyTarget: Equatable, Sendable {
    let key, version: String
}

struct ExplicitReveal: Decodable, Sendable {
    struct Field: Decodable, Sendable {
        let key, value, encoding: String
    }
    let keys: [String]?
    let values: [Field]?
    let resourceVersion: String?
    let editable: Bool?
    let error, stage: String

    static func request(
        _ item: ExtraMetadata, target: SecretKeyTarget? = nil, client: EngineRPC, profile: Profile
    ) async throws -> Self {
        guard !item.helm, !item.namespace.isEmpty, !item.name.isEmpty, !item.uid.isEmpty,
            profile.namespace.isEmpty || profile.namespace == item.namespace
        else { throw Failure("请选择此连接范围内的普通 Secret。") }
        var body: [String: any Sendable] = [
            "namespace": item.namespace, "name": item.name, "uid": item.uid, "confirm": true,
        ]
        if let target {
            body["key"] = target.key
            body["resourceVersion"] = target.version
        } else {
            body["keysOnly"] = true
        }
        let payload = try await profile.scopedPayload(body)
        try Task.checkCancellation()
        let raw = try await client.call("revealSecret", payload, timeout: 6)
        try Task.checkCancellation()
        let result = try JSONDecoder().decode(Self.self, from: Data(raw.utf8))
        guard result.error.isEmpty, result.stage.isEmpty else { return result }
        guard let version = result.resourceVersion, !version.isEmpty else {
            throw Failure("未收到有效的 Secret 版本。")
        }
        if let target {
            guard version == target.version, let fields = result.values, fields.count == 1,
                fields.first?.key == target.key, let encoding = fields.first?.encoding,
                encoding == "UTF-8" || encoding == "Base64", result.keys?.isEmpty != false
            else { throw Failure("Secret 键响应与请求不匹配。") }
        } else {
            let keys = result.keys ?? []
            guard result.values?.isEmpty != false, Set(keys).count == keys.count else {
                throw Failure("Secret 键列表无效。")
            }
        }
        return result
    }
}
