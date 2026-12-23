import Foundation
import Transport

struct PodUsage: Equatable, Sendable {
    let cpuMillis, memoryMiB: Double?
    let cpuText, memoryText: String
}

struct PodUsageCache: Sendable {
    enum State: Equatable, Sendable {
        case waiting, sampled, empty, unauthorized, forbidden, unavailable

        var notice: String? {
            switch self {
            case .waiting, .sampled, .unauthorized: return nil
            case .empty: return "暂无 Pod 用量采样"
            case .forbidden: return "当前身份没有读取 Pod 用量的权限"
            case .unavailable: return "无法读取 Pod 用量 · 请检查 Metrics API"
            }
        }
    }

    let values: [String: PodUsage]
    let checked: ContinuousClock.Instant?
    let state: State

    init(values: [String: PodUsage] = [:], checked: ContinuousClock.Instant? = nil, state: State = .waiting) {
        self.values = values
        self.checked = checked
        self.state = state
    }

    @concurrent static func fetch(_ rpc: EngineRPC, profile: Profile, pods: PodSnapshot) async throws
        -> Self
    {
        let response = try await CatalogResponse.fetch(
            rpc, profile: profile, resource: "podmetrics", namespace: profile.namespace)
        guard let metrics = response.snapshot?.items else {
            switch response.stage {
            case "auth": return Self(checked: .now, state: .unauthorized)
            case "rbac": return Self(checked: .now, state: .forbidden)
            default: return Self(checked: .now, state: .unavailable)
            }
        }
        let values = match(metrics, to: pods.rows, now: Int64(Date().timeIntervalSince1970))
        return Self(values: values, checked: .now, state: values.isEmpty ? .empty : .sampled)
    }

    static func match(_ metrics: [CatalogItem], to pods: [Pod], now: Int64) -> [String: PodUsage] {
        // The metrics API identifies Pods by namespace and name only. Don't attach
        // a sample to a new incarnation of an object that reused that name.
        var samples: [String: CatalogItem] = [:]
        for sample in metrics where (now - 120...now + 30).contains(sample.created) {
            samples[sample.namespace + "/" + sample.name] = sample
        }
        var result: [String: PodUsage] = [:]
        for pod in pods {
            guard pod.created > 0, let sample = samples[pod.namespace + "/" + pod.name],
                sample.created > pod.created
            else { continue }
            let cpu = sample.cpuMillis.flatMap(validUsage)
            let memory = sample.memoryMiB.flatMap(validUsage)
            guard cpu != nil || memory != nil else { continue }
            result[pod.uid] = PodUsage(
                cpuMillis: cpu, memoryMiB: memory,
                cpuText: cpu != nil && !sample.status.isEmpty ? sample.status : "—",
                memoryText: memory != nil && !sample.ready.isEmpty ? sample.ready : "—"
            )
        }
        return result
    }

    private static func validUsage(_ value: Double) -> Double? {
        value.isFinite && value >= 0 ? value : nil
    }
}

struct PodUsageRequest: Equatable {
    let instance: String
    let connection, access: UUID
    let engine: ObjectIdentifier
    let refresh: UUID
}
