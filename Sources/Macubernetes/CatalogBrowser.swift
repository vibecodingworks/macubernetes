import SwiftUI
import Transport

private struct CatalogRequest: Equatable {
    let id: String
    let generation: UUID
    let route: Route
    let namespace: String
    let online: Bool
    let engine: ObjectIdentifier?
    let refresh: UUID
}

struct CatalogBrowser: View {
    @ObservedObject var store: Workspace
    @Binding var s: Session
    let open: (CatalogItem) -> Void
    @LocalState private var refresh = UUID()
    @LocalState private var loading: UUID?
    @LocalState private var enteringScope = false
    @LocalState private var scopeInput = ""
    @FocusState private var focused: Bool

    private var page: CatalogListing { s.catalog[s.route] ?? CatalogListing() }
    private var request: CatalogRequest {
        CatalogRequest(
            id: s.id, generation: s.generation, route: s.route, namespace: page.namespace,
            online: s.isOnline, engine: store.rpc.map(ObjectIdentifier.init), refresh: refresh)
    }

    private func binding<Value: Equatable>(_ path: WritableKeyPath<CatalogListing, Value>) -> Binding<Value> {
        let route = s.route
        let scope = page.namespace
        return Binding(
            get: { (s.catalog[route] ?? CatalogListing())[keyPath: path] },
            set: { value in
                guard route == s.route, scope == page.namespace, s.id == store.selection,
                    s.currentDocument == nil, page[keyPath: path] != value
                else { return }
                s.catalog[route, default: CatalogListing()][keyPath: path] = value
            })
    }

    var body: some View {
        let key = request
        let listing = page
        VStack(spacing: 0) {
            toolbar(listing)
            if !listing.error.isEmpty || ["auth", "rbac"].contains(listing.stage) {
                notice(listing)
            }
            Divider()
            if listing.filtered.isEmpty {
                empty(listing)
            } else {
                CatalogTable(
                    route: key.route, rows: listing.filtered, selected: binding(\.selected), online: key.online,
                    open: { id in
                        guard request == key else { return }
                        showYAML(id)
                    }
                ).id([key.id, key.route.rawValue, key.namespace])
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("MacubernetesSearch"))) { _ in
            focused = true
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("MacubernetesDirectoryRefresh"))) {
            _ in
            if s.isOnline { refresh = UUID() }
        }
        .task(id: key) { await load(key) }
    }

    private func toolbar(_ listing: CatalogListing) -> some View {
        HStack(spacing: 8) {
            Text(s.route.rawValue).font(.system(size: 13, weight: .medium))
            if listing.updated != nil {
                Text("\(listing.filtered.count)").monospacedDigit().foregroundStyle(.secondary)
                    .help("共 \(listing.items.count) 项")
            }
            namespacePicker(listing)
            if let updated = listing.updated, !s.isOnline || !listing.error.isEmpty {
                Text("快照 " + clockStamp(updated)).monospacedDigit().foregroundStyle(.secondary)
            }
            Spacer(minLength: 2)
            HStack(spacing: 4) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("筛选资源", text: binding(\.search))
                    .textFieldStyle(.plain).focused($focused)
                if !listing.search.isEmpty {
                    Button {
                        binding(\.search).wrappedValue = ""
                    } label: {
                        Image(systemName: "xmark").font(.system(size: 10)).frame(width: 14, height: 16)
                    }.buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("清空筛选")
                }
            }
            .padding(.horizontal, 6).frame(minWidth: 95, idealWidth: 156, maxWidth: 190, minHeight: 22)
            .overlay(Rectangle().strokeBorder(focused ? Color.accentColor : Color.line).allowsHitTesting(false))
            Button {
                if let id = listing.selected { showYAML(id) }
            } label: {
                Label("YAML", systemImage: "doc.text").labelStyle(.titleAndIcon)
            }
            .controlSize(.small).disabled(!s.isOnline || listing.selected == nil)
            .help(s.isOnline ? "选择资源后查看 YAML，也可双击列表行" : "恢复连接后可读取 YAML")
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

    @ViewBuilder
    private func namespacePicker(_ listing: CatalogListing) -> some View {
        if !s.profile.namespace.isEmpty {
            Text(s.profile.namespace).foregroundStyle(.secondary).truncationMode(.middle)
                .help("此连接仅访问命名空间 " + s.profile.namespace)
        } else {
            let names = listing.namespaces.union(s.snapshot.namespaces)
                .union(s.directory[.groups]?.items.map(\.name) ?? [])
                .union([listing.namespace]).filter { !$0.isEmpty }.sorted()
            let choice = Binding(get: { page.namespace }, set: setNamespace)
            Menu {
                Picker("命名空间", selection: choice) {
                    Text("全部命名空间").tag("")
                    ForEach(names, id: \.self) { Text($0).tag($0) }
                }.pickerStyle(.inline)
                Divider()
                Button("指定命名空间…") {
                    scopeInput = page.namespace
                    enteringScope = true
                }.disabled(!s.isOnline)
            } label: {
                Text(listing.namespace.isEmpty ? "全部命名空间" : listing.namespace).truncationMode(.middle)
            }
            .menuStyle(.borderlessButton).frame(width: 128)
            .accessibilityLabel("命名空间").help(listing.namespace.isEmpty ? "全部命名空间" : listing.namespace)
            .alert("指定命名空间", isPresented: $enteringScope) {
                TextField("例如 default", text: $scopeInput)
                Button("取消", role: .cancel) {}
                Button("查看") { setNamespace(scopeInput) }.disabled(!validScope)
            } message: {
                Text("只请求该命名空间的资源，适用于没有集群级列表权限的连接。")
            }
        }
    }

    private var validScope: Bool {
        let name = scopeInput.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.utf8.count <= 63
            && name.range(of: "^[a-z0-9]([a-z0-9-]*[a-z0-9])?$", options: .regularExpression) != nil
    }

    private func setNamespace(_ value: String) {
        guard s.profile.namespace.isEmpty else { return }
        s.catalog[s.route, default: CatalogListing()].selectNamespace(
            value.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private func notice(_ listing: CatalogListing) -> some View {
        let denied = ["auth", "rbac"].contains(listing.stage)
        let message: String
        if listing.stage == "rbac" {
            message =
                listing.namespace.isEmpty && s.profile.namespace.isEmpty
                ? "缺少列出 \(s.route.rawValue) 的集群权限。可在上方指定有权限的命名空间。"
                : "当前身份没有列出此命名空间下 \(s.route.rawValue) 的权限。"
        } else if listing.stage == "auth" {
            message = "身份验证失败，已清除本地快照。请检查连接凭据后重试。"
        } else {
            message = listing.error
        }
        return Label(message, systemImage: denied ? "lock" : "exclamationmark.triangle")
            .font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12).padding(.bottom, 7).help(message)
    }

    private func empty(_ listing: CatalogListing) -> some View {
        let text: String
        if listing.updated != nil {
            text = listing.items.isEmpty ? "当前范围内没有 \(s.route.rawValue)" : "没有匹配结果"
        } else if loading != nil {
            text = "正在读取列表…"
        } else if !s.isOnline {
            text = "当前范围暂无离线快照"
        } else if listing.stage == "rbac" || listing.stage == "auth" {
            text = "无法访问此资源列表"
        } else {
            text = listing.error.isEmpty ? "正在读取列表…" : "暂无可用数据"
        }
        return Text(text).font(.system(size: 12)).foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func showYAML(_ id: String) {
        guard s.isOnline, store.selection == s.id, s.currentDocument == nil,
            let item = page.filtered.first(where: { $0.id == id })
        else { return }
        binding(\.selected).wrappedValue = id
        open(item)
    }

    @MainActor
    private func load(_ key: CatalogRequest) async {
        guard request == key, !Task.isCancelled else { return }
        guard key.online, let rpc = store.rpc else {
            loading = nil
            return
        }
        let token = UUID()
        loading = token
        defer { if loading == token { loading = nil } }
        let profile = s.profile
        let response: CatalogResponse
        do {
            response = try await CatalogResponse.fetch(
                rpc, profile: profile, resource: key.route.rawValue.lowercased(), namespace: key.namespace)
        } catch {
            response = CatalogResponse(snapshot: nil, error: "读取列表失败，请稍后刷新。", stage: "rpc")
        }
        guard !Task.isCancelled, loading == token, request == key, store.selection == key.id,
            s.currentDocument == nil, s.profile == profile, store.rpc === rpc
        else { return }
        if response.stage == "auth" { s.clearSensitiveSnapshots() }
        var next = page
        next.selectNamespace(key.namespace)
        next.accept(response)
        s.catalog[key.route] = next
    }
}

private struct CatalogTable: View {
    let route: Route
    let rows: [CatalogItem]
    @Binding var selected: String?
    let online: Bool
    let open: (String) -> Void

    private var headings: (status: String, ready: String, detail: String) {
        switch route {
        case .services: return ("Type", "Ports", "Address")
        case .ingresses: return ("Class", "Address", "Hosts")
        case .events: return ("Type", "Count", "Object · Reason · Message")
        case .jobs: return ("Status", "Succeeded", "Images")
        case .cronjobs: return ("Status", "Active", "Schedule")
        default: return ("Status", "Ready", "Images")
        }
    }

    var body: some View {
        let labels = headings
        let network = route == .services || route == .ingresses
        Table(rows, selection: $selected) {
            TableColumn("Name") { item in
                Text(item.name).truncationMode(.middle).help(item.name)
            }.width(min: 136, ideal: 215)
            TableColumn("Namespace") { item in
                Text(item.namespace).help(item.namespace)
            }.width(min: 84, ideal: 108, max: 200)
            TableColumn(labels.status) { item in
                Text(value(item.status)).foregroundStyle(tint(item.status)).help(item.status)
            }.width(min: 80, ideal: 94, max: 164)
            TableColumn(labels.ready) { item in
                Text(value(item.ready)).monospacedDigit().help(item.ready)
            }.width(min: network ? 88 : 54, ideal: network ? 125 : 72, max: network ? 240 : 110)
            TableColumn(labels.detail) { item in
                Text(value(item.detail)).foregroundStyle(.secondary).help(item.detail)
            }.width(min: 120, ideal: route == .events ? 360 : 205)
            TableColumn("Age") { item in
                Text(item.age).monospacedDigit().foregroundStyle(.secondary)
            }.width(min: 43, ideal: 49, max: 70)
        }
        .tableStyle(.inset(alternatesRowBackgrounds: false))
        .font(.system(size: 12)).lineLimit(1).environment(\.defaultMinListRowHeight, 24)
        .contextMenu(forSelectionType: String.self) { ids in
            if let id = ids.first { Button("查看 YAML") { open(id) }.disabled(!online) }
        } primaryAction: { ids in
            if online, let id = ids.first { open(id) }
        }
    }

    private func value(_ text: String) -> String { text.isEmpty ? "—" : text }
    private func tint(_ text: String) -> Color {
        switch text {
        case "Ready", "Complete", "Running", "Scheduled": return .khGreen
        case "Progressing", "Warning": return .khOrange
        case "Degraded", "Failed": return .red
        case "Paused", "ScaledDown", "Suspended": return .secondary
        default: return .primary
        }
    }
}
