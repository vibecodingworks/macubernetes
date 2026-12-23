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
    var namespace = "", search = "", error = ""
    var apiVersion = "", kind = ""
    var items: [CatalogItem] = []
    var seenNamespaces: Set<String> = []
    var selected: String?
    var revision = UUID()

    var filtered: [CatalogItem] {
        let term = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return items }
        return items.filter {
            $0.name.localizedCaseInsensitiveContains(term) || $0.namespace.localizedCaseInsensitiveContains(term)
        }
    }

    mutating func setNamespace(_ value: String) {
        guard namespace != value else { return }
        namespace = value
        items = []
        error = ""
        selected = nil
        revision = UUID()
    }
}

extension Session {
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
            customResources = CustomResourceListing(definition: definition, namespace: profile.namespace)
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
            listing.error.isEmpty, !listing.apiVersion.isEmpty,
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
    let namespace: String
    let revision: UUID
    let online: Bool
    let engine: ObjectIdentifier?
}

private struct CustomResourceReply: Decodable {
    let items: [CatalogItem]
    let error, stage, apiVersion, kind, scope: String
}

struct CustomResourceBrowser: View {
    @ObservedObject var store: Workspace
    @Binding var s: Session
    let definition: CustomResourceDefinition
    @LocalState private var loading: UUID?
    @LocalState private var enteringScope = false
    @LocalState private var scopeInput = ""
    @FocusState private var focused: Bool

    private var page: CustomResourceListing {
        s.customResources ?? CustomResourceListing(definition: definition)
    }
    private var request: CustomResourceRequest {
        CustomResourceRequest(
            definition: definition, namespace: page.namespace, revision: page.revision,
            online: s.isOnline, engine: store.rpc.map(ObjectIdentifier.init))
    }
    private var namespaced: Bool { definition.scope == "Namespaced" }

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
            IconAction(pinned ? "pin.fill" : "pin", pinned ? "取消固定" : "固定到扩展") {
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
            let names = listing.seenNamespaces.union(s.snapshot.namespaces)
                .union(s.directory[.groups]?.items.map(\.name) ?? []).union([listing.namespace]).subtracting([""])
            let choice = Binding(get: { page.namespace }, set: { setNamespace($0, key: key) })
            Menu {
                Picker("命名空间", selection: choice) {
                    Text("全部命名空间").tag("")
                    ForEach(names.sorted(), id: \.self) { Text($0).tag($0) }
                }.pickerStyle(.inline)
                Divider()
                Button("指定命名空间…") {
                    scopeInput = listing.namespace
                    enteringScope = true
                }.disabled(!key.online)
            } label: {
                Text(listing.namespace.isEmpty ? "全部命名空间" : listing.namespace).truncationMode(.middle)
            }
            .menuStyle(.borderlessButton).frame(width: 120).accessibilityLabel("自定义资源命名空间")
            .alert("指定命名空间", isPresented: $enteringScope) {
                TextField("例如 default", text: $scopeInput)
                Button("取消", role: .cancel) {}
                Button("查看") { setNamespace(trimmedScope, key: key) }.disabled(!validScope)
            } message: {
                Text("只请求该命名空间的自定义资源。")
            }
        }
    }

    private var trimmedScope: String { scopeInput.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var validScope: Bool {
        trimmedScope.utf8.count <= 63
            && trimmedScope.range(of: "^[a-z0-9]([a-z0-9-]*[a-z0-9])?$", options: .regularExpression) != nil
    }

    private func setNamespace(_ value: String, key: CustomResourceRequest) {
        guard isCurrent(key), namespaced, s.profile.namespace.isEmpty else { return }
        s.customResources?.setNamespace(value)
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
        let reply: CustomResourceReply
        do {
            let body = try await profile.scopedPayload([
                "crd": definition.name, "crdUID": definition.uid, "namespace": key.namespace,
            ])
            let raw = try await rpc.call("customResourceList", body, timeout: 12)
            reply = try JSONDecoder().decode(CustomResourceReply.self, from: Data(raw.utf8))
        } catch {
            reply = CustomResourceReply(
                items: [], error: "读取实例列表失败，请稍后刷新。", stage: "rpc", apiVersion: "", kind: "", scope: "")
        }
        guard !Task.isCancelled, loading == mark, isCurrent(key), s.profile == profile, store.rpc === rpc
        else { return }
        if reply.stage == "auth" {
            s.clearSensitiveSnapshots()
            return
        }
        var next = page
        next.error = reply.error
        if reply.error.isEmpty && reply.scope != definition.scope {
            next.error = "自定义资源的作用域已变化，请刷新定义列表。"
        }
        next.kind = reply.kind
        next.apiVersion = reply.apiVersion
        next.items = next.error.isEmpty ? reply.items : []
        next.seenNamespaces.formUnion(next.items.map(\.namespace))
        if !next.items.contains(where: { $0.id == next.selected }) { next.selected = nil }
        s.customResources = next
    }
}
