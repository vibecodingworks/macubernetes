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
    let key: String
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
    @LocalState private var inlineEditor: OpaqueEditor?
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
                        let value = action == .copyPath ? item.group : item.name
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(value, forType: .string)
                    }
                }
                if let item = selected {
                    if helm {
                        history(item)
                    } else if item.helm {
                        Divider()
                        Label("Helm 发布记录受保护", systemImage: "lock")
                            .font(.callout).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(14)
                    } else if let rpc = store.rpc {
                        Divider()
                        SecretPanel(
                            item: item, client: rpc, profile: s.profile, accessEpoch: epoch, revealID: $revealID,
                            inlineEditor: inlineEditor,
                            authorized: {
                                current && token == refresh && listingScope == scope && listingEpoch == epoch
                                    && selection == item.uid && s.accessEpoch == epoch
                            },
                            edit: { startInlineEdit(item, target: $0) },
                            endEdit: { inlineEditor = nil },
                            denied: { stage in
                                guard current, token == refresh, listingScope == scope,
                                    selection == item.uid, s.accessEpoch == epoch
                                else { return }
                                hide()
                                if stage == "auth" { s.clearSensitiveSnapshots() }
                            }
                        )
                        .id(item.uid).frame(minHeight: 160, idealHeight: 220, maxHeight: 280)
                    }
                }
            }
        }
        .task(id: token) { await fetch(token, requestedScope: requestedScope) }
        .onChange(of: s.accessEpoch) { _, _ in
            // A single request can lose authentication while the Pod watch stays online.
            // Invalidate locally without restarting the list task on another 401.
            hide()
            detachInlineEditor()
            selection = nil
            loading = false
            listingEpoch = nil
            seenNamespaces = []
            let message = listing.stage == "auth" ? listing.error : "访问权限已变化，请刷新列表。"
            listing = ExtraListing(error: message, stage: "auth")
        }
        .onChange(of: reloadID) { _, _ in reload(keepSelection: true) }
        .onChange(of: selection) { _, next in
            hide()
            if inlineEditor?.uid != next { detachInlineEditor() }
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
            clearInlineDraftOnFocusLoss()
        }
        .onReceive(
            NotificationCenter.default.publisher(for: NSApplication.willResignActiveNotification)
        ) { _ in
            hide()
            clearInlineDraftOnFocusLoss()
        }
        .onReceive(
            NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.willSleepNotification)
        ) { _ in
            hide()
            clearInlineDraftOnFocusLoss()
        }
        .onReceive(
            NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.screensDidSleepNotification)
        ) {
            _ in
            hide()
            clearInlineDraftOnFocusLoss()
        }
        .onReceive(
            NSWorkspace.shared.notificationCenter.publisher(
                for: NSWorkspace.sessionDidResignActiveNotification)
        ) { _ in
            hide()
            clearInlineDraftOnFocusLoss()
        }
        .onDisappear {
            hide()
            detachInlineEditor()
        }
    }

    private func hide() { revealID = nil }

    private func startInlineEdit(_ item: ExtraMetadata, target: SecretKeyTarget) {
        guard current, !helm, !loading, inlineEditor == nil, editor == nil, selected?.uid == item.uid,
            NSApp.isActive, NSApp.keyWindow != nil, canStartSecretEdit()
        else { return }
        guard
            let model = OpaqueEditor(store: store, action: .edit, scope: item.namespace, item: item, focus: target)
        else { return }
        hide()
        inlineEditor = model
        model.begin()
    }

    private func clearInlineDraftOnFocusLoss() {
        inlineEditor?.clearInlineDraftOnFocusLoss()
        if inlineEditor?.dismissRequested == true { inlineEditor = nil }
    }

    private func detachInlineEditor() {
        inlineEditor?.detachInline()
        inlineEditor = nil
    }

    private func canStartSecretEdit() -> Bool {
        guard let pending = store.secretWriter, pending.awaitingResult else { return true }
        store.alertText = "请先核对 " + pending.profile.name + " 中的上一笔 Secret 变更。"
        return false
    }

    private func manage(_ action: OpaqueAction) {
        guard current, !helm, editor == nil, inlineEditor == nil, !loading, canStartSecretEdit() else { return }
        let item = action == .create ? nil : selected
        guard action == .create || item != nil else { return }
        hide()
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
        .disabled(!current || loading || inlineEditor != nil)
        .help("只管理普通 Opaque Secret，提交前需预览和确认")
    }

    private func reload(keepSelection: Bool = false) {
        hide()
        detachInlineEditor()
        if !keepSelection { selection = nil }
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
        if let selection, !result.latest.contains(where: { $0.uid == selection }) {
            self.selection = nil
        }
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
            if !helm { management }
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
    let accessEpoch: UUID
    @Binding var revealID: RevealID?
    let inlineEditor: OpaqueEditor?
    let authorized: () -> Bool
    let edit: (SecretKeyTarget) -> Void
    let endEdit: () -> Void
    let denied: (String) -> Void
    @LocalState private var keys: [String]?
    @LocalState private var version = ""
    @LocalState private var editable = false
    @LocalState private var error = ""
    @LocalState private var reloadID = UUID()
    @LocalState private var saved = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("数据").font(.system(size: 12, weight: .semibold))
                if let keys {
                    Text("\(keys.count) 个键").foregroundStyle(.secondary)
                }
                Text(verbatim: item.group).foregroundStyle(.secondary).truncationMode(.middle)
                Spacer()
                if saved && error.isEmpty {
                    Label("已保存", systemImage: "checkmark.circle")
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("secret.key.saved")
                }
                Button("刷新键列表", systemImage: "arrow.clockwise") {
                    if let inlineEditor {
                        inlineEditor.requestClose()
                        guard inlineEditor.dismissRequested else { return }
                        endEdit()
                    }
                    reloadID = UUID()
                }
                .labelStyle(.iconOnly).buttonStyle(.borderless).help("刷新键列表")
            }.font(.system(size: 12)).lineLimit(1)
            if !error.isEmpty {
                Label(error, systemImage: "exclamationmark.circle").font(.caption).foregroundStyle(.secondary)
            }
            if let keys, keys.isEmpty {
                Text("此 Secret 没有数据").font(.callout).foregroundStyle(.secondary)
            } else if let keys {
                ScrollViewReader { reader in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(keys, id: \.self) { key in
                                row(key).id(key)
                                Divider()
                            }
                        }
                        .padding(.trailing, 1)
                    }
                    .onChange(of: inlineEditor?.id) { _, _ in
                        if let key = inlineEditor?.focus?.key { reader.scrollTo(key, anchor: .top) }
                    }
                }
            } else if error.isEmpty {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(.horizontal, 14).padding(.vertical, 9)
        .task(id: reloadID) { await loadKeys() }
        .onChange(of: inlineEditor?.id) { _, id in if id != nil { saved = false } }
    }

    private func row(_ key: String) -> some View {
        let target = SecretKeyTarget(key: key, version: version)
        let active = revealID?.key == key && revealID?.matches(item.uid, epoch: accessEpoch) == true
        let editing = inlineEditor?.focus == target && inlineEditor?.uid == item.uid
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 10) {
                Text(verbatim: key).font(.system(size: 12, weight: .medium, design: .monospaced))
                    .lineLimit(1).truncationMode(.middle).help(key)
                Spacer()
                if !active {
                    Text("••••••").foregroundStyle(.secondary).accessibilityLabel("值已隐藏")
                }
                Button(active ? "隐藏值" : "显示值", systemImage: active ? "eye.slash" : "eye") {
                    guard authorized(), NSApp.isActive, NSApp.keyWindow != nil else { return }
                    error = ""
                    revealID = active ? nil : RevealID(uid: item.uid, accessEpoch: accessEpoch, key: key)
                }
                .help(active ? "隐藏当前值" : "显示当前值 15 秒")
                .accessibilityLabel((active ? "隐藏值" : "显示值") + " " + key)
                .disabled(inlineEditor != nil)
                if editable {
                    Button("编辑值", systemImage: "pencil") {
                        if authorized() { edit(target) }
                    }
                    .help("编辑当前键")
                    .accessibilityLabel("编辑值 " + key)
                    .accessibilityIdentifier("secret.key.edit." + key)
                    .disabled(inlineEditor != nil)
                }
            }
            .labelStyle(.iconOnly).buttonStyle(.borderless).controlSize(.small)
            if let inlineEditor, editing {
                SecretInlineEditor(model: inlineEditor) { reload in
                    saved = inlineEditor.phase == .committed || inlineEditor.phase == .verified
                    endEdit()
                    if reload { reloadID = UUID() }
                }.id(inlineEditor.id)
            } else if let id = revealID, active {
                SecretValueView(
                    item: item, target: target, client: client, profile: profile,
                    authorized: {
                        authorized() && revealID == id && NSApp.isActive && NSApp.keyWindow != nil
                    },
                    close: { if revealID == id { revealID = nil } },
                    denied: reportError
                ).id(id)
            }
        }.padding(.vertical, 6)
    }

    @MainActor private func loadKeys() async {
        guard !Task.isCancelled, authorized() else { return }
        revealID = nil
        keys = nil
        editable = false
        error = ""
        do {
            let result = try await ExplicitReveal.request(item, client: client, profile: profile)
            guard !Task.isCancelled, authorized() else { return }
            guard let resourceVersion = result.resourceVersion, result.error.isEmpty, result.stage.isEmpty else {
                reportError(result.stage, result.error)
                return
            }
            version = resourceVersion
            editable = result.editable == true && OpaqueEditor.mayManage(item)
            keys = result.keys?.sorted() ?? []
        } catch {
            guard !Task.isCancelled, authorized() else { return }
            reportError("rpc", "未能读取 Secret 键，请刷新重试。")
        }
    }

    private func reportError(_ stage: String, _ message: String) {
        error = message.isEmpty ? "未能读取 Secret，请刷新重试。" : message
        if ["auth", "rbac", "stale"].contains(stage) {
            keys = nil
            editable = false
            version = ""
        }
        denied(stage)
    }
}

private struct SecretValueView: View {
    let item: ExtraMetadata
    let target: SecretKeyTarget
    let client: EngineRPC
    let profile: Profile
    let authorized: () -> Bool
    let close: () -> Void
    let denied: (String, String) -> Void
    @LocalState private var field: ExplicitReveal.Field?

    var body: some View {
        Group {
            if let field {
                VStack(alignment: .leading, spacing: 4) {
                    Text(field.encoding + " · 15 秒后隐藏").font(.caption2).foregroundStyle(.secondary)
                    if field.value.isEmpty {
                        Text("空值").font(.callout).foregroundStyle(.secondary)
                    } else {
                        Text(verbatim: field.value).font(.system(size: 12, design: .monospaced))
                            .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            } else {
                ProgressView().controlSize(.mini)
            }
        }
        .padding(8).background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 5))
        .privacySensitive()
        .onDisappear { field = nil }
        .task {
            await ExplicitReveal.display(
                item, target: target, client: client, profile: profile,
                authorized: authorized, publish: { field = $0 }, denied: denied)
            close()
        }
    }
}

extension ExplicitReveal {
    /// The timer starts only when data becomes visible. Cancellation also clears the
    /// panel, even when SwiftUI has already started removing its view hierarchy.
    @MainActor static func display(
        _ item: ExtraMetadata, target: SecretKeyTarget, client: EngineRPC, profile: Profile,
        authorized: () -> Bool, publish: (Field?) -> Void, denied: (String, String) -> Void
    ) async {
        guard !Task.isCancelled, authorized() else { return }
        do {
            let result = try await request(item, target: target, client: client, profile: profile)
            guard !Task.isCancelled, authorized() else { return }
            guard result.error.isEmpty, result.stage.isEmpty, let field = result.values?.first else {
                denied(result.stage, result.error)
                return
            }
            publish(field)
            defer { publish(nil) }
            try await Task.sleep(for: .seconds(15))
        } catch {
            guard !Task.isCancelled, authorized() else { return }
            denied("rpc", "未能读取 Secret，请稍后重新选择。")
        }
    }
}
