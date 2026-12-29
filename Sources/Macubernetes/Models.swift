import AppKit
import SwiftUI
import Transport

struct Profile: Codable, Identifiable, Equatable, Sendable {
    var id = UUID().uuidString, name = "", file = "", context = "", namespace = ""
    var ssh = false, sshConfig = "", sshKnownHosts = "", host = "", user = "", port = "", key = "",
        target = "",
        tlsName = ""
    var trustExec = false, demo = false, execDigest = ""
    var baseDir: String?
    var badge: String { String(name.prefix(3)).uppercased() }
    var payload: String {
        String(decoding: (try? JSONEncoder().encode(self)) ?? Data(), as: UTF8.self)
    }
}
struct ClusterInfo: Codable, Identifiable {
    var name: String, server: String, user: String, namespace: String, exec: String,
        execDigest: String
    var issue: String?, optionsIssue: String?
    var hasProxy: Bool?, needsSelection: Bool?
    var id: String { name }
}
struct Pod: Codable, Identifiable, Equatable, Sendable {
    var uid: String, name: String, namespace: String, node: String, ip: String, ready: String,
        phase: String
    var restarts: Int, created: Int64, containers: [String]?, images: [String]?
    var shellContainers: [String]?
    var containerStates: [String]?, rawPhase: String?, displayReason: String?, podReady: Bool?
    var id: String { uid }
    var terminalContainers: [String] { shellContainers ?? [] }
    var age: String {
        let t = max(0, Int(Date().timeIntervalSince1970) - Int(created))
        if created == 0 { return "—" }
        if t >= 86400 { return "\(t/86400)d \(t/3600%24)h" }
        if t >= 3600 { return "\(t/3600)h \(t/60%60)m" }
        return t >= 60 ? "\(t/60)m" : "\(t)s"
    }
}
struct Event: Codable, Sendable {
    var state: String, stage: String, message: String, retry: Int
    var pods: [Pod]?, server: String, version: String
    var credentialScope: String?
}
enum Route: String, CaseIterable, Identifiable {
    case pods = "Pods"
    case summary = "Overview"
    case groups = "Namespaces"
    case nodes = "Nodes"
    case deployments = "Deployments"
    case statefulsets = "StatefulSets"
    case daemonsets = "DaemonSets"
    case replicasets = "ReplicaSets"
    case jobs = "Jobs"
    case cronjobs = "CronJobs"
    case services = "Services"
    case ingresses = "Ingresses"
    case events = "Events"
    case helm = "Helm"
    case secrets = "Secrets"
    case podmetrics = "PodMetrics"
    case configmaps = "ConfigMaps"
    case persistentvolumeclaims = "PersistentVolumeClaims"
    case persistentvolumes = "PersistentVolumes"
    case storageclasses = "StorageClasses"
    case roles = "Roles"
    case rolebindings = "RoleBindings"
    case clusterroles = "ClusterRoles"
    case clusterrolebindings = "ClusterRoleBindings"
    case customresourcedefinitions = "CustomResourceDefinitions"
    static let storage: [Route] = [
        .configmaps, .secrets, .persistentvolumeclaims, .persistentvolumes, .storageclasses,
    ]
    static let access: [Route] = [.roles, .rolebindings, .clusterroles, .clusterrolebindings]
    static let extras: [Route] = [.podmetrics, .customresourcedefinitions] + storage + access
    var navigatorTitle: String {
        switch self {
        case .persistentvolumeclaims: return "PVCs"
        case .persistentvolumes: return "PVs"
        case .customresourcedefinitions: return "CRDs"
        case .podmetrics: return "Pod Metrics"
        default: return rawValue
        }
    }
    static let workloads: [Route] = [
        .pods, .deployments, .statefulsets, .daemonsets, .replicasets, .jobs, .cronjobs,
    ]
    static let network: [Route] = [.services, .ingresses]
    var isCatalog: Bool {
        (Self.extras.contains(self) && self != .secrets) || self == .events
            || Self.network.contains(self)
            || (self != .pods && Self.workloads.contains(self))
    }
    case connection = "连接诊断"
    var id: String { rawValue }
    var icon: String {
        switch self {
        case .pods: return "cube"
        case .summary: return "gauge.with.dots.needle.33percent"
        case .groups: return "square.stack.3d.up"
        case .nodes: return "server.rack"
        case .deployments: return "square.stack"
        case .statefulsets: return "square.stack.3d.down.right"
        case .daemonsets: return "point.3.connected.trianglepath.dotted"
        case .replicasets: return "square.on.square"
        case .jobs: return "checklist"
        case .cronjobs: return "clock.arrow.circlepath"
        case .services: return "network"
        case .ingresses: return "arrow.down.right.and.arrow.up.left"
        case .events: return "list.bullet.rectangle"
        case .secrets: return "lock"
        case .helm: return "shippingbox"
        case .configmaps: return "doc.text"
        case .persistentvolumeclaims: return "externaldrive.badge.checkmark"
        case .persistentvolumes: return "externaldrive"
        case .storageclasses: return "internaldrive"
        case .roles, .clusterroles: return "person.badge.key"
        case .rolebindings, .clusterrolebindings: return "person.2"
        case .customresourcedefinitions: return "puzzlepiece.extension"
        case .podmetrics: return "chart.bar"
        case .connection: return "waveform.path.ecg"
        }
    }
}
struct LogItem: Identifiable {
    let id = UUID(), time = Date()
    var stage: String, message: String, warning: Bool
}
func clockStamp(_ date: Date?) -> String {
    guard let d = date else { return "—" }
    return d.formatted(
        .dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits).second(.twoDigits))
}

struct Session: Identifiable {
    init(profile: Profile, active: Bool = false) {
        self.profile = profile
        self.active = active
    }
    var profile: Profile
    var id: String { profile.id }
    var state = "idle" {
        didSet {
            if oldValue == "online", state != "online" {
                // A Go retry can replace the API client without replacing the subscription.
                connectionEpoch = UUID()
                podUsage = PodUsageCache()
                clearCustomResourceViews()
                for i in documents.indices where documents[i].loaded != nil {
                    documents[i].fromEarlierConnection = true
                }
            }
        }
    }
    var stage = "", message = "", server = "", version = ""
    var logs = [LogItem](), changes = [LogItem]()
    var updated: Date?, retryDate: Date?
    var accessEpoch = UUID()
    private(set) var credentialScope: String?
    private(set) var connectionEpoch = UUID()
    private var deniedDocuments: [String: [String: UUID]] = [:]
    var snapshot: PodSnapshot = .empty
    var pods: [Pod] { snapshot.rows }
    var podUsage = PodUsageCache()
    var visiblePodUsage: [String: PodUsage] {
        guard isOnline, let checked = podUsage.checked, checked.duration(to: .now) <= .seconds(45)
        else { return [:] }
        return podUsage.values
    }
    var selected: String?
    private(set) var resourceNamespaces: Set<String> = []
    var resourceNamespaceOptions: [String] {
        Set(snapshot.namespaces).union(directory[.groups]?.items.map(\.name) ?? [])
            .union(resourceNamespaces).filter(KubernetesNamespace.isValid).sorted()
    }
    var podNamespaces: Set<String> { resourceNamespaces }
    var podNamespaceOptions: [String] { resourceNamespaceOptions }
    var node = "" { didSet { if node != oldValue { refilter() } } }
    var search = "" { didSet { if search != oldValue { refilter() } } }
    var attentionOnly = false { didSet { if attentionOnly != oldValue { refilter() } } }
    private(set) var attentionCount = 0
    private(set) var filtered: [Pod] = []
    var route: Route = .pods {
        didSet {
            selectedTab = nil
            if route != .customresourcedefinitions, customResourcePin != nil {
                closeCustomResourceList()
            }
        }
    }
    var catalog: [Route: CatalogListing] = [:]
    var customResources: CustomResourceListing?
    var customResourcePin: String?
    var tooManyTabs = false
    var documents: [ResourceDocument] = []
    var selectedTab: UUID?
    var podLogDock: UUID?
    var podLogHeight: CGFloat = 235
    var currentDocument: ResourceDocument? { documents.first { $0.id == selectedTab } }
    var directory: [Route: ResourceListing] = [:]
    var showInspector = true, showDock = false, changesTab = false
    var active = false, generation = UUID()
    var isOnline: Bool { state == "online" }
    var offline: Bool { ["blocked", "retrying", "paused", "engine"].contains(state) }
    var stale: Bool { !isOnline && updated != nil }
    var tint: Color {
        isOnline
            ? .khGreen
            : (state == "blocked"
                ? .red : (state == "idle" || state == "paused" ? .secondary : .khOrange))
    }
    var stateText: String {
        switch state {
        case "online": return "已连接"
        case "idle": return "未连接"
        case "ssh": return "SSH 连接中"
        case "tls": return "校验证书"
        case "syncing": return "同步中"
        case "retrying": return "等待重连"
        case "blocked": return "需要处理"
        case "engine": return "引擎离线"
        case "paused": return "已断开"
        default: return "连接中"
        }
    }
    mutating func refilter() {
        let namespaces = profile.namespace.isEmpty ? resourceNamespaces : [profile.namespace]
        (filtered, attentionCount) = snapshot.filter(
            namespaces: namespaces, node: node, query: search, attentionOnly: attentionOnly)
    }
    mutating func setResourceNamespaces(_ namespaces: Set<String>) {
        let next = profile.namespace.isEmpty ? Set(namespaces.filter(KubernetesNamespace.isValid)) : []
        guard !profile.namespace.isEmpty || namespaces.isEmpty || !next.isEmpty else { return }
        resourceNamespaces = next
        // Refilter even if the choices were unchanged: a fixed connection can
        // replace a previously unrestricted connection.
        refilter()
    }
    mutating func setPodNamespaces(_ namespaces: Set<String>) { setResourceNamespaces(namespaces) }
    func documentAccessEpoch(resource: String, namespace: String) -> UUID? {
        deniedDocuments[resource]?[namespace]
    }
    mutating func revokeDocumentAccess(resource: String, namespace: String, message: String) {
        deniedDocuments[resource, default: [:]][namespace] = UUID()
        // A log snapshot depends on the same Pod GET used to verify its UID.
        // Deny paused and background logs too, even when YAML triggered the 403.
        for i in documents.indices
        where documents[i].resource == resource && documents[i].namespace == namespace
            && (!documents[i].isLog || resource == "pods")
        {
            documents[i].deny(message)
        }
    }
    mutating func clearSensitiveSnapshots() {
        // A 401 on a single GET can arrive while an authenticated Watch still streams.
        // Fence queued events before clearing the data and require an explicit reconnect.
        if state != "blocked" {
            state = "blocked"
            stage = "auth"
            message = "身份认证已失效（401），请检查凭据后重新连接。"
            log("AUTH", message, true)
        }
        active = false
        retryDate = nil
        generation = UUID()
        clearAccessData()
    }
    // Rotation is an automatic reconnect within the same subscription. Fence
    // old editors, terminals and documents without cancelling the new Watch.
    private mutating func clearAccessData() {
        accessEpoch = UUID()
        deniedDocuments = [:]
        snapshot = .empty
        podUsage = PodUsageCache()
        filtered = []
        attentionOnly = false
        attentionCount = 0
        updated = nil
        selected = nil
        resourceNamespaces = []
        node = ""
        search = ""
        changes = []
        directory = [:]
        catalog = [:]
        customResources = nil
        podLogDock = nil
        documents = []
        selectedTab = nil
    }
    mutating func log(_ layer: String, _ text: String, _ warn: Bool = false) {
        if logs.last?.message == text && logs.last?.stage == layer { return }
        logs.append(LogItem(stage: layer, message: text, warning: warn))
        if logs.count > 90 { logs.removeFirst(logs.count - 90) }
    }
    mutating func apply(_ e: Event, prepared: PodSnapshot?) {
        if let scope = e.credentialScope {
            if let previous = credentialScope, scope != previous {
                clearAccessData()
                log("AUTH", "已重新核对连接凭据，已清除上一身份的快照。", true)
            }
            credentialScope = scope
        }
        if !e.server.isEmpty { server = e.server }
        if !e.version.isEmpty { version = e.version }
        let previous = state
        state = e.state
        stage = e.stage
        message = e.message
        retryDate = e.retry > 0 ? Date().addingTimeInterval(Double(e.retry)) : nil
        if previous != state || state != "online" {
            log(stage.uppercased(), message.isEmpty ? stateText : message, offline)
        }
        if e.state == "blocked" && ["auth", "rbac", "config", "tls"].contains(e.stage) {
            clearSensitiveSnapshots()
            return
        }
        if let next = prepared {
            if updated == nil {
                changes.append(
                    .init(stage: "LIST", message: "已载入 \(next.rows.count) 个 Pod", warning: false))
            } else {
                for line in next.changes {
                    changes.append(.init(stage: "WATCH", message: line, warning: false))
                }
            }
            if changes.count > 120 { changes.removeFirst(changes.count - 120) }
            snapshot = next
            updated = Date()
            refilter()
            if selected.flatMap({ next.index[$0] }) == nil { selected = filtered.first?.uid }
        }
    }
}
extension Color {
    static let khGreen = Color(
        nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
                ? NSColor(red: 0.31, green: 0.84, blue: 0.66, alpha: 1)
                : NSColor(red: 0.025, green: 0.48, blue: 0.345, alpha: 1)
        })
    static let khOrange = Color(nsColor: .systemOrange)
    static let surface = Color(nsColor: .textBackgroundColor)
    static let panel = Color(nsColor: .controlBackgroundColor)
    static let line = Color(nsColor: .separatorColor)
}
struct PreviewConfig: Decodable {
    let dir: String, kubeconfig: String, sshConfig: String, knownHosts: String
    private enum CodingKeys: String, CodingKey {
        case dir, kubeconfig
        case sshConfig = "ssh_config"
        case knownHosts = "known_hosts"
    }
}
enum DemoMode: String, CaseIterable, Identifiable {
    case normal, blackhole
    case down = "ssh-down"
    case conflict = "write-conflict"
    case unknown = "write-unknown"
    var id: String { rawValue }
    var title: String {
        switch self {
        case .normal: return "网络正常"
        case .blackhole: return "API 无响应"
        case .down: return "SSH 断开"
        case .conflict: return "提交版本冲突"
        case .unknown: return "写入后丢失响应"
        }
    }
}
struct Failure: LocalizedError {
    let errorDescription: String?
    init(_ text: String) { errorDescription = text }
}
let qaMode = CommandLine.arguments.contains("--self-check")
let benchMode =
    CommandLine.arguments.contains("--preview-only") || qaMode
    || CommandLine.arguments.dropFirst().first == "--check-kubeconfig"

// Use the property wrapper also on command-line SDKs without the optional SwiftUI macro plug-in.
typealias LocalState<T> = SwiftUI.State<T>
