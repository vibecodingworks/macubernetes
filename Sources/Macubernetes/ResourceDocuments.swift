import AppKit
import SwiftUI
import Transport

/// A tab belongs to one Session. It never follows a name to a replacement UID.
struct ResourceDocument: Identifiable, Sendable {
    let id = UUID()
    let resource, namespace, name, uid: String
    let isLog: Bool
    var customResource: CustomResourceDocumentTarget?
    var containers: [String] = []
    var container = ""
    var previous = false, automatic = false
    var follows: Bool { isLog && automatic && !previous }
    var logQuery = ""
    var logLevel: LogLevel?
    var tail = 200
    var revision = UUID()
    var displayed: UUID?
    var body = "", error = "", stage = ""
    var configMap: ConfigMapData?
    var truncated = false, fromEarlierConnection = false
    var loaded: Date?
    var requestPending = true
    var supportsChanges: Bool { ["deployments", "statefulsets", "daemonsets"].contains(resource) }
    var supportsYAMLEdit: Bool {
        !isLog && !namespace.isEmpty
            && (supportsChanges
                || [
                    "pods", "services", "ingresses", "replicasets", "jobs", "cronjobs", "persistentvolumeclaims",
                    "configmaps",
                ].contains(resource))
    }
    var canEditYAML: Bool {
        supportsYAMLEdit && loaded != nil && !body.isEmpty && !truncated && error.isEmpty && !requestPending
            && !fromEarlierConnection
    }
    var isConfigMap: Bool { resource == "configmaps" && !isLog }
    var label: String { isLog ? "日志" : isConfigMap ? "数据" : "YAML" }
    var description: String {
        [resource, namespace, name].filter { !$0.isEmpty }.joined(separator: " / ") + " · " + label
    }

    mutating func request(clear: Bool = false) {
        revision = UUID()
        requestPending = true
        error = ""
        stage = ""
        if clear {
            body = ""
            configMap = nil
            loaded = nil
            truncated = false
            displayed = nil
        }
    }
    mutating func deny(_ message: String) {
        request(clear: true)
        requestPending = false
        automatic = false
        error = message
        stage = "rbac"
    }
    private func payload(_ profile: Profile) async throws -> String {
        try await profile.scopedPayload([
            "resource": resource, "namespace": namespace, "name": name, "uid": uid,
            "container": container, "previous": previous, "tail": tail, "configMapData": isConfigMap,
        ])
    }
    func stream(_ profile: Profile, via rpc: EngineRPC) async throws -> AsyncThrowingStream<String, Error> {
        guard follows else { throw CancellationError() }
        return rpc.subscribe(try await payload(profile), command: "followLogs")
    }
    func read(_ profile: Profile, via rpc: EngineRPC) async throws -> DocumentReply {
        if let customResource {
            let body = try await profile.scopedPayload([
                "crd": customResource.definition.name, "crdUID": customResource.definition.uid,
                "apiVersion": customResource.apiVersion, "namespace": namespace, "name": name, "uid": uid,
            ])
            let raw = try await rpc.call("customResourceDocument", body, timeout: 12)
            try Task.checkCancellation()
            return try JSONDecoder().decode(DocumentReply.self, from: Data(raw.utf8))
        }
        let raw = try await rpc.call(
            isLog ? "podLogs" : "document", payload(profile), timeout: 12)
        try Task.checkCancellation()
        return try JSONDecoder().decode(DocumentReply.self, from: Data(raw.utf8))
    }
}

struct DocumentReply: Decodable, Sendable {
    let text, stage, error: String
    let truncated: Bool
    var resumeOnReconnect: Bool?
    var readDenied: Bool?
    var configMap: ConfigMapData?
    static func decodeLog(_ event: String) async throws -> Self {
        try Task.checkCancellation()
        return try JSONDecoder().decode(Self.self, from: Data(event.utf8))
    }
}

extension Session {
    mutating func open(_ pod: Pod, logs: Bool) {
        let containers = pod.containers ?? []
        openDocument(
            ResourceDocument(
                resource: "pods", namespace: pod.namespace, name: pod.name, uid: pod.uid,
                isLog: logs, containers: containers, container: logs ? (containers.first ?? "") : "",
                automatic: logs))
    }
    mutating func open(_ item: CatalogItem) {
        openDocument(
            ResourceDocument(
                resource: route.rawValue.lowercased(), namespace: item.namespace,
                name: item.name, uid: item.uid, isLog: false))
    }
    mutating func openDocument(_ next: ResourceDocument) {
        guard !next.uid.isEmpty else { return }
        if let existing = documents.first(where: {
            $0.uid == next.uid && $0.isLog == next.isLog && $0.resource == next.resource
                && $0.namespace == next.namespace && $0.name == next.name
                && $0.customResource == next.customResource
        }) {
            selectedTab = existing.id
            return
        }
        guard documents.count < 12 else {
            tooManyTabs = true
            return
        }
        documents.append(next)
        selectedTab = next.id
    }

    var dockedLog: ResourceDocument? {
        guard let id = podLogDock, let pod = currentDocument, !pod.isLog, pod.resource == "pods" else { return nil }
        return documents.first {
            $0.id == id && $0.isLog && $0.uid == pod.uid && $0.namespace == pod.namespace && $0.name == pod.name
        }
    }
    mutating func toggleBottomPane() {
        guard let pod = currentDocument, !pod.isLog, pod.resource == "pods" else {
            showDock.toggle()
            return
        }
        if dockedLog != nil {
            podLogDock = nil
            return
        }
        let original = selectedTab
        openDocument(
            ResourceDocument(
                resource: "pods", namespace: pod.namespace, name: pod.name, uid: pod.uid,
                isLog: true, containers: pod.containers, container: pod.containers.first ?? "", automatic: true))
        if selectedTab != original { podLogDock = selectedTab }
        selectedTab = original
    }
    mutating func closeTab(_ id: UUID) {
        if podLogDock == id { podLogDock = nil }
        documents.removeAll { $0.id == id }
        if selectedTab == id { selectedTab = nil }
    }
    mutating func changeTab(_ offset: Int) {
        let sequence: [UUID?] = [nil] + documents.map { $0.id }
        let current = sequence.firstIndex(of: selectedTab) ?? 0
        selectedTab = sequence[(current + offset + sequence.count) % sequence.count]
    }

    mutating func received(_ result: DocumentReply, for doc: ResourceDocument) {
        guard let i = documents.firstIndex(where: { $0.id == doc.id && $0.revision == doc.revision })
        else {
            return
        }
        if result.stage == "auth" {
            clearSensitiveSnapshots()
            log("AUTH", result.error, true)
            return
        }
        if result.stage == "stale" && (doc.isLog || doc.customResource != nil || doc.isConfigMap) {
            documents[i].request(clear: true)
            documents[i].requestPending = false
            documents[i].automatic = false
            documents[i].error = result.error
            documents[i].stage = result.stage
            return
        }
        if result.stage == "rbac" {
            // A denied Pod GET invalidates both the object and dependent logs.
            // Denial of just pods/log must not invalidate YAML or an open editor.
            if !doc.isLog || result.readDenied == true {
                revokeDocumentAccess(resource: doc.resource, namespace: doc.namespace, message: result.error)
            } else {
                for j in documents.indices
                where documents[j].isLog && documents[j].namespace == doc.namespace
                    && documents[j].resource == doc.resource
                {
                    documents[j].deny(result.error)
                }
            }
            return
        }
        documents[i].requestPending = false
        documents[i].stage = result.stage
        documents[i].error = result.error
        if result.error.isEmpty {
            documents[i].loaded = Date()
            documents[i].fromEarlierConnection = false
            if !documents[i].body.utf8.elementsEqual(result.text.utf8) || documents[i].displayed == nil {
                documents[i].body = result.text
                documents[i].displayed = UUID()
            }
            documents[i].truncated = result.truncated
            documents[i].configMap = result.configMap
        } else if !doc.follows
            || (result.resumeOnReconnect != true && !["session", "rpc"].contains(result.stage))
        {
            documents[i].automatic = false
        }
    }
}

struct DocumentTabs: View {
    @Binding var s: Session
    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 0) {
                    Button {
                        s.selectedTab = nil
                    } label: {
                        Label(s.route.navigatorTitle, systemImage: s.route.icon).padding(.horizontal, 14)
                            .frame(height: 30).contentShape(Rectangle())
                    }.buttonStyle(.plain).id("root")
                        .background(.primary.opacity(s.selectedTab == nil ? 0.075 : 0))
                    ForEach(s.documents) { tab in
                        Divider().frame(height: 19)
                        HStack(spacing: 3) {
                            Button {
                                s.selectedTab = tab.id
                            } label: {
                                Label(tab.name, systemImage: tab.isLog ? "terminal" : "doc.text")
                                    .lineLimit(1).truncationMode(.middle).frame(maxWidth: 190)
                                    .padding(.leading, 10).frame(height: 30).contentShape(Rectangle())
                            }.buttonStyle(.plain).help(tab.description)
                            Button {
                                s.closeTab(tab.id)
                            } label: {
                                Image(systemName: "xmark").font(.system(size: 9, weight: .medium)).frame(
                                    width: 19, height: 20)
                            }.buttonStyle(HoverAction()).help("关闭标签").accessibilityLabel("关闭 " + tab.description)
                        }.padding(.trailing, 6).background(
                            .primary.opacity(s.selectedTab == tab.id ? 0.075 : 0)
                        )
                        .contextMenu {
                            Button("关闭其他标签") {
                                s.documents.removeAll { $0.id != tab.id }
                                s.selectedTab = tab.id
                            }
                            Button("关闭全部标签") {
                                s.documents.removeAll()
                                s.selectedTab = nil
                            }
                        }
                        .id(tab.id.uuidString)
                    }
                }.font(.system(size: 12))
            }.frame(height: 30)
                .onChange(of: s.selectedTab, initial: true) { _, id in
                    proxy.scrollTo(id?.uuidString ?? "root")
                }
        }
        Divider()
    }
}

private struct ReadKey: Equatable {
    let session: String
    let generation, id, revision: UUID
    let online, automatic: Bool
}

struct DocumentPage: View {
    @ObservedObject var store: Workspace
    @Binding var s: Session
    let doc: ResourceDocument
    var docked = false
    @LocalState private var comparing = false
    @LocalState private var loading: UUID?
    @LocalState private var streaming: UUID?
    @LocalState private var showsConfigMapData = true
    private var editingData: Bool { doc.isConfigMap && showsConfigMapData }
    private var canEdit: Bool {
        s.isOnline && doc.canEditYAML && loading == nil
            && (!editingData || doc.configMap?.immutable == false)
    }

    private func editData(_ key: String? = nil) {
        guard canEdit else { return }
        store.changeWindow(s, doc, .apply, configMapData: true, configMapKey: key)
    }
    private var key: ReadKey {
        .init(
            session: s.id, generation: s.connectionEpoch, id: doc.id, revision: doc.revision,
            online: s.isOnline,
            automatic: doc.follows)
    }
    private func reload() {
        if let i = s.documents.firstIndex(where: { $0.id == doc.id }) { s.documents[i].request() }
    }
    private var message: String {
        if !doc.error.isEmpty { return doc.error }
        if doc.loaded != nil && !s.isOnline { return "已冻结 · 当前内容来自上次读取" }
        if doc.fromEarlierConnection { return "快照可能已过期 · 按 ⌘R 重新读取" }
        if doc.truncated && !editingData { return "内容已截断" }
        if doc.loaded == nil && !s.isOnline { return "离线，等待恢复连接" }
        return ""
    }
    var body: some View {
        let request = key
        Group {
            if doc.isLog {
                LogConsole(
                    session: $s, doc: doc, loading: loading != nil, streaming: streaming == doc.revision,
                    reload: reload, docked: docked)
            } else {
                yaml
            }
        }.task(id: request) { await read(request) }
    }

    private var yaml: some View {
        VStack(spacing: 0) {
            HStack(spacing: 9) {
                if doc.isConfigMap {
                    Picker("ConfigMap 视图", selection: $showsConfigMapData) {
                        Text("数据").tag(true)
                        Text("YAML").tag(false)
                    }.pickerStyle(.segmented).labelsHidden().fixedSize()
                } else {
                    Image(systemName: "doc.text").foregroundStyle(.secondary)
                    Text(doc.customResource == nil ? doc.label : "只读 YAML").fontWeight(.medium)
                }
                Text(doc.namespace.isEmpty ? doc.name : doc.namespace + " / " + doc.name).foregroundStyle(
                    .secondary
                )
                .lineLimit(1).truncationMode(.middle).help(doc.description + "\n" + doc.uid)
                Spacer(minLength: 2)
                if doc.resource == Route.customresourcedefinitions.rawValue.lowercased() {
                    Button {
                        guard store.selection == s.id, s.currentDocument?.id == doc.id, !doc.fromEarlierConnection,
                            let definition = s.currentCustomDefinition(name: doc.name, uid: doc.uid)
                        else { return }
                        s.openCustomResources(definition)
                    } label: {
                        Label("浏览实例", systemImage: "list.bullet.rectangle")
                    }
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("custom.definition.document.instances")
                    .disabled(
                        doc.fromEarlierConnection || s.currentCustomDefinition(name: doc.name, uid: doc.uid) == nil)
                }
                if doc.supportsYAMLEdit {
                    Button {
                        if editingData { editData() } else { store.changeWindow(s, doc, .apply) }
                    } label: {
                        Label(editingData ? "编辑数据" : "编辑", systemImage: "pencil")
                    }
                    .buttonStyle(.borderless).disabled(!canEdit)
                    .help(editingData ? "编辑 ConfigMap 的键和值" : "编辑当前资源的 YAML  ⇧⌘E")
                }
                if doc.resource == "pods" {
                    Button {
                        s.toggleBottomPane()
                    } label: {
                        Label("日志", systemImage: "rectangle.bottomthird.inset.filled")
                    }.buttonStyle(.borderless).foregroundStyle(
                        s.dockedLog == nil ? Color.primary : Color.accentColor
                    )
                    .help("在下方显示或隐藏当前 Pod 的日志  ⌘J")
                }
                if doc.loaded != nil, !doc.truncated, doc.error.isEmpty {
                    Button {
                        comparing = true
                    } label: {
                        Label("对比", systemImage: "rectangle.split.2x1")
                    }
                    .buttonStyle(.borderless).help("比较不同实例的同类 YAML")
                    if doc.supportsChanges {
                        Menu("变更…") {
                            ForEach(
                                ChangeAction.allCases.filter {
                                    $0 != .apply && ($0 != .scale || doc.resource != "daemonsets")
                                },
                                id: \.self
                            ) { action in
                                Button(action.title) { store.changeWindow(s, doc, action) }
                            }
                        }.fixedSize().disabled(!s.isOnline || doc.fromEarlierConnection)
                    }
                }
                if let time = doc.loaded {
                    Text(clockStamp(time)).foregroundStyle(.secondary).monospacedDigit()
                }
                if loading != nil { ProgressView().controlSize(.mini) }
                IconAction("arrow.clockwise", "重新读取  ⌘R", action: reload).disabled(
                    !s.isOnline || loading != nil)
            }.padding(.horizontal, 13).frame(height: 36)
            if !message.isEmpty {
                Text(message).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14).padding(.bottom, 8).textSelection(.enabled)
            }
            Divider()
            if editingData, let data = doc.configMap {
                ConfigMapValuesView(data: data, edit: canEdit ? { editData($0) } : nil)
            } else if doc.body.isEmpty || editingData {
                VStack {
                    if doc.loaded != nil {
                        Text(editingData ? "没有可用的数据快照" : "空文档")
                    } else if loading != nil {
                        Text("读取中…")
                    }
                }.foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                YAMLWorkbench(text: .constant(doc.body), editable: false, rpc: nil, hasEditor: doc.supportsYAMLEdit)
            }
        }.font(.system(size: 12))
            .sheet(isPresented: $comparing) { CompareSheet(store: store, sourceID: s.id, tabID: doc.id) }

    }

    @MainActor private func read(_ request: ReadKey) async {
        streaming = nil
        loading = nil
        guard request.online, let rpc = store.rpc, doc.requestPending || request.automatic else { return }
        let profile = s.profile
        let mark = UUID()
        loading = mark
        defer { if loading == mark { loading = nil } }
        func currentIndex() -> Int? {
            guard !Task.isCancelled, store.selection == request.session, store.rpc === rpc,
                let index = store.index, store.sessions[index].connectionEpoch == request.generation,
                store.sessions[index].isOnline, store.sessions[index].profile == profile,
                let active = docked ? store.sessions[index].dockedLog : store.sessions[index].currentDocument,
                active.id == request.id, active.revision == request.revision,
                active.follows == request.automatic
            else { return nil }
            return index
        }
        guard currentIndex() != nil else { return }
        do {
            if request.automatic {
                let events = try await doc.stream(profile, via: rpc)
                for try await event in events {
                    let reply = try await DocumentReply.decodeLog(event)
                    guard let index = currentIndex() else { return }
                    if loading == mark { loading = nil }
                    store.sessions[index].received(reply, for: doc)
                    guard reply.error.isEmpty else {
                        streaming = nil
                        return
                    }
                    streaming = doc.revision
                }
                // A completed container ends its stream. Keep the last window
                // and let the user decide whether to attach to it again.
                guard let i = currentIndex(),
                    let d = store.sessions[i].documents.firstIndex(where: { $0.id == doc.id })
                else { return }
                store.sessions[i].documents[d].requestPending = false
                store.sessions[i].documents[d].automatic = false
                streaming = nil
            } else {
                let reply = try await doc.read(profile, via: rpc)
                guard let index = currentIndex() else { return }
                store.sessions[index].received(reply, for: doc)
            }
        } catch {
            guard let index = currentIndex() else { return }
            streaming = nil
            store.sessions[index].received(
                DocumentReply(text: "", stage: "rpc", error: "读取失败，请检查连接后刷新。", truncated: false),
                for: doc)
        }
    }
}

extension Notification.Name {
    static let documentFind = Notification.Name("MacubernetesDocumentFind")
}
