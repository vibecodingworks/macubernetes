import AppKit
import SwiftUI
import Transport

extension Route {
    fileprivate var clusterList: Bool { CatalogScope.clusterWide(rawValue.lowercased()) }
}

private struct CatalogRequest: Equatable {
    let id: String
    let generation, access: UUID
    let route: Route
    let namespaces: [String]
    let online: Bool
    let engine: ObjectIdentifier?
    let refresh: UUID
    let revision: UUID?
    let pin: String?
}

struct CatalogBrowser: View {
    @ObservedObject var store: Workspace
    @Binding var s: Session
    let open: (CatalogItem) -> Void
    @LocalState private var refresh = UUID()
    @LocalState private var loading: UUID?
    @LocalState private var failedPin: CatalogRequest?
    @FocusState private var focused: Bool

    private var scope: NamespaceListScope {
        NamespaceListScope(profile: s.profile, selection: s.resourceNamespaces, clusterWide: s.route.clusterList)
    }
    private var page: CatalogListing {
        var listing = s.catalog[s.route] ?? CatalogListing()
        listing.selectScopes(scope.requests, newestFirst: s.route == .events)
        return listing
    }
    private var definitions: Bool { s.route == .customresourcedefinitions }
    private var restricted: Bool { s.route.clusterList && !definitions && !s.profile.namespace.isEmpty }
    private var canShowYAML: Bool { !definitions || s.profile.namespace.isEmpty }
    private var request: CatalogRequest {
        CatalogRequest(
            id: s.id, generation: s.connectionEpoch, access: s.accessEpoch,
            route: s.route, namespaces: scope.requests,
            online: s.isOnline, engine: store.rpc.map(ObjectIdentifier.init), refresh: refresh,
            revision: page.revision, pin: definitions ? s.customResourcePin : nil)
    }

    private func binding<Value: Equatable>(_ path: WritableKeyPath<CatalogListing, Value>) -> Binding<
        Value
    > {
        let origin = request
        return Binding(
            get: { page[keyPath: path] },
            set: { value in
                guard request == origin, s.id == store.selection, s.currentDocument == nil else { return }
                var listing = page
                guard listing[keyPath: path] != value else { return }
                listing[keyPath: path] = value
                s.catalog[origin.route] = listing
            })
    }

    var body: some View {
        if definitions, let listing = s.customResources {
            CustomResourceBrowser(store: store, s: $s, definition: listing.definition)
                .id(listing.definition)
        } else if definitions, let name = s.customResourcePin {
            pinned(name)
        } else {
            catalog
        }
    }

    private func pinned(_ name: String) -> some View {
        let key = request
        let failed = failedPin == key
        let message: String
        if !key.online {
            message = "连接后读取实例"
        } else if failed {
            message = page.error.isEmpty ? "此连接中没有可用的定义 \(name)。" : page.error
        } else {
            message = "正在查找自定义资源定义…"
        }
        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button {
                    if request == key, store.selection == s.id { s.closeCustomResourceList() }
                } label: {
                    Label("CRD", systemImage: "chevron.left")
                }.controlSize(.small).accessibilityLabel("返回自定义资源定义")
                Text(verbatim: name).font(.system(size: 13, weight: .medium)).truncationMode(.middle)
                    .lineLimit(1).help(name)
                Spacer()
                IconAction("arrow.clockwise", "刷新实例列表") { refresh = UUID() }
                    .disabled(!key.online || loading != nil)
            }.padding(.horizontal, 12).frame(height: 36)
            Divider()
            VStack(spacing: 8) {
                if key.online && !failed { ProgressView().controlSize(.small) }
                Text(message).foregroundStyle(.secondary).textSelection(.enabled)
            }.font(.callout).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .task(id: key) { await load(key) }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("MacubernetesDirectoryRefresh"))) {
            _ in
            if request == key && key.online { refresh = UUID() }
        }
    }

    private var catalog: some View {
        let key = request
        let listing = page
        return VStack(spacing: 0) {
            toolbar(listing)
            if !restricted && (!listing.error.isEmpty || ["auth", "rbac"].contains(listing.stage)) {
                notice(listing)
            }
            Divider()
            if restricted {
                Label("此连接限定了命名空间，无法读取集群级资源。", systemImage: "lock")
                    .font(.system(size: 12)).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if listing.filtered.isEmpty {
                empty(listing)
            } else {
                CatalogTable(
                    route: key.route, rows: listing.filtered, selected: binding(\.selected),
                    online: key.online, canShowYAML: canShowYAML,
                    canBrowse: { item in s.currentCustomDefinition(name: item.name, uid: item.uid) != nil },
                    pins: store.customResourcePins[s.id] ?? [],
                    togglePin: { item in
                        guard request == key, store.selection == s.id,
                            let definition = s.currentCustomDefinition(name: item.name, uid: item.uid)
                        else { return }
                        store.toggleCustomResourcePin(definition)
                    },
                    browse: { id in
                        guard request == key else { return }
                        showInstances(id)
                    },
                    copy: { id in
                        guard request == key, store.selection == s.id, s.isOnline, s.currentDocument == nil,
                            let item = page.filtered.first(where: { $0.id == id })
                        else { return }
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(
                            item.namespace.isEmpty ? item.name : "\(item.namespace)/\(item.name)", forType: .string)
                    },
                    open: { id in
                        guard request == key else { return }
                        showYAML(id)
                    }
                ).id([key.id, key.route.rawValue] + key.namespaces)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("MacubernetesSearch"))) {
            _ in
            focused = true
        }
        .onReceive(
            NotificationCenter.default.publisher(for: Notification.Name("MacubernetesDirectoryRefresh"))
        ) {
            _ in
            if s.isOnline && !restricted { refresh = UUID() }
        }
        .task(id: key) {
            guard !restricted else { return }
            repeat {
                await load(key)
                // Only the active metrics page refreshes automatically. Don't poll
                // an unavailable metrics-server or repeatedly prompt for credentials.
                guard key.route == .podmetrics, key.online, key == request, page.updated != nil,
                    page.error.isEmpty, store.selection == key.id, s.currentDocument == nil
                else { return }
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
            } while !Task.isCancelled
        }
    }

    private func toolbar(_ listing: CatalogListing) -> some View {
        HStack(spacing: 8) {
            Text(s.route.navigatorTitle).font(.system(size: 13, weight: .medium)).help(s.route.rawValue)
            if !restricted && listing.updated != nil {
                Text("\(listing.filtered.count)").monospacedDigit().foregroundStyle(.secondary)
                    .help("共 \(listing.items.count) 项")
            }
            namespacePicker(listing)
            if !restricted, let updated = listing.updated, !s.isOnline || !listing.error.isEmpty {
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
            .overlay(
                Rectangle().strokeBorder(focused ? Color.accentColor : Color.line).allowsHitTesting(false))
            if s.route == .podmetrics {
                if let date = listing.updated, s.isOnline, listing.error.isEmpty {
                    Text(clockStamp(date)).monospacedDigit().foregroundStyle(.secondary)
                        .help("此页每 30 秒更新一次。采样时间由 metrics-server 提供。")
                }
            } else {
                if definitions {
                    let definition = listing.filtered.first(where: { $0.id == listing.selected }).flatMap {
                        s.currentCustomDefinition(name: $0.name, uid: $0.uid)
                    }
                    Button {
                        if let id = listing.selected { showInstances(id) }
                    } label: {
                        Label("浏览实例", systemImage: "list.bullet.rectangle")
                    }
                    .controlSize(.small).disabled(definition == nil)
                    .accessibilityIdentifier("custom.definition.instances")
                    .help("选择已就绪的定义后浏览实例，也可双击定义行")
                    let pinned = definition.map { store.isCustomResourcePinned($0.name, in: s.id) } ?? false
                    ResourcePinButton(pinned: pinned) {
                        guard let definition else { return }
                        store.toggleCustomResourcePin(definition)
                    }.disabled(definition == nil).accessibilityIdentifier("custom.definition.pin")
                }
                if canShowYAML {
                    Button {
                        if let id = listing.selected { showYAML(id) }
                    } label: {
                        Label(
                            s.route == .configmaps ? "查看数据" : "YAML",
                            systemImage: s.route == .configmaps ? "list.bullet.rectangle" : "doc.text"
                        ).labelStyle(.titleAndIcon)
                    }
                    .controlSize(.small).disabled(restricted || !s.isOnline || listing.selected == nil)
                    .accessibilityIdentifier("catalog.yaml")
                    .help(s.isOnline ? "选择资源后打开详情，也可双击列表行" : "恢复连接后可读取详情")
                }
            }
            if loading != nil {
                ProgressView().controlSize(.mini).frame(width: 22, height: 22)
            } else {
                Button {
                    refresh = UUID()
                } label: {
                    Image(systemName: "arrow.clockwise").font(.system(size: 12))
                        .frame(width: 22, height: 22).contentShape(Rectangle())
                }
                .buttonStyle(.plain).disabled(restricted || !s.isOnline).accessibilityLabel("刷新列表")
                .help(listing.updated.map { "刷新列表 · 上次更新 " + clockStamp($0) } ?? "刷新列表")
            }
        }
        .font(.system(size: 11)).lineLimit(1).padding(.horizontal, 12).frame(height: 36)
    }

    @ViewBuilder
    private func namespacePicker(_ listing: CatalogListing) -> some View {
        if s.route.clusterList {
            Text("集群级").foregroundStyle(.secondary)
        } else if !s.profile.namespace.isEmpty {
            Text(s.profile.namespace).foregroundStyle(.secondary).truncationMode(.middle)
                .help("此连接仅访问命名空间 " + s.profile.namespace)
        } else {
            let origin = request
            let options = Set(s.resourceNamespaceOptions).union(listing.namespaces).sorted()
            ResourceNamespacePicker(
                options: options,
                selection: Binding(
                    get: { s.resourceNamespaces },
                    set: { value in
                        guard s.id == origin.id, s.route == origin.route, s.accessEpoch == origin.access,
                            s.connectionEpoch == origin.generation, store.selection == s.id,
                            s.currentDocument == nil
                        else { return }
                        s.setResourceNamespaces(value)
                    }),
                loadOptions: { await store.loadResourceNamespaces(in: s, route: origin.route) },
                accessibilityID: "catalog.namespaces", allowsManualEntry: s.isOnline
            ).id([origin.id, origin.route.rawValue, origin.access.uuidString, origin.generation.uuidString])
        }
    }

    private func notice(_ listing: CatalogListing) -> some View {
        let denied = ["auth", "rbac"].contains(listing.stage)
        let message: String
        if listing.scopes.count > 1 {
            message = listing.error
        } else if listing.stage == "rbac" && (s.route.clusterList || s.route == .podmetrics) {
            message = listing.error.isEmpty ? "当前身份缺少列出此类资源的权限。" : listing.error
        } else if listing.stage == "rbac" {
            message =
                listing.scopes == [""] && s.profile.namespace.isEmpty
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
        guard s.route != .podmetrics, !restricted, canShowYAML, s.isOnline, store.selection == s.id,
            s.currentDocument == nil,
            let item = page.filtered.first(where: { $0.id == id })
        else { return }
        binding(\.selected).wrappedValue = id
        open(item)
    }

    private func showInstances(_ id: String) {
        guard definitions, store.selection == s.id, s.currentDocument == nil, s.customResources == nil,
            let item = page.filtered.first(where: { $0.id == id }),
            let definition = s.currentCustomDefinition(name: item.name, uid: item.uid)
        else { return }
        binding(\.selected).wrappedValue = id
        s.openCustomResources(definition)
    }

    @MainActor
    private func load(_ key: CatalogRequest) async {
        guard request == key, !Task.isCancelled, store.selection == key.id, s.currentDocument == nil else { return }
        if s.catalog[key.route]?.scopes != key.namespaces { s.catalog[key.route] = page }
        guard key.online, let rpc = store.rpc else {
            loading = nil
            return
        }
        let token = UUID()
        loading = token
        defer { if loading == token { loading = nil } }
        let profile = s.profile
        let listScope = scope
        let resource = key.route.rawValue.lowercased()
        let responses = await readNamespaceList(scope: listScope, stopWhen: { $0.stage == "auth" }) { namespace in
            try await CatalogResponse.fetch(rpc, profile: profile, resource: resource, namespace: namespace)
        }
        guard !Task.isCancelled, loading == token, request == key, store.selection == key.id,
            s.currentDocument == nil, s.profile == profile, store.rpc === rpc
        else { return }
        if responses.contains(where: { (try? $0.result.get().stage) == "auth" }) {
            s.clearSensitiveSnapshots()
            return
        }
        var next = page
        next.accept(responses, newestFirst: key.route == .events)
        s.catalog[key.route] = next
        if let name = key.pin {
            let fresh = responses.first(where: { $0.namespace.isEmpty }).flatMap { try? $0.result.get() }
            if let item = fresh?.snapshot?.items.first(where: { $0.name == name }),
                let definition = s.currentCustomDefinition(name: name, uid: item.uid)
            {
                s.openCustomResources(definition)
            } else {
                failedPin = key
            }
        }
    }
}

private struct CatalogTable: View {
    let route: Route
    let rows: [CatalogItem]
    @Binding var selected: String?
    let online: Bool
    let canShowYAML: Bool
    let canBrowse: (CatalogItem) -> Bool
    let pins: [String]
    let togglePin: (CatalogItem) -> Void
    let browse: (String) -> Void
    let copy: (String) -> Void
    let open: (String) -> Void

    private var headings: (status: String, ready: String, detail: String) {
        switch route {
        case .podmetrics: return ("CPU", "Memory", "Window · Containers")
        case .configmaps: return ("Mode", "Keys", "Key names")
        case .persistentvolumeclaims: return ("Status", "Capacity", "Storage class · Access · Volume")
        case .persistentvolumes:
            return ("Status", "Capacity", "Storage class · Access · Claim · Reclaim")
        case .storageclasses: return ("Reclaim", "Binding mode", "Provisioner")
        case .roles, .clusterroles: return ("Rules", "Verbs", "Resources")
        case .rolebindings, .clusterrolebindings: return ("Kind", "Subjects", "Role reference")
        case .customresourcedefinitions: return ("Status", "Scope", "Kind · Group · Served versions")
        case .services: return ("Type", "Ports", "Address")
        case .ingresses: return ("Class", "Address", "Hosts")
        case .events: return ("Type", "Count", "Object · Reason · Message")
        case .jobs: return ("Status", "Succeeded", "Images")
        case .cronjobs: return ("Status", "Active", "Schedule")
        default: return ("Status", "Ready", "Images")
        }
    }

    private var hasStatus: Bool {
        switch route {
        case .deployments, .statefulsets, .daemonsets, .replicasets, .jobs, .cronjobs, .events,
            .persistentvolumes, .persistentvolumeclaims, .customresourcedefinitions:
            return true
        default: return false
        }
    }

    var body: some View {
        let labels = headings
        let wide = [
            Route.services, .ingresses, .storageclasses, .roles, .clusterroles,
            .customresourcedefinitions,
        ]
        .contains(route)
        Table(rows, selection: $selected) {
            TableColumn("Name") { item in
                Text(item.name).truncationMode(.middle).help(item.name)
            }.width(min: 136, ideal: 215)
            if !route.clusterList {
                TableColumn("Namespace") { item in
                    Text(item.namespace).help(item.namespace)
                }.width(min: 84, ideal: 108, max: 200)
            }
            TableColumn(labels.status) { item in
                if hasStatus {
                    ResourceStatusLabel(item.status)
                } else {
                    Text(value(item.status)).foregroundStyle(item.status.isEmpty ? .secondary : .primary)
                        .monospacedDigit().help(item.status)
                }
            }.width(min: hasStatus ? 98 : 80, ideal: hasStatus ? 115 : 94, max: 164)
            TableColumn(labels.ready) { item in
                CatalogCount(route: route, item: item)
            }.width(min: wide ? 88 : 60, ideal: wide ? 135 : 85, max: wide ? 240 : 160)
            TableColumn(labels.detail) { item in
                Text(value(item.detail)).foregroundStyle(.secondary).help(item.detail)
            }.width(min: 120, ideal: route == .events ? 360 : 205)
            TableColumn(route == .podmetrics ? "Sample" : "Age") { item in
                Text(item.age).monospacedDigit().foregroundStyle(.secondary)
            }.width(min: 43, ideal: 49, max: 70)
        }
        .tableStyle(.inset(alternatesRowBackgrounds: false))
        .font(.system(size: 12)).lineLimit(1).environment(\.defaultMinListRowHeight, 24)
        .contextMenu(forSelectionType: String.self) { ids in
            if let id = ids.first, let item = rows.first(where: { $0.id == id }) {
                if route == .customresourcedefinitions {
                    Button("浏览实例") { browse(id) }.disabled(!canBrowse(item))
                    let pinned = pins.contains(item.name)
                    Button(pinned ? "取消固定" : "固定到扩展", systemImage: pinned ? "pin.slash" : "pin") {
                        togglePin(item)
                    }.disabled(!canBrowse(item))
                }
                if route != .podmetrics && canShowYAML {
                    Button(route == .configmaps ? "查看数据" : "查看 YAML") { open(id) }.disabled(!online)
                }
                Button(item.namespace.isEmpty ? "复制名称" : "复制命名空间和名称") { copy(id) }.disabled(!online)
            }
        } primaryAction: { ids in
            if online, let id = ids.first {
                if route == .customresourcedefinitions {
                    browse(id)
                } else if route != .podmetrics && canShowYAML {
                    open(id)
                }
            }
        }
    }

    private func value(_ text: String) -> String { text.isEmpty ? "—" : text }
}

private struct CatalogCount: View {
    let route: Route
    let item: CatalogItem
    @Environment(\.backgroundProminence) private var prominence
    @Environment(\.workspaceTheme) private var theme

    private func ink(_ tone: PodHealth) -> Color {
        prominence == .increased ? Color.primary : Color(nsColor: tone.ink(in: theme))
    }

    // Only workload rows have a numerator and target. A Service port or a storage
    // quantity must stay plain text, even if it contains a slash.
    private var progress: (value: CGFloat, tone: PodHealth)? {
        switch route {
        case .deployments, .statefulsets, .daemonsets, .replicasets, .jobs: break
        default: return nil
        }
        let count = item.ready
        guard let slash = count.firstIndex(of: "/"), let have = Int(count[..<slash]), have >= 0,
            let target = Int(count[count.index(after: slash)...]), target > 0
        else { return nil }
        let tone: PodHealth
        switch item.status {
        case "Degraded", "Failed": tone = .failed
        case "Complete", "Running": tone = .complete
        case "Ready", "Progressing":
            tone = have < target ? .unready : (have == target ? .healthy : .starting)
        default: return nil
        }
        return (min(1, CGFloat(have) / CGFloat(target)), tone)
    }

    var body: some View {
        let text = Text(verbatim: item.ready.isEmpty ? "—" : item.ready).monospacedDigit()
        Group {
            if let progress {
                let color = ink(progress.tone)
                let count = text.foregroundStyle(progress.tone.needsAttention ? color : Color.primary)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 5) {
                        count
                        Capsule().fill(Color.primary.opacity(0.12))
                            .overlay {
                                Capsule().fill(color).scaleEffect(x: progress.value, y: 1, anchor: .leading)
                            }
                            .frame(width: 28, height: 4).accessibilityHidden(true)
                    }
                    count
                }
            } else if route == .events, item.status == "Warning", !item.ready.isEmpty {
                text.fontWeight(.medium).foregroundStyle(ink(.unready))
            } else {
                text.foregroundStyle(item.ready.isEmpty ? .secondary : .primary)
            }
        }
        .help(item.ready)
    }
}
