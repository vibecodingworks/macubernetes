import AppKit
import SwiftUI
import Transport

struct Profile: Codable, Identifiable, Equatable, Sendable {
    var id = UUID().uuidString, name = "", file = "", context = "", namespace = ""
    var ssh = false, sshConfig = "", sshKnownHosts = "", host = "", user = "", port = "", key = "", target = "",
        tlsName = ""
    var trustExec = false, demo = false, execDigest = ""
    var baseDir: String?
    var badge: String { String(name.prefix(3)).uppercased() }
    var payload: String { String(decoding: (try? JSONEncoder().encode(self)) ?? Data(), as: UTF8.self) }
}
struct ClusterInfo: Codable, Identifiable {
    var name: String, server: String, user: String, namespace: String, exec: String, execDigest: String
    var id: String { name }
}
struct Pod: Codable, Identifiable, Equatable, Sendable {
    var uid: String, name: String, namespace: String, node: String, ip: String, ready: String, phase: String
    var restarts: Int, created: Int64, containers: [String]?, images: [String]?
    var id: String { uid }
    var running: Bool { ["Running", "Succeeded", "Completed"].contains(phase) }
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
}
enum Route: String, CaseIterable, Identifiable {
    case pods = "Pods"
    case summary = "Overview"
    case groups = "Namespaces"
    case nodes = "Nodes"
    case connection = "连接诊断"
    var id: String { rawValue }
    var icon: String {
        switch self {
        case .pods: return "cube"
        case .summary: return "gauge.with.dots.needle.33percent"
        case .groups: return "square.stack.3d.up"
        case .nodes: return "server.rack"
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
    return d.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits).second(.twoDigits))
}

struct Session: Identifiable {
    var profile: Profile
    var id: String { profile.id }
    var state = "idle", stage = "", message = "", server = "", version = ""
    var logs = [LogItem](), changes = [LogItem]()
    var updated: Date?, retryDate: Date?
    var pods = [Pod](), selected: String?, space = "", node = "", search = ""
    var route: Route = .pods
    var directory: [Route: ResourceListing] = [:]
    var showInspector = true, showDock = false, changesTab = false
    var active = false, generation = UUID()
    var isOnline: Bool { state == "online" }
    var offline: Bool { ["blocked", "retrying", "paused", "engine"].contains(state) }
    var stale: Bool { !isOnline && updated != nil }
    var tint: Color {
        isOnline
            ? .khGreen
            : (state == "blocked" ? .red : (state == "idle" || state == "paused" ? .secondary : .khOrange))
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
    var filtered: [Pod] {
        if space.isEmpty && node.isEmpty && search.isEmpty { return pods }
        return pods.filter { p in
            (space.isEmpty || space == p.namespace) && (node.isEmpty || node == p.node)
                && (search.isEmpty
                    || [p.name, p.ip, p.phase, p.namespace, p.node].contains {
                        $0.localizedCaseInsensitiveContains(search)
                    })
        }
    }
    mutating func log(_ layer: String, _ text: String, _ warn: Bool = false) {
        if logs.last?.message == text && logs.last?.stage == layer { return }
        logs.append(LogItem(stage: layer, message: text, warning: warn))
        if logs.count > 90 { logs.removeFirst(logs.count - 90) }
    }
    mutating func apply(_ e: Event) {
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
        if e.state == "blocked" && ["auth", "rbac"].contains(e.stage) {
            pods = []
            updated = nil
            selected = nil
            changes = []
            directory = [:]
            return
        }
        if let fresh = e.pods {
            if updated != nil {
                var old = Dictionary(pods.map { ($0.uid, $0) }, uniquingKeysWith: { a, _ in a })
                var changeset = [String]()
                for p in fresh {
                    let prior = old.removeValue(forKey: p.uid)
                    if prior == nil {
                        changeset.append("+ \(p.namespace)/\(p.name)   \(p.phase)")
                    } else if prior != p {
                        changeset.append("~ \(p.name)   \(p.phase)   \(p.ready)   ↻ \(p.restarts)")
                    }
                }
                for p in old.values { changeset.append("− \(p.name)") }
                for line in changeset.suffix(80) {
                    changes.append(.init(stage: "WATCH", message: line, warning: false))
                }
            } else {
                changes.append(.init(stage: "LIST", message: "已载入 \(fresh.count) 个 Pod", warning: false))
            }
            if changes.count > 120 { changes.removeFirst(changes.count - 120) }
            pods = fresh
            updated = Date()
            if selected == nil || !fresh.contains(where: { $0.uid == selected }) { selected = filtered.first?.uid }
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
struct PreviewConfig: Decodable { let dir: String, kubeconfig: String, ssh_config: String, known_hosts: String }
enum DemoMode: String, CaseIterable, Identifiable {
    case normal, blackhole
    case down = "ssh-down"
    var id: String { rawValue }
    var title: String {
        switch self {
        case .normal: return "网络正常"
        case .blackhole: return "API 无响应"
        case .down: return "SSH 断开"
        }
    }
}
struct Failure: LocalizedError {
    let errorDescription: String?
    init(_ text: String) { errorDescription = text }
}
let qaMode = CommandLine.arguments.contains("--self-check")
let benchMode = CommandLine.arguments.contains("--preview-only") || qaMode

// Use the property wrapper also on command-line SDKs without the optional SwiftUI macro plug-in.
typealias LocalState<T> = SwiftUI.State<T>
