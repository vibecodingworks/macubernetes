import AppKit
import SwiftUI
import Transport

/// A tab belongs to one Session. It never follows a name to a replacement UID.
struct ResourceDocument: Identifiable, Sendable {
    let id = UUID()
    let resource, namespace, name, uid: String
    let isLog: Bool
    var containers: [String] = []
    var container = ""
    var previous = false, automatic = false
    var tail = 200
    var revision = UUID()
    var displayed: UUID?
    var body = "", error = "", stage = ""
    var truncated = false, fromEarlierConnection = false
    var loaded: Date?
    var requestPending = true
    var label: String { isLog ? "日志" : "YAML" }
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
            loaded = nil
            truncated = false
            displayed = nil
        }
    }
    func read(_ profile: Profile, via rpc: EngineRPC) async throws -> DocumentReply {
        let data = try await profile.runtimePayload()
        var input: [String: Any] = [
            "resource": resource, "namespace": namespace, "name": name, "uid": uid,
            "container": container, "previous": previous, "tail": tail,
        ]
        input["profile"] = try JSONSerialization.jsonObject(with: Data(data.utf8))
        try Task.checkCancellation()
        let raw = try await rpc.call(
            isLog ? "podLogs" : "document",
            String(decoding: try JSONSerialization.data(withJSONObject: input), as: UTF8.self),
            timeout: 12)
        try Task.checkCancellation()
        return try JSONDecoder().decode(DocumentReply.self, from: Data(raw.utf8))
    }
}

struct DocumentReply: Decodable, Sendable {
    let text, stage, error: String
    let truncated: Bool
}

extension Session {
    mutating func open(_ pod: Pod, logs: Bool) {
        let containers = pod.containers ?? []
        openDocument(
            ResourceDocument(
                resource: "pods", namespace: pod.namespace, name: pod.name, uid: pod.uid,
                isLog: logs, containers: containers, container: logs ? (containers.first ?? "") : ""))
    }
    mutating func open(_ item: CatalogItem) {
        openDocument(
            ResourceDocument(
                resource: route.rawValue.lowercased(), namespace: item.namespace,
                name: item.name, uid: item.uid, isLog: false))
    }
    private mutating func openDocument(_ next: ResourceDocument) {
        guard !next.uid.isEmpty else { return }
        if let existing = documents.first(where: {
            $0.uid == next.uid && $0.isLog == next.isLog && $0.resource == next.resource
                && $0.namespace == next.namespace && $0.name == next.name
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

    mutating func closeTab(_ id: UUID) {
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
        if result.stage == "rbac" {
            for j in documents.indices
            where documents[j].resource == doc.resource && documents[j].isLog == doc.isLog
                && documents[j].namespace == doc.namespace
            {
                documents[j].request(clear: true)
                documents[j].requestPending = false
                documents[j].automatic = false
                documents[j].error = result.error
                documents[j].stage = result.stage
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
        } else {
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
                                Label(tab.name, systemImage: tab.isLog ? "text.alignleft" : "doc.text")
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
    @LocalState private var comparing = false
    @LocalState private var loading: UUID?
    private var key: ReadKey {
        .init(
            session: s.id, generation: s.generation, id: doc.id, revision: doc.revision,
            online: s.isOnline,
            automatic: doc.automatic)
    }
    private func edit<T>(_ path: WritableKeyPath<ResourceDocument, T>, reload: Bool = true)
        -> Binding<T>
    {
        Binding(
            get: { doc[keyPath: path] },
            set: { value in
                guard let i = s.documents.firstIndex(where: { $0.id == doc.id }) else { return }
                s.documents[i][keyPath: path] = value
                if reload { s.documents[i].request(clear: true) }
            })
    }
    private func reload() {
        if let i = s.documents.firstIndex(where: { $0.id == doc.id }) { s.documents[i].request() }
    }
    private var message: String {
        if !doc.error.isEmpty { return doc.error }
        if doc.loaded != nil && !s.isOnline { return "已冻结 · 当前内容来自上次读取" }
        if doc.fromEarlierConnection { return "快照可能已过期 · 按 ⌘R 重新读取" }
        if doc.truncated { return "内容已截断" }
        if doc.loaded == nil && !s.isOnline { return "离线，等待恢复连接" }
        return ""
    }
    var body: some View {
        let request = key
        VStack(spacing: 0) {
            HStack(spacing: 9) {
                Text(doc.label).fontWeight(.semibold)
                Text(doc.namespace.isEmpty ? doc.name : doc.namespace + " / " + doc.name).foregroundStyle(
                    .secondary
                )
                .lineLimit(1).truncationMode(.middle).help(doc.description + "\n" + doc.uid)
                Spacer(minLength: 2)
                if !doc.isLog, doc.loaded != nil, !doc.truncated, doc.error.isEmpty {
                    Button {
                        comparing = true
                    } label: {
                        Label("对比", systemImage: "rectangle.split.2x1")
                    }
                    .buttonStyle(.borderless).help("比较不同实例的同类 YAML")
                    if ["deployments", "statefulsets", "daemonsets"].contains(doc.resource) {
                        Menu("变更…") {
                            ForEach(
                                ChangeAction.allCases.filter { $0 != .scale || doc.resource != "daemonsets" },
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
            if doc.isLog {
                HStack(spacing: 12) {
                    if !doc.containers.isEmpty {
                        Picker("容器", selection: edit(\.container)) {
                            ForEach(doc.containers, id: \.self) { Text($0).tag($0) }
                        }.frame(maxWidth: 235)
                    }
                    Picker("最近", selection: edit(\.tail)) {
                        ForEach([100, 200, 500, 1000, 2000], id: \.self) { Text("\($0) 行").tag($0) }
                    }.frame(width: 131)
                    Toggle("上一实例", isOn: edit(\.previous))
                    Spacer()
                    Toggle("自动刷新", isOn: edit(\.automatic, reload: false)).help("仅在此页可见时每 5 秒读取一次")
                }.controlSize(.small).padding(.horizontal, 14).padding(.bottom, 10).disabled(!s.isOnline)
            }
            if !message.isEmpty {
                Text(message).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14).padding(.bottom, 8).textSelection(.enabled)
            }
            Divider()
            if doc.body.isEmpty {
                VStack {
                    if doc.loaded != nil {
                        Text(doc.isLog ? "暂时没有日志" : "空文档")
                    } else if loading != nil {
                        Text("读取中…")
                    }
                }.foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                DocumentText(value: doc.body, stamp: doc.displayed, log: doc.isLog)
            }
            Divider()
            HStack {
                Text(doc.isLog ? "日志快照 · 分享前请检查敏感信息" : "只读 YAML · 已隐藏部分敏感字段")
                Spacer()
                Button("查找  ⌘F") { NotificationCenter.default.post(name: .documentFind, object: nil) }
                    .buttonStyle(.plain).disabled(doc.body.isEmpty)
            }.font(.caption).foregroundStyle(.secondary).padding(.horizontal, 13).frame(height: 26)
        }.font(.system(size: 12))
            .sheet(isPresented: $comparing) { CompareSheet(store: store, sourceID: s.id, tabID: doc.id) }
            .task(id: request) { await read(request) }
    }

    @MainActor private func read(_ request: ReadKey) async {
        guard request.online, let rpc = store.rpc else {
            loading = nil
            return
        }
        let profile = s.profile
        while !Task.isCancelled {
            guard store.selection == request.session, let state = store.current,
                state.isOnline, state.generation == request.generation, let current = state.currentDocument,
                current.id == request.id, current.revision == request.revision,
                current.automatic == request.automatic
            else { return }
            if current.requestPending || current.automatic {
                let mark = UUID()
                loading = mark
                let reply: DocumentReply
                do { reply = try await current.read(profile, via: rpc) } catch {
                    reply = DocumentReply(text: "", stage: "rpc", error: "读取失败，请检查连接后刷新。", truncated: false)
                }
                if loading == mark { loading = nil }
                guard !Task.isCancelled, store.selection == request.session, store.rpc === rpc,
                    let index = store.index, store.sessions[index].generation == request.generation,
                    store.sessions[index].isOnline, store.sessions[index].selectedTab == request.id,
                    store.sessions[index].profile == profile
                else { return }
                store.sessions[index].received(reply, for: current)
                if !reply.error.isEmpty { return }
            }
            if !request.automatic { return }
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
        }
    }
}

extension Notification.Name {
    static let documentFind = Notification.Name("MacubernetesDocumentFind")
}

private struct DocumentText: NSViewRepresentable {
    let value: String
    let stamp: UUID?
    let log: Bool
    @MainActor final class Coordinator: NSObject {
        weak var text: NSTextView?
        var stamp: UUID?
        @objc func find() {
            guard let text, let window = text.window else { return }
            window.makeFirstResponder(text)
            let item = NSMenuItem()
            item.tag = NSTextFinder.Action.showFindInterface.rawValue
            text.performTextFinderAction(item)
        }
        deinit { NotificationCenter.default.removeObserver(self) }
    }
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        let t = scroll.documentView as! NSTextView
        t.isEditable = false
        t.isSelectable = true
        t.isRichText = false
        t.usesFindBar = true
        t.isAutomaticLinkDetectionEnabled = false
        t.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        t.textContainerInset = NSSize(width: 12, height: 10)
        t.textContainer?.lineBreakMode = .byCharWrapping
        context.coordinator.text = t
        NotificationCenter.default.addObserver(
            context.coordinator, selector: #selector(Coordinator.find), name: .documentFind, object: nil)
        return scroll
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard context.coordinator.stamp != stamp, let t = context.coordinator.text else { return }
        let atEnd = t.visibleRect.maxY >= t.bounds.height - 5
        let first = context.coordinator.stamp == nil
        context.coordinator.stamp = stamp
        t.string = value
        if log && (first || atEnd) { t.scrollToEndOfDocument(nil) }
    }
}
