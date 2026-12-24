import AppKit
import Combine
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
    var editVersion: String?, editHint: String?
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
    var hasMutationSource: Bool {
        supportsYAMLEdit && loaded != nil && !body.isEmpty && !truncated && error.isEmpty && !requestPending
            && !fromEarlierConnection && editVersion?.isEmpty == false
    }
    var canEditYAML: Bool { hasMutationSource && body.utf8.count <= 512 * 1024 }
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
            editVersion = nil
            editHint = nil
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
    var editVersion: String?
    var editHint: String?

    var canRetryLog: Bool {
        stage == "session" || (resumeOnReconnect == true && ["api", "rpc", "ssh"].contains(stage))
    }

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
            documents[i].editVersion = result.editVersion
            documents[i].editHint = result.editHint
        } else if !doc.follows || !result.canRetryLog {
            documents[i].automatic = false
        }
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
    @LocalState private var editUpdate = 0
    private var editingData: Bool { doc.isConfigMap && showsConfigMapData }
    private var hasActiveTab: Bool { store.selection == s.id && s.currentDocument?.id == doc.id }
    private func canEdit(_ model: ChangeWindow?, data: Bool) -> Bool {
        guard s.isOnline, hasActiveTab, loading == nil, store.canStageDocument(s, doc),
            data ? (doc.hasMutationSource && doc.configMap?.immutable == false) : doc.canEditYAML
        else { return false }
        if let model, !model.isSaved {
            return model.phase == "draft" && !model.outdated
                && (model.editsConfigMapData == data || model.canDiscardCleanDraft)
        }
        return true
    }

    private func beginDataEdit(_ key: String?) -> ChangeWindow? {
        guard editingData,
            let source = store.current?.currentDocument, source.id == doc.id, source.revision == doc.revision,
            source.editVersion == doc.editVersion, source.hasMutationSource,
            canEdit(store.inlineChange(sessionID: s.id, documentID: doc.id), data: true)
        else { return nil }
        return store.changeWindow(s, doc, .apply, configMapData: true, configMapKey: key)
    }

    private func yamlText(_ model: ChangeWindow?) -> Binding<String> {
        Binding {
            guard let model, !model.editsConfigMapData, model.phase != "invalid",
                !model.isSaved || (doc.requestPending && model.phase == "committed")
            else {
                return doc.body
            }
            return model.yaml
        } set: { value in
            // Use the exact tab and GET that populated the text view. A stale
            // callback from a reused view cannot seed a draft from a newer GET.
            guard !editingData, hasActiveTab,
                let source = store.current?.currentDocument, source.id == doc.id, source.revision == doc.revision,
                source.editVersion == doc.editVersion, source.canEditYAML,
                canEdit(store.inlineChange(sessionID: s.id, documentID: doc.id), data: false),
                let model = store.changeWindow(s, doc, .apply), model.phase == "draft"
            else { return }
            model.yaml = value
        }
    }
    private var key: ReadKey {
        .init(
            session: s.id, generation: s.connectionEpoch, id: doc.id, revision: doc.revision,
            online: s.isOnline,
            automatic: doc.follows)
    }
    private func reload() {
        store.requestDocumentRefresh(sessionID: s.id, documentID: doc.id)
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
        let _ = editUpdate
        let request = key
        let editor = store.inlineChange(sessionID: s.id, documentID: doc.id)
        let reviewing =
            editor.map {
                $0.phase != "draft" && !$0.isSaved && !["validating", "sending"].contains($0.phase)
            } ?? false
        Group {
            if doc.isLog {
                LogConsole(
                    session: $s, doc: doc, loading: loading != nil, streaming: streaming == doc.revision,
                    reload: reload, docked: docked)
            } else {
                ZStack {
                    document(editor)
                        .allowsHitTesting(!reviewing).accessibilityHidden(reviewing)
                    if reviewing, let editor {
                        ChangeView(model: editor).id(editor.id)
                            .background(Color(nsColor: .windowBackgroundColor))
                    }
                }
            }
        }
        .onChange(of: editor?.id, initial: true) { _, _ in
            if doc.isConfigMap, let editor { showsConfigMapData = editor.editsConfigMapData }
        }
        .onReceive(editor?.objectWillChange.eraseToAnyPublisher() ?? Empty<Void, Never>().eraseToAnyPublisher()) {
            _ in
            editUpdate &+= 1
        }
        .task(id: request) { await read(request) }
    }

    private func document(_ model: ChangeWindow?) -> some View {
        let dataModel = model.flatMap {
            $0.editsConfigMapData && $0.phase != "invalid"
                && (!$0.isSaved || (doc.requestPending && $0.phase == "committed")) ? $0 : nil
        }
        let active = model.flatMap { $0.editsConfigMapData == editingData ? $0 : nil }
        return VStack(spacing: 0) {
            HStack(spacing: 9) {
                if doc.isConfigMap {
                    Picker("ConfigMap 视图", selection: $showsConfigMapData) {
                        Text("数据").tag(true)
                        Text("YAML").tag(false)
                    }.pickerStyle(.segmented).labelsHidden().fixedSize()
                        .disabled(model?.hasDraft == true || model?.busy == true)
                } else {
                    Image(systemName: "doc.text").foregroundStyle(.secondary)
                    Text(doc.customResource == nil ? doc.label : "只读 YAML").fontWeight(.medium)
                }
                Text(doc.namespace.isEmpty ? doc.name : doc.namespace + " / " + doc.name).foregroundStyle(
                    .secondary
                )
                .lineLimit(1).truncationMode(.middle).help(doc.description + "\n" + doc.uid)
                if model?.phase == "validating" || model?.phase == "sending" {
                    ProgressView().controlSize(.mini)
                    Text(model?.phase == "validating" ? "正在校验…" : "正在保存…")
                        .foregroundStyle(.secondary)
                } else if model?.hasDraft == true {
                    Text("未保存").foregroundStyle(.secondary)
                } else if model?.isSaved == true {
                    Label("已保存", systemImage: "checkmark.circle").foregroundStyle(.secondary)
                }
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
                    Button("保存") { active?.prepare() }
                        .buttonStyle(.borderedProminent).controlSize(.small)
                        .disabled(active?.canPreview != true)
                        .accessibilityIdentifier("document.yaml.save")
                        .help("保存本次更改  ⌘S")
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
                        }.fixedSize().disabled(!s.isOnline || !doc.hasMutationSource || model?.hasDraft == true)
                    }
                }
                if active?.phase == "draft", active?.outdated == true {
                    Button("重新读取…", action: reload).buttonStyle(.borderless)
                }
                if let time = doc.loaded {
                    Text(clockStamp(time)).foregroundStyle(.secondary).monospacedDigit()
                }
                if loading != nil { ProgressView().controlSize(.mini) }
                IconAction("arrow.clockwise", "重新读取  ⌘R", action: reload).disabled(
                    !s.isOnline || loading != nil || model?.busy == true)
            }.padding(.horizontal, 13).frame(height: 36)
            if !message.isEmpty {
                Text(message).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14).padding(.bottom, 8).textSelection(.enabled)
            }
            if let active, active.phase == "draft", !active.info.isEmpty {
                Text(active.info).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14).padding(.bottom, 8).textSelection(.enabled)
            }
            Divider()
            if editingData, let data = doc.configMap {
                ConfigMapValuesView(
                    data: data, model: dataModel, edit: canEdit(model, data: true) ? beginDataEdit : nil)
            } else if doc.body.isEmpty || editingData {
                VStack {
                    if doc.loaded != nil {
                        Text(editingData ? "没有可用的数据快照" : "空文档")
                    } else if loading != nil {
                        Text("读取中…")
                    }
                }.foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                YAMLWorkbench(
                    text: yamlText(model), editable: canEdit(model, data: false),
                    rpc: store.rpc, editHint: doc.editHint, hasDraft: active?.hasDraft == true)
            }
        }.font(.system(size: 12))
            .sheet(isPresented: $comparing) { CompareSheet(store: store, sourceID: s.id, tabID: doc.id) }

    }

    @MainActor private func read(_ request: ReadKey) async {
        guard !Task.isCancelled else { return }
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
        if request.automatic {
            await followLog(profile, via: rpc, loadingMark: mark, currentIndex: currentIndex)
            return
        }
        do {
            let reply = try await doc.read(profile, via: rpc)
            guard let index = currentIndex() else { return }
            store.sessions[index].received(reply, for: doc)
        } catch {
            guard let index = currentIndex() else { return }
            store.sessions[index].received(
                DocumentReply(text: "", stage: "rpc", error: "读取失败，请检查连接后刷新。", truncated: false),
                for: doc)
        }
    }

    @MainActor private func followLog(
        _ profile: Profile, via rpc: EngineRPC, loadingMark: UUID, currentIndex: () -> Int?
    ) async {
        // The Pod watch can stay online through a log endpoint or transport
        // failure. Retry only while the original tab and connection are active.
        var backoff = 500
        while currentIndex() != nil {
            var healthySince: ContinuousClock.Instant?
            var interruption: DocumentReply?
            var prepared = false
            do {
                let events = try await doc.stream(profile, via: rpc)
                prepared = true
                for try await event in events {
                    let reply = try await DocumentReply.decodeLog(event)
                    guard let index = currentIndex() else { return }
                    if loading == loadingMark { loading = nil }
                    guard reply.error.isEmpty else {
                        interruption = reply
                        break
                    }
                    if healthySince == nil { healthySince = .now }
                    store.sessions[index].received(reply, for: doc)
                    streaming = doc.revision
                }
            } catch {
                interruption = DocumentReply(
                    text: "", stage: prepared ? "rpc" : "config",
                    error: prepared ? "日志连接暂时中断。" : "无法读取原连接配置，请检查连接。",
                    truncated: false, resumeOnReconnect: prepared)
            }
            guard let index = currentIndex() else { return }
            streaming = nil
            if loading == loadingMark { loading = nil }
            let reply =
                interruption
                ?? DocumentReply(text: "", stage: "api", error: "日志流已结束。", truncated: false)
            store.sessions[index].received(reply, for: doc)
            guard reply.canRetryLog else { return }
            if let healthySince, healthySince.duration(to: .now) >= .seconds(8) { backoff = 500 }
            do { try await Task.sleep(for: .milliseconds(backoff)) } catch { return }
            backoff = min(backoff * 2, 8_000)
        }
    }
}

extension Notification.Name {
    static let documentFind = Notification.Name("MacubernetesDocumentFind")
}
