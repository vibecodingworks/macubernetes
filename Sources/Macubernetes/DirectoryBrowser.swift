import SwiftUI
import Transport

struct ResourceRow: Decodable, Identifiable, Sendable {
    var name: String
    var uid: String?
    var ip = "", status = "", version = "", os = "", roles = ""
    var created: Int64 = 0
    var id: String { name }

    var age: String {
        guard created > 0 else { return "—" }
        let seconds = max(0, Int64(Date().timeIntervalSince1970) - created)
        if seconds >= 86400 { return "\(seconds / 86400)d" }
        if seconds >= 3600 { return "\(seconds / 3600)h" }
        if seconds >= 60 { return "\(seconds / 60)m" }
        return "\(seconds)s"
    }

    func matches(_ term: String) -> Bool {
        term.isEmpty
            || [name, ip, roles, version, os, status].contains { $0.localizedCaseInsensitiveContains(term) }
    }
}

struct ResourceListing {
    var items: [ResourceRow] = []
    var updated: Date?
    var error = "", stage = "", search = ""
}

struct DirectoryReply: Decodable, Sendable {
    let items: [ResourceRow]
    let error: String, stage: String

    @concurrent static func fetch(_ rpc: EngineRPC, profile: Profile, route: Route) async throws -> Self {
        let payload = try await profile.runtimePayload()
        try Task.checkCancellation()
        let raw = try await rpc.call(route == .nodes ? "nodes" : "namespaces", payload, timeout: 12)
        try Task.checkCancellation()
        return try JSONDecoder().decode(Self.self, from: Data(raw.utf8))
    }
}

private struct DirectoryRequest: Equatable {
    let id: String, generation: UUID, route: Route, online: Bool, refresh: UUID
}

struct DirectoryBrowser: View {
    @ObservedObject var store: Workspace
    @Binding var s: Session
    @LocalState private var refresh = UUID()
    @LocalState private var loading: UUID?
    @LocalState private var nodeSetup: NodeSSHSetup?
    @FocusState private var focused: Bool

    private var request: DirectoryRequest {
        DirectoryRequest(
            id: s.id, generation: s.connectionEpoch, route: s.route, online: s.isOnline, refresh: refresh)
    }
    private var listing: ResourceListing { s.directory[s.route] ?? ResourceListing() }
    private var byNode: Bool { s.route == .nodes }
    private var search: Binding<String> {
        let route = s.route
        return Binding(
            get: { s.directory[route]?.search ?? "" },
            set: { s.directory[route, default: ResourceListing()].search = $0 })
    }

    var body: some View {
        let key = request
        let page = listing
        let counts = byNode ? s.snapshot.byNode : s.snapshot.byNamespace
        let fallback = page.updated == nil && page.stage != "auth" && (!page.error.isEmpty || !s.isOnline)
        let source = fallback ? counts.keys.sorted().map { ResourceRow(name: $0) } : page.items
        let term = page.search.trimmingCharacters(in: .whitespacesAndNewlines)
        let rows = term.isEmpty ? source : source.filter { $0.matches(term) }
        let origin = NodeTerminalOrigin(s)
        VStack(spacing: 0) {
            toolbar(rows.count, showCount: page.updated != nil || fallback)
            if !page.error.isEmpty || fallback {
                let sourceNote = fallback ? "仅显示已载入 Pod 所属的\(byNode ? "节点" : "命名空间")及 Pod 数。" : ""
                Text([page.error, sourceNote].filter { !$0.isEmpty }.joined(separator: " "))
                    .font(.system(size: 12)).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12).padding(.bottom, 6)
            }
            Divider()
            if rows.isEmpty {
                emptyState(searching: !term.isEmpty, page: page, fallback: fallback)
            } else {
                DirectoryTable(
                    rows: rows, counts: counts, nodes: byNode, scope: s.profile.namespace,
                    fallback: fallback, pods: openPods,
                    nodeAvailable: { byNode && s.selectedTab == nil && origin.contains($0, in: s) },
                    terminal: { store.openNodeShell(origin, $0) },
                    sshTerminal: { openNodeSSH($0, origin: origin, configure: false) },
                    configureSSH: { openNodeSSH($0, origin: origin, configure: true) }
                ).id(s.id + s.route.rawValue)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("MacubernetesSearch"))) { _ in
            focused = true
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("MacubernetesDirectoryRefresh"))) {
            _ in
            if s.isOnline { refresh = UUID() }
        }
        .sheet(item: $nodeSetup) { setup in
            NodeSSHSheet(setup: setup) { target in
                store.setNodeSSHTarget(target, origin: setup.origin, node: setup.node)
            }
        }
        .task(id: key) { await load(key) }
    }

    private func openNodeSSH(_ node: ResourceRow, origin: NodeTerminalOrigin, configure: Bool) {
        guard store.selection == origin.profile.id, byNode, s.selectedTab == nil, origin.contains(node, in: s)
        else { return }
        let target = store.nodeSSH.target(profile: s.profile, node: node)
        if configure || target == nil {
            nodeSetup = NodeSSHSetup(node: node, origin: origin, target: target)
        } else {
            store.openNodeTerminal(origin, node)
        }
    }

    private func toolbar(_ count: Int, showCount: Bool) -> some View {
        HStack(spacing: 8) {
            Text(s.route.rawValue).font(.system(size: 13, weight: .medium))
            if showCount {
                Text("\(count)").monospacedDigit().foregroundStyle(.secondary)
            }
            if !s.profile.namespace.isEmpty {
                Text("Pods · \(s.profile.namespace)").foregroundStyle(.secondary)
                    .help("Pod 统计仅覆盖命名空间 \(s.profile.namespace)")
            }
            if let updated = listing.updated, !s.isOnline || !listing.error.isEmpty {
                Text("快照 " + clockStamp(updated)).monospacedDigit().foregroundStyle(.secondary)
            }
            Spacer(minLength: 2)
            HStack(spacing: 4) {
                TextField(byNode ? "筛选节点" : "筛选命名空间", text: search)
                    .textFieldStyle(.plain).focused($focused)
                if !listing.search.isEmpty {
                    Button {
                        search.wrappedValue = ""
                    } label: {
                        Image(systemName: "xmark").font(.system(size: 10)).frame(width: 14, height: 16)
                    }.buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("清空筛选")
                }
            }
            .padding(.horizontal, 6).frame(minWidth: 108, idealWidth: 160, maxWidth: 190, minHeight: 22)
            .overlay(Rectangle().strokeBorder(focused ? Color.accentColor : Color.line).allowsHitTesting(false))
            if loading != nil {
                ProgressView().controlSize(.mini).frame(width: 22, height: 22)
            } else {
                Button {
                    refresh = UUID()
                } label: {
                    Image(systemName: "arrow.clockwise").font(.system(size: 12))
                        .frame(width: 22, height: 22).contentShape(Rectangle())
                }
                .buttonStyle(.plain).disabled(!s.isOnline).accessibilityLabel("刷新列表")
                .help(listing.updated.map { "刷新列表 · 上次更新 " + clockStamp($0) } ?? "刷新列表")
            }
        }
        .font(.system(size: 11)).lineLimit(1).padding(.horizontal, 12).frame(height: 36)
    }

    private func emptyState(searching: Bool, page: ResourceListing, fallback: Bool) -> some View {
        let message: String
        if loading != nil && page.updated == nil {
            message = "正在读取列表…"
        } else if searching {
            message = "没有匹配结果"
        } else if fallback || page.updated == nil {
            message = "暂无可用数据"
        } else {
            message = byNode ? "暂无节点" : "暂无命名空间"
        }
        return Text(message).font(.system(size: 12)).foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func openPods(_ name: String) {
        guard store.selection == s.id, s.selectedTab == nil else { return }
        let scope = s.profile.namespace
        guard byNode || scope.isEmpty || scope == name else { return }
        s.node = byNode ? name : ""
        s.setPodNamespaces(byNode ? [] : [name])
        s.search = ""
        s.selected = nil
        s.route = .pods
    }

    @MainActor
    private func load(_ key: DirectoryRequest) async {
        guard key.online, let rpc = store.rpc else {
            loading = nil
            return
        }
        let token = UUID()
        loading = token
        defer { if loading == token { loading = nil } }
        let profile = s.profile
        let result: DirectoryReply
        do {
            result = try await DirectoryReply.fetch(rpc, profile: profile, route: key.route)
        } catch {
            guard !Task.isCancelled else { return }
            result = DirectoryReply(items: [], error: "读取列表失败，请稍后刷新。", stage: "rpc")
        }
        // Ignore delayed responses after a profile replacement, tab change or reconnect.
        guard !Task.isCancelled, loading == token, request == key, store.selection == key.id,
            s.selectedTab == nil, s.profile == profile, store.rpc === rpc
        else { return }
        var next = listing
        next.error = result.error
        next.stage = result.stage
        if result.error.isEmpty {
            next.items = result.items
            next.updated = Date()
        } else if result.stage == "rbac" || result.stage == "auth" {
            next.items = []
            next.updated = nil
            if result.stage == "auth" {
                s.clearSensitiveSnapshots()
                return
            }
        }
        s.directory[key.route] = next
    }
}

private struct DirectoryTable: View {
    let rows: [ResourceRow], counts: [String: Int], nodes: Bool, scope: String, fallback: Bool
    let pods: (String) -> Void
    let nodeAvailable: (ResourceRow) -> Bool
    let terminal, sshTerminal, configureSSH: (ResourceRow) -> Void
    @LocalState private var hovered: String?

    var body: some View {
        GeometryReader { geo in
            let wide = geo.size.width >= 860
            VStack(spacing: 0) {
                columns(nil, wide: wide, scopedOut: false)
                    .font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary).frame(height: 23)
                Divider()
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(rows) { row in
                            let scopedOut = !nodes && !scope.isEmpty && scope != row.name
                            let canOpenTerminal = nodeAvailable(row)
                            let content = columns(row, wide: wide, scopedOut: scopedOut)
                                .overlay(alignment: .leading) {
                                    if canOpenTerminal {
                                        Image(systemName: "terminal").font(.system(size: 10))
                                            .foregroundStyle(.secondary).padding(.leading, 12)
                                            .allowsHitTesting(false)
                                    }
                                }
                                .font(.system(size: 12)).frame(height: 25)
                                .contentShape(Rectangle())
                            Button {
                                if canOpenTerminal { terminal(row) } else { pods(row.name) }
                            } label: {
                                content.background(
                                    hovered == row.name ? Color.accentColor.opacity(0.07) : Color.clear)
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("directory.row." + row.name)
                            .disabled(scopedOut)
                            .onHover { inside in hovered = inside ? row.name : nil }
                            .help(
                                scopedOut
                                    ? "当前连接仅订阅 \(scope) 的 Pod"
                                    : canOpenTerminal
                                        ? "通过 Kubernetes 在 \(row.name) 启动临时特权调试 Pod 并打开节点 Shell"
                                        : "查看 \(row.name) 中的 Pod"
                            )
                            .contextMenu {
                                if canOpenTerminal {
                                    Button("打开节点 Shell") { terminal(row) }
                                    Button("节点 SSH 终端") { sshTerminal(row) }
                                    Button("配置 SSH 目标…") { configureSSH(row) }
                                }
                                Button("查看 Pods") { pods(row.name) }.disabled(scopedOut)
                                Button("复制名称") {
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(row.name, forType: .string)
                                }
                            }
                            Divider()
                        }
                    }
                }
            }
        }
    }

    private func columns(_ row: ResourceRow?, wide: Bool, scopedOut: Bool) -> some View {
        HStack(spacing: 8) {
            Text(row?.name ?? "Name").truncationMode(.middle).padding(.leading, nodes && !fallback ? 18 : 0)
                .frame(maxWidth: .infinity, alignment: .leading)
            if !fallback {
                if nodes {
                    field("IP", row?.ip, width: 108)
                }
                Group {
                    if let row {
                        status(row.status)
                    } else {
                        Text("Status")
                    }
                }.frame(width: 114, alignment: .leading)
                if nodes {
                    field("Roles", row?.roles, width: 96)
                    field("Version", row?.version, width: 72)
                    if wide { field("OS", row?.os, width: 134) }
                }
            }
            Text(row.map { scopedOut ? "—" : String(counts[$0.name, default: 0]) } ?? "Pods")
                .monospacedDigit().frame(width: 44, alignment: .trailing)
            if !fallback {
                Text(row?.age ?? "Age").monospacedDigit().foregroundStyle(.secondary)
                    .frame(width: 40, alignment: .trailing)
            }
        }.lineLimit(1).padding(.horizontal, 12)
    }

    private func field(_ title: String, _ value: String?, width: CGFloat) -> some View {
        Text(value.map { $0.isEmpty ? "—" : $0 } ?? title)
            .frame(width: width, alignment: .leading).help(value ?? title)
    }

    private func status(_ text: String) -> some View {
        let short = text.replacingOccurrences(of: ", SchedulingDisabled", with: " · 暂停调度")
        let tint = ["Ready", "Active"].contains(text) ? Color.khGreen : Color.khOrange
        return Text(short).foregroundStyle(tint).help(text)
    }
}

private struct NodeSSHSetup: Identifiable {
    let id = UUID()
    let node: ResourceRow
    let origin: NodeTerminalOrigin
    let target: NodeSSHTarget?
}

private struct NodeSSHSheet: View {
    let setup: NodeSSHSetup
    let save: (NodeSSHTarget?) -> Void
    @Environment(\.dismiss) private var dismiss
    @LocalState private var target: NodeSSHTarget

    init(setup: NodeSSHSetup, save: @escaping (NodeSSHTarget?) -> Void) {
        self.setup = setup
        self.save = save
        _target = LocalState(initialValue: setup.target ?? NodeSSHTarget())
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("配置节点 SSH", systemImage: "terminal").font(.headline)
            Text("\(setup.origin.profile.name) / \(setup.node.name)").foregroundStyle(.secondary)
            TextField("已授权的 SSH Host 别名", text: $target.host)
            HStack {
                TextField("SSH 配置文件（可选）", text: $target.configPath)
                Button("选择…") {
                    let picker = NSOpenPanel()
                    picker.canChooseDirectories = false
                    picker.canChooseFiles = true
                    picker.showsHiddenFiles = true
                    if picker.runModal() == .OK, let url = picker.url { target.configPath = url.path }
                }
            }
            Text("首次连接前，请核验目标主机指纹并写入 SSH 的 known_hosts。")
                .font(.callout).foregroundStyle(.secondary)
            HStack {
                if setup.target != nil {
                    Button("移除目标") {
                        dismiss()
                        save(nil)
                    }
                }
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存并连接") {
                    dismiss()
                    save(target)
                }
                .keyboardShortcut(.defaultAction).disabled(!target.valid)
            }
        }.padding(22).frame(width: 472)
    }
}
