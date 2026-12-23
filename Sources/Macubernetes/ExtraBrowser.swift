import AppKit
import SwiftUI
import Transport

private struct ExtraPageKey: Hashable {
    let session: String
    let generation: UUID
    let route: Route
    let online: Bool
    let engine: ObjectIdentifier?
}

struct RevealID: Hashable {
    let uid: String
    let accessEpoch: UUID
    let request = UUID()

    func matches(_ selection: String?, epoch: UUID) -> Bool {
        selection == uid && epoch == accessEpoch
    }
}

struct ExtraBrowser: View {
    @ObservedObject var store: Workspace
    @Binding var s: Session
    @LocalState private var editor: OpaqueEditor?
    @LocalState private var reloadID = UUID()

    var body: some View {
        let identity = ExtraPageKey(
            session: s.id, generation: s.connectionEpoch, route: s.route,
            online: s.isOnline, engine: store.rpc.map(ObjectIdentifier.init))
        ExtraPage(store: store, s: $s, identity: identity, editor: $editor, reloadID: reloadID)
            .id(identity)
            .sheet(item: $editor, onDismiss: { reloadID = UUID() }) { model in
                OpaqueSheet(model: model, store: store)
            }
            .onChange(of: identity) { _, _ in editor?.validate() }
            .onChange(of: s.accessEpoch) { _, _ in editor?.validate() }
            .onChange(of: store.selection) { _, _ in editor?.validate() }
            .onDisappear { editor?.invalidate() }
    }
}

private struct ExtraPage: View {
    @ObservedObject var store: Workspace
    @Binding var s: Session
    let identity: ExtraPageKey
    @Binding var editor: OpaqueEditor?
    let reloadID: UUID
    @LocalState private var listing = ExtraListing()
    @LocalState private var listingEpoch: UUID?
    @LocalState private var listingScope: NamespaceListScope?
    @LocalState private var seenNamespaces = Set<String>()
    @LocalState private var search = ""
    @LocalState private var selection: String?
    @LocalState private var loading = false
    @LocalState private var refresh = UUID()
    @LocalState private var revealID: RevealID?
    @FocusState private var focused: Bool

    private var helm: Bool { identity.route == .helm }
    private var scope: NamespaceListScope {
        NamespaceListScope(profile: s.profile, selection: s.resourceNamespaces)
    }
    private var canShowListing: Bool { listingEpoch == s.accessEpoch && listingScope == scope }
    private var creationNamespace: String {
        if !s.profile.namespace.isEmpty { return s.profile.namespace }
        return s.resourceNamespaces.count == 1 ? s.resourceNamespaces.first ?? "" : ""
    }

    private var current: Bool {
        s.isOnline && s.id == identity.session && store.selection == identity.session
            && identity.generation == s.connectionEpoch && s.route == identity.route
            && s.selectedTab == nil
            && store.rpc.map(ObjectIdentifier.init) == identity.engine
    }
    private var selected: ExtraMetadata? {
        guard canShowListing, let selection else { return nil }
        return listing.latest.first { $0.uid == selection }
    }

    var body: some View {
        let term = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let rows = canShowListing ? listing.latest.filter { $0.matches(term) } : []
        let token = refresh
        let requestedScope = scope
        VStack(spacing: 0) {
            toolbar(rows.count)
            if !listing.error.isEmpty {
                Label(listing.error, systemImage: "lock").font(.system(size: 12))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12).padding(.bottom, 7).foregroundStyle(.secondary)
            }
            Divider()
            if !current || rows.isEmpty {
                empty(searching: !term.isEmpty)
            } else {
                let epoch = s.accessEpoch
                ExtraTable(rows: rows, helm: helm, selected: $selection) { item, action in
                    guard current, !loading, token == refresh, requestedScope == scope, listingScope == scope,
                        listingEpoch == epoch,
                        s.accessEpoch == epoch,
                        listing.latest.contains(where: {
                            $0.uid == item.uid && $0.name == item.name && $0.namespace == item.namespace
                        })
                    else { return }
                    switch action {
                    case .history: selection = item.uid
                    case .copyName, .copyPath:
                        let name = helm ? item.group : item.name
                        let value = action == .copyPath ? item.namespace + "/" + name : name
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(value, forType: .string)
                    }
                }
                if let item = selected {
                    if helm {
                        history(item)
                    } else if let id = revealID, id.matches(item.uid, epoch: s.accessEpoch), !item.helm,
                        let rpc = store.rpc
                    {
                        Divider()
                        SecretPanel(
                            item: item, client: rpc, profile: s.profile,
                            authorized: {
                                current && listingScope == scope && id.matches(selection, epoch: s.accessEpoch)
                                    && revealID == id
                                    && NSApp.isActive
                                    && NSApp.keyWindow != nil
                            },
                            close: { if revealID == id { hide() } },
                            denied: { stage, message in
                                guard current && revealID == id else { return }
                                hide()
                                if stage == "auth" { s.clearSensitiveSnapshots() }
                                if ["auth", "rbac", "stale"].contains(stage) {
                                    selection = nil
                                    listing = ExtraListing(error: message, stage: stage)
                                } else {
                                    listing.error = message
                                }
                            }
                        )
                        .id(id).frame(height: 156)
                    }
                }
            }
        }
        .task(id: token) { await fetch(token, requestedScope: requestedScope) }
        .onChange(of: s.accessEpoch) { _, _ in
            // A single request can lose authentication while the Pod watch stays online.
            // Invalidate locally without restarting the list task on another 401.
            hide()
            selection = nil
            loading = false
            listingEpoch = nil
            seenNamespaces = []
            let message = listing.stage == "auth" ? listing.error : "访问权限已变化，请刷新列表。"
            listing = ExtraListing(error: message, stage: "auth")
        }
        .onChange(of: reloadID) { _, _ in reload() }
        .onChange(of: selection) { _, next in
            hide()
            if let editor, editor.phase != .invalid, editor.action != .create, editor.uid != next {
                editor.invalidate()
            }
        }
        .onChange(of: search) { _, _ in
            hide()
            if let item = selected, !item.matches(term) { selection = nil }
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("MacubernetesSearch"))) {
            _ in
            guard editor == nil else { return }
            hide()
            focused = true
        }
        .onReceive(
            NotificationCenter.default.publisher(for: Notification.Name("MacubernetesDirectoryRefresh"))
        ) {
            _ in
            guard editor == nil else { return }
            reload()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in
            hide()
        }
        .onReceive(
            NotificationCenter.default.publisher(for: NSApplication.willResignActiveNotification)
        ) { _ in
            hide()
        }
        .onReceive(
            NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.willSleepNotification)
        ) { _ in
            hide()
        }
        .onReceive(
            NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.screensDidSleepNotification)
        ) {
            _ in hide()
        }
        .onReceive(
            NSWorkspace.shared.notificationCenter.publisher(
                for: NSWorkspace.sessionDidResignActiveNotification)
        ) { _ in hide() }
        .onDisappear { hide() }
    }

    private func hide() { revealID = nil }

    private func manage(_ action: OpaqueAction) {
        guard current, !helm, editor == nil, !loading else { return }
        hide()
        let item = action == .create ? nil : selected
        editor = OpaqueEditor(
            store: store, action: action, scope: item?.namespace ?? creationNamespace, item: item)
    }

    private var management: some View {
        let allowed = selected.map(OpaqueEditor.mayManage) ?? false
        return Menu {
            Button {
                manage(.create)
            } label: {
                Label("新建 Opaque Secret…", systemImage: "plus")
            }
            .disabled(OpaqueEditor.protectedSpace(creationNamespace))
            Divider()
            Button {
                manage(.edit)
            } label: {
                Label("编辑键…", systemImage: "pencil")
            }
            .disabled(!allowed)
            Button(role: .destructive) {
                manage(.delete)
            } label: {
                Label("删除 Secret…", systemImage: "trash")
            }.disabled(!allowed)
        } label: {
            Label("管理", systemImage: "ellipsis.circle")
        }
        .menuStyle(.borderlessButton).fixedSize()
        .disabled(!current || loading)
        .help("只管理普通 Opaque Secret，提交前需预览和确认")
    }

    private func reload() {
        hide()
        selection = nil
        listingEpoch = nil
        listingScope = nil
        listing = ExtraListing()
        refresh = UUID()
    }

    @MainActor
    private func fetch(_ token: UUID, requestedScope: NamespaceListScope) async {
        guard current, scope == requestedScope, let client = store.rpc else { return }
        let profile = s.profile
        let epoch = s.accessEpoch
        loading = true
        defer { if refresh == token { loading = false } }
        let result: ExtraListing
        do {
            result = try await ExtraListing.read(client, profile: profile, scope: requestedScope, helm: helm)
        } catch {
            result = ExtraListing(error: "未能读取元数据，请稍后刷新。", stage: "rpc")
        }
        guard !Task.isCancelled, current, token == refresh, scope == requestedScope, s.profile == profile,
            epoch == s.accessEpoch, store.rpc === client
        else { return }
        if result.stage == "auth" {
            s.clearSensitiveSnapshots()
            return
        }
        listingEpoch = epoch
        listingScope = requestedScope
        seenNamespaces.formUnion(result.latest.map(\.namespace))
        listing = result
    }

    @ViewBuilder
    private var scopeMenu: some View {
        if !s.profile.namespace.isEmpty {
            Text(s.profile.namespace).foregroundStyle(.secondary).truncationMode(.middle)
                .help("此连接仅访问命名空间 " + s.profile.namespace)
        } else {
            let epoch = s.accessEpoch
            ResourceNamespacePicker(
                options: seenNamespaces.union(s.resourceNamespaceOptions).sorted(),
                selection: Binding(
                    get: { s.resourceNamespaces },
                    set: { namespaces in
                        guard s.id == identity.session, store.selection == s.id, s.route == identity.route,
                            s.selectedTab == nil, s.accessEpoch == epoch, namespaces != s.resourceNamespaces
                        else { return }
                        s.setResourceNamespaces(namespaces)
                        reload()
                    }),
                loadOptions: { await store.loadResourceNamespaces(in: s, route: identity.route) },
                accessibilityID: helm ? "helm.namespaces" : "secrets.namespaces", allowsManualEntry: true
            )
            .id(epoch)
        }
    }

    private func toolbar(_ count: Int) -> some View {
        HStack(spacing: 8) {
            Text(helm ? "Helm Releases" : "Secrets").font(.system(size: 13, weight: .medium))
            if current && !loading && canShowListing {
                Text("\(count)").foregroundStyle(.secondary)
            }
            scopeMenu
            Spacer(minLength: 2)
            TextField(helm ? "筛选发布" : "筛选 Secret", text: $search)
                .textFieldStyle(.roundedBorder).controlSize(.small).focused($focused)
                .frame(minWidth: 95, idealWidth: 150, maxWidth: 175)
            if !helm {
                Button {
                    if revealID != nil {
                        hide()
                    } else if current, let item = selected, !item.helm, NSApp.isActive, NSApp.keyWindow != nil {
                        listing.error = ""
                        revealID = RevealID(uid: item.uid, accessEpoch: s.accessEpoch)
                    }
                } label: {
                    Label(
                        revealID == nil ? "显示内容 15 秒" : "立即隐藏",
                        systemImage: revealID == nil ? "eye" : "eye.slash")
                }
                .controlSize(.small).disabled(!current || loading || selected?.helm != false)
                .help(selected?.helm == true ? "禁止读取 Helm 发布内容" : "仅按需读取所选 Secret，离开窗口即隐藏")
                management
            }
            if loading {
                ProgressView().controlSize(.mini).frame(width: 22, height: 22)
            } else {
                Button {
                    reload()
                } label: {
                    Image(systemName: "arrow.clockwise").font(.system(size: 12)).frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }.buttonStyle(.plain).disabled(!current).accessibilityLabel("刷新列表")
            }
        }.font(.system(size: 11)).lineLimit(1).padding(.horizontal, 12).frame(height: 36)
    }

    private func empty(searching: Bool) -> some View {
        let message: String
        if !current {
            message = "恢复连接后可读取元数据"
        } else if loading {
            message = "正在读取元数据…"
        } else if !listing.error.isEmpty {
            message = "暂无可用元数据"
        } else if searching {
            message = "没有匹配结果"
        } else {
            message = helm ? "当前范围内没有以 Secret 存储的 Helm 发布" : "当前范围内没有 Secret"
        }
        return Text(message).font(.system(size: 12)).foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func history(_ item: ExtraMetadata) -> some View {
        let revisions = listing.history[item.group] ?? []
        return VStack(alignment: .leading, spacing: 0) {
            Divider()
            Text("修订历史 · " + item.group).font(.system(size: 12, weight: .medium))
                .lineLimit(1).padding(.horizontal, 14).frame(height: 28)
            Divider()
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(revisions) { revision in
                        HStack {
                            Text("v\(revision.revision)").monospacedDigit().frame(width: 66, alignment: .leading)
                            Text(revision.status)
                            Spacer()
                            Text(revision.timestamp).monospacedDigit().foregroundStyle(.secondary)
                        }.font(.system(size: 12)).padding(.horizontal, 14).frame(height: 24)
                    }
                }
            }.id(item.uid)
        }.frame(height: min(150, 32 + CGFloat(revisions.count) * 24))
    }
}

private enum ExtraRowAction { case history, copyName, copyPath }

private struct ExtraTable: View {
    let rows: [ExtraMetadata]
    let helm: Bool
    @Binding var selected: String?
    let act: (ExtraMetadata, ExtraRowAction) -> Void

    var body: some View {
        Table(rows, selection: $selected) {
            TableColumn("Name") { item in
                Text(item.name).truncationMode(.middle).help(item.name)
            }.width(min: 145, ideal: 220)
            TableColumn("Namespace", value: \.namespace).width(min: 85, ideal: 125)
            if helm {
                TableColumn("Revision") { item in Text("v\(item.revision)").monospacedDigit() }.width(70)
            }
            TableColumn(helm ? "Status" : "Storage") { item in
                if helm {
                    Text(item.status).foregroundStyle(
                        item.status == "deployed" ? Color.khGreen : item.status == "failed" ? .red : .secondary)
                } else {
                    Text(item.helm ? "Helm · 已保护" : "Secret").foregroundStyle(.secondary)
                }
            }.width(min: 100, ideal: 120)
            TableColumn("Created") { item in
                Text(item.timestamp).monospacedDigit().foregroundStyle(.secondary)
            }.width(min: 125, ideal: 150)
        }.tableStyle(.inset(alternatesRowBackgrounds: false))
            .font(.system(size: 12)).lineLimit(1).environment(\.defaultMinListRowHeight, 24)
            .contextMenu(forSelectionType: String.self) { ids in
                if let id = ids.first, let item = rows.first(where: { $0.uid == id }) {
                    if helm {
                        Button("查看修订历史") { act(item, .history) }
                        Divider()
                    }
                    Button("复制名称") { act(item, .copyName) }
                    Button("复制命名空间和名称") { act(item, .copyPath) }
                }
            }
    }
}

private struct SecretPanel: View {
    let item: ExtraMetadata
    let client: EngineRPC
    let profile: Profile
    let authorized: () -> Bool
    let close: () -> Void
    let denied: (String, String) -> Void
    @LocalState private var fields: [ExplicitReveal.Field]?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(item.group).font(.system(size: 12, weight: .medium)).lineLimit(1)
                Spacer()
                Text("15 秒内自动隐藏，切换窗口立即隐藏").font(.caption).foregroundStyle(.secondary)
            }
            if let fields {
                if fields.isEmpty { Text("此 Secret 没有数据").foregroundStyle(.secondary) }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 9) {
                        ForEach(fields) { field in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(field.key + " · " + field.encoding).font(.caption).foregroundStyle(.secondary)
                                Text(verbatim: field.value).font(.system(size: 12, design: .monospaced))
                                    .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                            }
                        }
                    }
                }
            } else {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 9).privacySensitive()
        .onDisappear { fields = nil }
        .task {
            await ExplicitReveal.display(
                item, client: client, profile: profile,
                authorized: authorized, publish: { fields = $0 }, denied: denied)
            close()
        }
    }
}

extension ExplicitReveal {
    /// The timer starts only when data becomes visible. Cancellation also clears the
    /// panel, even when SwiftUI has already started removing its view hierarchy.
    @MainActor static func display(
        _ item: ExtraMetadata, client: EngineRPC, profile: Profile,
        authorized: () -> Bool, publish: ([Field]?) -> Void, denied: (String, String) -> Void
    ) async {
        guard !Task.isCancelled, authorized() else { return }
        do {
            let result = try await request(item, client: client, profile: profile)
            guard !Task.isCancelled, authorized() else { return }
            guard result.error.isEmpty, result.stage.isEmpty else {
                denied(result.stage, result.error)
                return
            }
            publish(result.values ?? [])
            defer { publish(nil) }
            try await Task.sleep(for: .seconds(15))
        } catch {
            guard !Task.isCancelled, authorized() else { return }
            denied("rpc", "未能读取 Secret，请稍后重新选择。")
        }
    }
}
