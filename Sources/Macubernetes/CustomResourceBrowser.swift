import AppKit
import SwiftUI
import Transport

struct CustomResourceDefinition: Hashable, Sendable {
    let name, uid, scope, instance: String
    let connection, access: UUID

    func belongs(to session: Session) -> Bool {
        instance == session.id && connection == session.connectionEpoch && access == session.accessEpoch
    }
}

struct CustomResourceDocumentTarget: Equatable, Sendable {
    let definition: CustomResourceDefinition
    let apiVersion: String
}

struct CustomResourceListing {
    let definition: CustomResourceDefinition
    var search = "", error = ""
    var apiVersion = "", kind = ""
    var items: [CatalogItem] = []
    var seenNamespaces: Set<String> = []
    var selected: String?
    var revision = UUID()
    private(set) var scopes: [String] = [""]

    var filtered: [CatalogItem] {
        let term = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return items }
        return items.filter {
            $0.name.localizedCaseInsensitiveContains(term) || $0.namespace.localizedCaseInsensitiveContains(term)
        }
    }

    mutating func selectScopes(_ values: [String]) {
        guard scopes != values else { return }
        scopes = values
        items = []
        error = ""
        kind = ""
        apiVersion = ""
        selected = nil
    }

    mutating func accept(_ responses: [(namespace: String, result: Result<CustomResourceReply, Error>)]) {
        var rows: [CatalogItem] = []
        var failures: [String] = []
        var target: (version: String, kind: String)?
        func failed(_ namespace: String, _ detail: String) {
            failures.append(scopes.count > 1 ? "\(namespace) · \(detail)" : detail)
        }
        // Every scoped response must still describe the same CRD service version and scope.
        // A replaced definition invalidates the combined result, including successful scopes.
        for (namespace, result) in responses {
            switch result {
            case .success(let reply):
                switch reply.stage {
                case "auth", "stale":
                    invalidate(reply.error.isEmpty ? "自定义资源列表已失效，请刷新。" : reply.error)
                    return
                case "" where reply.error.isEmpty:
                    guard reply.scope == definition.scope, !reply.apiVersion.isEmpty, !reply.kind.isEmpty,
                        target.map({ $0.version == reply.apiVersion && $0.kind == reply.kind }) ?? true
                    else {
                        invalidate("自定义资源的版本或作用域已变化，请刷新定义列表。")
                        return
                    }
                    guard
                        reply.items.allSatisfy({ row in
                            !row.uid.isEmpty && !row.name.isEmpty
                                && (definition.scope == "Cluster"
                                    ? row.namespace.isEmpty
                                    : (!row.namespace.isEmpty && (namespace.isEmpty || row.namespace == namespace)))
                        })
                    else {
                        invalidate("自定义资源列表包含无效的对象身份，请刷新。")
                        return
                    }
                    target = (reply.apiVersion, reply.kind)
                    rows.append(contentsOf: reply.items)
                default:
                    failed(namespace, reply.error.isEmpty ? "无法读取自定义资源。" : reply.error)
                }
            case .failure:
                failed(namespace, "读取实例列表失败，请稍后刷新。")
            }
        }
        guard Set(rows.map(\.id)).count == rows.count,
            Set(rows.map({ $0.namespace + "/" + $0.name })).count == rows.count
        else {
            invalidate("自定义资源列表包含重复身份，请刷新。")
            return
        }
        error = failures.joined(separator: "；")
        kind = target?.kind ?? ""
        apiVersion = target?.version ?? ""
        items = rows.sorted {
            if $0.name != $1.name { return $0.name < $1.name }
            return $0.namespace < $1.namespace
        }
        seenNamespaces.formUnion(items.map(\.namespace).filter { !$0.isEmpty })
        if !items.contains(where: { $0.id == selected }) { selected = nil }
    }

    private mutating func invalidate(_ message: String) {
        error = message
        items = []
        kind = ""
        apiVersion = ""
        selected = nil
    }
}

extension Session {
    func customResourceKind(_ name: String) -> String? {
        if let listing = customResources, listing.definition.name == name, !listing.kind.isEmpty {
            return listing.kind
        }
        // The definitions table renders Kind · Group · Served versions.
        return catalog[.customresourcedefinitions]?.items.first { $0.name == name }?
            .detail.components(separatedBy: " · ").first
    }

    func currentCustomDefinition(name: String, uid: String) -> CustomResourceDefinition? {
        guard isOnline, route == .customresourcedefinitions, !uid.isEmpty,
            let listing = catalog[.customresourcedefinitions], listing.error.isEmpty,
            let item = listing.items.first(where: { $0.name == name && $0.uid == uid }),
            item.status == "Established", ["Namespaced", "Cluster"].contains(item.ready),
            profile.namespace.isEmpty || item.ready == "Namespaced"
        else { return nil }
        return CustomResourceDefinition(
            name: name, uid: uid, scope: item.ready, instance: id,
            connection: connectionEpoch, access: accessEpoch)
    }

    mutating func openCustomResources(_ definition: CustomResourceDefinition) {
        guard definition == currentCustomDefinition(name: definition.name, uid: definition.uid) else { return }
        if customResources?.definition != definition {
            customResources = CustomResourceListing(definition: definition)
        }
        selectedTab = nil
    }

    mutating func clearCustomResourceViews() {
        if currentDocument?.customResource != nil { selectedTab = nil }
        documents.removeAll { $0.customResource != nil }
        customResources = nil
    }

    mutating func closeCustomResourceList() {
        customResourcePin = nil
        customResources = nil
    }

    mutating func openCustomResourceDocument(_ id: String) {
        guard isOnline, route == .customresourcedefinitions, currentDocument == nil,
            let listing = customResources, listing.definition.belongs(to: self),
            listing.scopes
                == NamespaceListScope(
                    profile: profile, selection: resourceNamespaces,
                    clusterWide: listing.definition.scope == "Cluster"
                ).requests,
            !listing.apiVersion.isEmpty,
            let item = listing.filtered.first(where: { $0.id == id })
        else { return }
        customResources?.selected = id
        openDocument(
            ResourceDocument(
                resource: listing.definition.name, namespace: item.namespace, name: item.name, uid: item.uid,
                isLog: false,
                customResource: CustomResourceDocumentTarget(
                    definition: listing.definition, apiVersion: listing.apiVersion)))
    }
}

private struct CustomResourceRequest: Equatable {
    let definition: CustomResourceDefinition
    let namespaces: [String]
    let revision: UUID
    let online: Bool
    let engine: ObjectIdentifier?
}

struct CustomResourceReply: Decodable, Sendable {
    let items: [CatalogItem]
    let error, stage, apiVersion, kind, scope: String

    static func fetch(
        _ rpc: EngineRPC, profile: Profile, definition: CustomResourceDefinition, namespace: String
    ) async throws -> Self {
        try Task.checkCancellation()
        let body = try await profile.scopedPayload([
            "crd": definition.name, "crdUID": definition.uid, "namespace": namespace,
        ])
        let raw = try await rpc.call("customResourceList", body, timeout: 12)
        try Task.checkCancellation()
        return try JSONDecoder().decode(Self.self, from: Data(raw.utf8))
    }
}

struct CustomResourceBrowser: View {
    @ObservedObject var store: Workspace
    @Binding var s: Session
    let definition: CustomResourceDefinition
    @LocalState private var loading: UUID?
    @FocusState private var focused: Bool

    private var namespaced: Bool { definition.scope == "Namespaced" }
    private var scope: NamespaceListScope {
        NamespaceListScope(profile: s.profile, selection: s.resourceNamespaces, clusterWide: !namespaced)
    }
    private var page: CustomResourceListing {
        var listing = s.customResources ?? CustomResourceListing(definition: definition)
        listing.selectScopes(scope.requests)
        return listing
    }
    private var request: CustomResourceRequest {
        CustomResourceRequest(
            definition: definition, namespaces: scope.requests, revision: page.revision,
            online: s.isOnline, engine: store.rpc.map(ObjectIdentifier.init))
    }

    private func isCurrent(_ key: CustomResourceRequest) -> Bool {
        request == key && definition.belongs(to: s) && store.selection == s.id && s.isOnline
            && s.route == .customresourcedefinitions && s.currentDocument == nil
            && s.customResources?.definition == definition
    }

    var body: some View {
        let key = request
        let listing = page
        VStack(spacing: 0) {
            toolbar(key, listing)
            if !listing.error.isEmpty {
                Label(listing.error, systemImage: "exclamationmark.triangle")
                    .font(.system(size: 12)).foregroundStyle(.secondary).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 12).padding(.bottom, 7)
            }
            Divider()
            if listing.filtered.isEmpty {
                Text(emptyMessage(listing)).font(.system(size: 12)).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                table(key, listing)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("MacubernetesDirectoryRefresh"))) {
            _ in
            if isCurrent(key) { s.customResources?.revision = UUID() }
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("MacubernetesSearch"))) { _ in
            focused = true
        }
        .task(id: key) { await load(key) }
    }

    private func toolbar(_ key: CustomResourceRequest, _ listing: CustomResourceListing) -> some View {
        HStack(spacing: 8) {
            Button {
                guard store.selection == s.id, s.customResources?.definition == definition else { return }
                s.closeCustomResourceList()
            } label: {
                Label("CRD", systemImage: "chevron.left")
            }.controlSize(.small).accessibilityLabel("返回自定义资源定义")
                .accessibilityIdentifier("custom.instances.back")
            Text(listing.kind.isEmpty ? definition.name : listing.kind)
                .font(.system(size: 13, weight: .medium)).truncationMode(.middle)
                .help([definition.name, listing.apiVersion].filter { !$0.isEmpty }.joined(separator: " · "))
            if !listing.apiVersion.isEmpty {
                Text("\(listing.filtered.count)").monospacedDigit().foregroundStyle(.secondary)
            }
            let pinned = store.isCustomResourcePinned(definition.name, in: s.id)
            ResourcePinButton(pinned: pinned) {
                guard isCurrent(key) else { return }
                store.toggleCustomResourcePin(definition)
            }
            .disabled(!key.online)
            .accessibilityIdentifier("custom.instances.pin")
            namespacePicker(key, listing)
            Spacer(minLength: 2)
            TextField(
                "筛选实例",
                text: Binding(
                    get: { page.search },
                    set: { value in
                        guard isCurrent(key) else { return }
                        s.customResources?.search = value
                    })
            )
            .textFieldStyle(.roundedBorder).focused($focused)
            .frame(minWidth: 75, idealWidth: 125, maxWidth: 160)
            Button {
                if let id = listing.selected { showYAML(id, key: key) }
            } label: {
                Label("YAML", systemImage: "doc.text")
            }.controlSize(.small).disabled(listing.selected == nil || loading != nil || !key.online)
                .accessibilityIdentifier("custom.instances.yaml")
            if loading != nil {
                ProgressView().controlSize(.mini).frame(width: 22, height: 22)
            } else {
                IconAction("arrow.clockwise", "刷新实例列表") {
                    if isCurrent(key) { s.customResources?.revision = UUID() }
                }.disabled(!key.online)
            }
        }.font(.system(size: 11)).lineLimit(1).padding(.horizontal, 12).frame(height: 36)
    }

    @ViewBuilder private func namespacePicker(_ key: CustomResourceRequest, _ listing: CustomResourceListing)
        -> some View
    {
        if !namespaced {
            Text("集群级").foregroundStyle(.secondary)
        } else if !s.profile.namespace.isEmpty {
            Text(s.profile.namespace).foregroundStyle(.secondary).truncationMode(.middle)
                .help("此连接仅访问命名空间 " + s.profile.namespace)
        } else {
            let options = Set(s.resourceNamespaceOptions).union(listing.seenNamespaces).sorted()
            ResourceNamespacePicker(
                options: options,
                selection: Binding(
                    get: { s.resourceNamespaces },
                    set: { value in
                        guard definition.belongs(to: s), store.selection == s.id, s.isOnline,
                            s.route == .customresourcedefinitions, s.currentDocument == nil,
                            s.customResources?.definition == definition
                        else { return }
                        s.setResourceNamespaces(value)
                    }),
                loadOptions: { await store.loadResourceNamespaces(in: s, route: .customresourcedefinitions) },
                accessibilityID: "custom.instances.namespaces", allowsManualEntry: key.online
            ).id(definition)
        }
    }

    private func emptyMessage(_ listing: CustomResourceListing) -> String {
        if !listing.error.isEmpty { return "无法访问此资源列表" }
        if loading != nil || listing.apiVersion.isEmpty { return "正在读取实例…" }
        return listing.items.isEmpty ? "当前范围内没有实例" : "没有匹配结果"
    }

    private func table(_ key: CustomResourceRequest, _ listing: CustomResourceListing) -> some View {
        let selection = Binding(
            get: { page.selected },
            set: { value in
                guard isCurrent(key) else { return }
                s.customResources?.selected = value
            })
        return Table(listing.filtered, selection: selection) {
            TableColumn("Name") { item in
                Text(item.name).truncationMode(.middle).help(item.name)
            }.width(min: 140, ideal: 260)
            if namespaced {
                TableColumn("Namespace") { item in
                    Text(item.namespace).truncationMode(.middle).help(item.namespace)
                }.width(min: 95, ideal: 140, max: 250)
            }
            TableColumn("Age") { item in
                Text(item.age).monospacedDigit().foregroundStyle(.secondary)
            }.width(min: 50, ideal: 65, max: 100)
        }
        .tableStyle(.inset(alternatesRowBackgrounds: false))
        .font(.system(size: 12)).lineLimit(1).environment(\.defaultMinListRowHeight, 24)
        .contextMenu(forSelectionType: String.self) { ids in
            if let id = ids.first {
                Button("查看 YAML") { showYAML(id, key: key) }.disabled(!key.online || loading != nil)
                Button(namespaced ? "复制命名空间和名称" : "复制名称") {
                    guard isCurrent(key), loading == nil, let item = page.filtered.first(where: { $0.id == id })
                    else { return }
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(
                        item.namespace.isEmpty ? item.name : "\(item.namespace)/\(item.name)", forType: .string)
                }.disabled(!key.online || loading != nil)
            }
        } primaryAction: { ids in
            if let id = ids.first { showYAML(id, key: key) }
        }
    }

    private func showYAML(_ id: String, key: CustomResourceRequest) {
        guard isCurrent(key), loading == nil else { return }
        s.openCustomResourceDocument(id)
    }

    @MainActor private func load(_ key: CustomResourceRequest) async {
        guard isCurrent(key), !Task.isCancelled, let rpc = store.rpc else { return }
        let mark = UUID()
        loading = mark
        defer { if loading == mark { loading = nil } }
        let profile = s.profile
        let listScope = scope
        let definition = self.definition
        if s.customResources?.scopes != key.namespaces { s.customResources = page }
        let responses = await readNamespaceList(scope: listScope, stopWhen: { $0.stage == "auth" }) { namespace in
            try await CustomResourceReply.fetch(rpc, profile: profile, definition: definition, namespace: namespace)
        }
        guard !Task.isCancelled, loading == mark, isCurrent(key), s.profile == profile, store.rpc === rpc
        else { return }
        if responses.contains(where: { (try? $0.result.get().stage) == "auth" }) {
            s.clearSensitiveSnapshots()
            return
        }
        var next = page
        next.accept(responses)
        s.customResources = next
    }
}

struct ResourcePinButton: View {
    let pinned: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label(pinned ? "取消固定" : "固定到扩展", systemImage: pinned ? "pin.fill" : "pin")
                .labelStyle(.titleAndIcon).fixedSize()
        }
        .controlSize(.small)
        .help(pinned ? "从左侧「扩展」移除快捷入口" : "在左侧「扩展」固定此资源，单击即可打开实例列表")
    }
}
