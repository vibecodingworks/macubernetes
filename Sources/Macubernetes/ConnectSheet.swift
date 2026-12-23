import SwiftUI
import Transport

extension ClusterInfo {
    static func inspected(_ raw: String) throws -> [ClusterInfo] {
        let entries = try JSONDecoder().decode([ClusterInfo].self, from: Data(raw.utf8))
        // SwiftUI Picker compares strings by canonical equivalence, while
        // client-go looks up UTF-8 bytes. Never offer two indistinguishable tags.
        guard !entries.isEmpty,
            entries.allSatisfy({ !$0.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }),
            Set(entries.map(\.name)).count == entries.count
        else { throw Failure("Context 名称为空或无法区分，请在配置中使用不同的名称。") }
        return entries
    }

    static func selected(_ name: String, in contexts: [ClusterInfo]) -> ClusterInfo? {
        contexts.first { $0.name.utf8.elementsEqual(name.utf8) }
    }

    func sourceIssue(ssh: Bool) -> String? {
        if let issue { return issue }
        if ssh && hasProxy == true { return "此 Context 已配置 proxy-url，请改用直连或移除代理。" }
        return nil
    }

    var identityLabel: String {
        guard user.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return user }
        return issue == nil ? "匿名（未指定用户）" : "请核对配置"
    }
}

extension Profile {
    // Inspect the exact final options before replacing an encrypted copy. The
    // preview can be older than the latest edits to SSH, TLS and namespace.
    @concurrent func validateDraft(contents: String, via rpc: EngineRPC) async throws {
        var copy = self
        copy.file = "managed://draft"
        let payload = try await copy.requestPayload(contents: contents)
        let raw = try await rpc.call("inspect", payload, timeout: 6)
        try Task.checkCancellation()
        try validateSelection(in: ClusterInfo.inspected(raw))
    }

    func validateSelection(in contexts: [ClusterInfo]) throws {
        guard let selected = ClusterInfo.selected(context, in: contexts) else {
            throw Failure("找不到原 Context，请重新选择。")
        }
        if let issue = selected.sourceIssue(ssh: ssh) ?? selected.optionsIssue { throw Failure(issue) }
        guard !selected.server.isEmpty else { throw Failure("API Server 需要有效的 HTTPS 地址。") }
        if !selected.exec.isEmpty && (!trustExec || execDigest.isEmpty || execDigest != selected.execDigest) {
            throw Failure("请重新核对并授权外部认证程序。")
        }
    }
}

struct ConnectSheet: View {
    @ObservedObject var store: Workspace
    @LocalState var draft: Profile
    @LocalState private var contexts = [ClusterInfo]()
    @LocalState private var choices = [DiscoveredFile]()
    @LocalState private var message = ""
    @LocalState private var finding = ""
    @LocalState private var sourceText = ""
    @LocalState private var inspectedText = ""
    @LocalState private var checkedFile = ""
    @LocalState private var success = false
    @LocalState private var advanced = false
    @LocalState private var reveal = false
    @LocalState private var rejectedKey = false
    @LocalState private var sourceIssue: String?
    private enum Activity { case inspecting, testing, saving }
    @LocalState private var activity = Activity.inspecting
    @LocalState private var task: Task<Void, Never>?
    @LocalState private var requestID = UUID()
    private var info: ClusterInfo? { ClusterInfo.selected(draft.context, in: contexts) }
    private var existing: Bool { store.sessions.contains(where: { $0.id == draft.id }) }
    private var inputIssue: String? {
        if let sourceIssue { return sourceIssue }
        if rejectedKey { return "已拦截私钥正文。请选择私钥文件，或清空此项使用默认身份。" }
        return draft.metadataIssue ?? info?.sourceIssue(ssh: draft.ssh)
    }
    private var keyPath: Binding<String> {
        Binding(
            get: { draft.key },
            set: { value in
                rejectedKey = Profile.containsKeyMaterial(value)
                draft.key = rejectedKey ? "" : value
            })
    }
    private var ready: Bool {
        guard inputIssue == nil, let info, !info.server.isEmpty, store.rpc != nil,
            !draft.name.trimmingCharacters(in: .whitespaces).isEmpty,
            checkedFile == draft.file,
            draft.demo || (!sourceText.isEmpty && sourceText.utf8.elementsEqual(inspectedText.utf8))
        else { return false }
        return (!draft.ssh || !draft.host.isEmpty) && (info.exec.isEmpty || draft.trustExec)
    }
    private func selectFile(_ title: String, _ action: @escaping (URL) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        panel.prompt = "选择"
        panel.title = title
        if panel.runModal() == NSApplication.ModalResponse.OK, let file = panel.url { action(file) }
    }
    private func fileInput(_ label: String, _ field: Binding<String>, _ hint: String) -> some View {
        LabeledContent(label) {
            HStack {
                TextField(hint, text: field).labelsHidden().truncationMode(.middle)
                Button("选择…") { selectFile(label) { field.wrappedValue = $0.path } }
            }
        }
    }
    private var source: some View {
        Section {
            if draft.demo {
                LabeledContent("kubeconfig", value: "本机实验环境 · 临时文件")
            } else {
                HStack(spacing: 10) {
                    Label("kubeconfig", systemImage: "lock.doc")
                    Spacer()
                    Menu {
                        if !choices.isEmpty {
                            Section("~/.kube") {
                                ForEach(choices) { item in
                                    Button("\(item.label)  ·  \(item.contexts) 个 Context") {
                                        loadCopy(URL(fileURLWithPath: item.file))
                                    }
                                }
                            }
                        } else {
                            Text(finding.isEmpty ? "未在 ~/.kube 发现配置" : finding)
                        }
                        Divider()
                        Button("选择文件…") { selectFile("导入 kubeconfig") { loadCopy($0) } }
                        Button("重新扫描 ~/.kube") { Task { await discover() } }
                    } label: {
                        Label("从本机导入", systemImage: "folder")
                    }
                    .fixedSize()
                    Button("粘贴") {
                        guard let value = NSPasteboard.general.string(forType: .string) else {
                            rejectSource("剪贴板中没有可用的文本。请重新粘贴或导入。")
                            return
                        }
                        acceptSource(value, base: nil, editing: false, replacement: true)
                    }
                }
                if sourceText.isEmpty || reveal {
                    VStack(alignment: .trailing, spacing: 5) {
                        ConfigTextInput(
                            text: Binding(
                                get: { sourceText },
                                set: { value in
                                    acceptSource(value, base: draft.baseDir, editing: true)
                                }),
                            replaceAll: { acceptSource($0, base: nil, editing: false, replacement: true) },
                            tooLarge: rejectOversize
                        ).frame(height: 116).background(Color.surface, in: RoundedRectangle(cornerRadius: 7))
                            .clipShape(RoundedRectangle(cornerRadius: 7))
                            .overlay(alignment: .topLeading) {
                                if sourceText.isEmpty {
                                    Text("在这里粘贴 kubeconfig 内容").foregroundStyle(.tertiary).padding(11)
                                        .allowsHitTesting(false)
                                }
                            }.privacySensitive()
                        if !sourceText.isEmpty {
                            Button("隐藏内容") { reveal = false }.buttonStyle(.link).font(.callout)
                        }
                    }
                } else {
                    HStack {
                        if info != nil && inputIssue == nil {
                            Image(systemName: "checkmark.circle.fill").foregroundStyle(Color.khGreen)
                        } else {
                            Image(systemName: "doc.text").foregroundStyle(.secondary)
                        }
                        Text(
                            contexts.isEmpty
                                ? (task == nil ? "请检查 kubeconfig" : "正在解析…") : "已识别 \(contexts.count) 个 Context"
                        )
                        .foregroundStyle(.secondary)
                        Spacer()
                        Button("查看和编辑…") { reveal = true }
                    }
                }
            }
            if !contexts.isEmpty {
                Picker("Context", selection: Binding(get: { info?.name ?? "" }, set: { choose($0) })) {
                    if info == nil { Text("原 Context 已不存在，请重新选择").tag("") }
                    ForEach(contexts) { c in Text(c.name).tag(c.name) }
                }.disabled(draft.demo)
                if let info {
                    LabeledContent("API Server", value: info.server.isEmpty ? "不可用" : info.server)
                    LabeledContent("身份", value: info.identityLabel)
                    if !info.exec.isEmpty {
                        Toggle("信任并允许运行外部认证程序  \(info.exec)", isOn: $draft.trustExec)
                        Text("外部程序可在这台 Mac 执行命令。请先核对配置和程序，授权仅在本次启动有效。").font(.caption).foregroundStyle(.orange)
                    }
                }
            }
            TextField("显示名称", text: $draft.name, prompt: Text("默认使用 Context")).disabled(draft.demo)
            TextField("Namespace", text: $draft.namespace, prompt: Text("留空查看全部，权限有限时可指定一个")).disabled(draft.demo)
        } header: {
            Text("Kubernetes")
        } footer: {
            if !draft.demo {
                Text("配置仅在 Macubernetes 内加密保存，不会修改 ~/.kube 或切换 kubectl 的当前 Context。")
                if let base = draft.baseDir, !base.isEmpty {
                    Text("配置引用的相对路径以 " + base + " 为准。").lineLimit(1).truncationMode(.middle).help(base)
                }
            }
        }
    }
    private var network: some View {
        Section {
            Picker("访问方式", selection: $draft.ssh) {
                Text("直连").tag(false)
                Text("SSH Tunnel").tag(true)
            }.pickerStyle(.segmented)
            if draft.ssh {
                TextField("跳板机", text: $draft.host, prompt: Text("SSH Host 别名或主机名"))
                HStack {
                    TextField("SSH 用户", text: $draft.user, prompt: Text("继承 SSH 配置"))
                    Divider().frame(height: 16).padding(.horizontal, 6)
                    TextField("端口", text: $draft.port, prompt: Text("默认 22")).frame(width: 123)
                }
                fileInput("私钥文件路径", keyPath, "如 ~/.ssh/id_ed25519，留空使用 SSH Agent 或本机配置")
                    .id(rejectedKey)
                TextField("远端目标", text: $draft.target, prompt: Text("host:port · 默认使用原 API 地址"))
            }
            DisclosureGroup("高级选项", isExpanded: $advanced) {
                TextField("TLS 名称", text: $draft.tlsName, prompt: Text("默认沿用 kubeconfig"))
                if draft.ssh {
                    fileInput("SSH 配置", $draft.sshConfig, "~/.ssh/config")
                    fileInput("已知主机", $draft.sshKnownHosts, "~/.ssh/known_hosts")
                }
            }
        } header: {
            Text("网络")
        } footer: {
            if draft.ssh { Text("使用系统 OpenSSH，严格校验主机。请先核对跳板机指纹并完成非交互认证。") }
        }
    }
    private var sheetHeight: CGFloat {
        let rows: CGFloat = contexts.isEmpty ? 0 : 106
        let source: CGFloat = draft.demo ? 0 : (sourceText.isEmpty || reveal ? 89 : 0)
        let extra: CGFloat = draft.ssh ? 163 : (advanced ? 36 : 0)
        return min(529 + rows + source + extra, 756, (NSScreen.main?.visibleFrame.height ?? 860) - 104)
    }
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text(
                    draft.demo
                        ? "实验集群连接" : (existing ? "编辑连接" : "添加集群")
                ).font(.system(size: 14, weight: .semibold))
                Spacer()
                if draft.demo { Text("临时试用 · 不保存").foregroundStyle(.secondary) }
            }.padding(.horizontal, 22).padding(.top, 19)
            Form {
                source
                network
            }.formStyle(.grouped).scrollContentBackground(.hidden)
                .disabled(task != nil && activity != .inspecting)
            HStack(spacing: 8) {
                if let issue = inputIssue {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Color.khOrange)
                    Text(issue).lineLimit(3).help(issue)
                    if rejectedKey { Button("清空") { rejectedKey = false } }
                } else if task != nil && activity != .inspecting {
                    ProgressView().controlSize(.small)
                    Text(activity == .testing ? "正在测试连接…" : "正在保存…").foregroundStyle(.secondary)
                } else if !message.isEmpty {
                    Image(systemName: success ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(success ? Color.khGreen : Color.khOrange)
                    Text(message).lineLimit(3).help(message).textSelection(.enabled)
                } else {
                    EmptyView()
                }
                Spacer()
            }.font(.callout).padding(.horizontal, 22).frame(
                height: inputIssue == nil && message.isEmpty && (task == nil || activity == .inspecting) ? 0 : 46)
            HStack {
                if task != nil && activity == .testing {
                    Button("取消测试") { cancel() }
                } else {
                    Button("测试连接") { test() }.disabled(!ready || task != nil)
                }
                Spacer()
                Button(draft.demo ? "关闭" : "取消") {
                    cancel()
                    store.editing = nil
                }.keyboardShortcut(.cancelAction)
                if !draft.demo {
                    Button("保存并连接") { save() }.buttonStyle(.borderedProminent).disabled(!ready || task != nil)
                }
            }.padding(.horizontal, 20).padding(.bottom, 18)
        }
        .frame(width: 608, height: sheetHeight)
        .background(WindowBackdrop())
        .task {
            if draft.demo {
                inspect()
                return
            }
            let original = draft
            draft.file = "managed://draft"
            let current = requestID
            if let id = original.managedID {
                do {
                    let text = try await ConfigVault.shared.read(id)
                    if current == requestID && !Task.isCancelled {
                        acceptSource(text, base: original.baseDir, editing: false)
                    }
                } catch {
                    if current == requestID && !Task.isCancelled { message = error.localizedDescription }
                }
            } else if !original.file.isEmpty {
                // Old profiles retain their read-only path until the user saves a copy.
                loadCopy(URL(fileURLWithPath: (original.file as NSString).expandingTildeInPath), restoring: true)
            }
            if !Task.isCancelled { await discover() }
        }
        .onDisappear {
            cancel()
            sourceText = ""
            inspectedText = ""
        }
        .onChange(of: draft) { _, _ in if task == nil { message = "" } }
    }
    private func rejectSource(_ reason: String) {
        invalidate()
        sourceIssue = reason
        store.inspectObserver?(draft, [])
    }
    private func rejectOversize() {
        rejectSource("kubeconfig 超过 8 MiB，未替换原内容。请重新粘贴或导入。")
    }
    private func acceptSource(_ value: String, base: String?, editing: Bool, replacement: Bool = false) {
        guard value.utf8.count <= Profile.kubeconfigLimit else {
            rejectOversize()
            return
        }
        if replacement && value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            rejectSource("没有可用的配置内容。请重新粘贴或导入。")
            return
        }
        invalidate()
        // Reimporting a saved instance must not silently switch its context
        // or namespace just because the new file changed current-context.
        if (replacement || value.isEmpty) && !existing {
            if draft.name == draft.context { draft.name = "" }
            draft.context = ""
            draft.namespace = ""
        }
        draft.file = "managed://draft"
        draft.baseDir = value.isEmpty ? nil : base
        sourceText = value
        reveal = editing
        if !value.isEmpty { inspect(debounce: editing) }
    }
    private func discover() async {
        if benchMode && (!qaMode || SelfCheckPaths.sandbox == nil) { return }
        guard let rpc = store.rpc else {
            finding = "引擎未就绪，请稍后刷新"
            return
        }
        finding = "扫描中…"
        do {
            let data = try await rpc.call("discover", "{}", timeout: 6)
            choices = try JSONDecoder().decode([DiscoveredFile].self, from: Data(data.utf8))
            finding = ""
        } catch { finding = "未能读取，可手动选择文件" }
    }
    private func loadCopy(_ url: URL, restoring: Bool = false) {
        invalidate()
        activity = .inspecting
        let request = requestID
        task = Task {
            do {
                let input = try await Profile.importFile(url)
                guard requestID == request else { return }
                acceptSource(
                    input, base: url.deletingLastPathComponent().path, editing: false, replacement: !restoring)
            } catch { finish(request, error) }
        }
    }
    private func profile() -> Profile {
        var p = draft
        p.execDigest = p.trustExec ? (info?.execDigest ?? "") : ""
        return p
    }
    private func invalidate() {
        cancel()
        sourceIssue = nil
        contexts = []
        checkedFile = ""
        inspectedText = ""
        draft.trustExec = false
        draft.execDigest = ""
    }
    private func choose(_ id: String) {
        guard let selected = ClusterInfo.selected(id, in: contexts) else { return }
        if draft.name.isEmpty || draft.name == draft.context { draft.name = id }
        if !draft.context.utf8.elementsEqual(id.utf8) {
            draft.trustExec = false
            draft.namespace = selected.namespace
        }
        draft.context = id
    }
    private func cancel() {
        requestID = UUID()
        task?.cancel()
        task = nil
        message = ""
        success = false
    }
    private func finish(_ id: UUID, _ e: Error) {
        if id == requestID {
            task = nil
            success = false
            message = e.localizedDescription
        }
    }
    private func inspect(debounce: Bool = false) {
        cancel()
        guard let rpc = store.rpc else {
            message = "引擎尚未就绪，请稍后重新导入。"
            return
        }
        let request = requestID
        let p = draft
        let text = draft.demo ? nil : sourceText
        activity = .inspecting
        task = Task {
            do {
                if debounce { try await Task.sleep(for: .milliseconds(320)) }
                try Task.checkCancellation()
                let raw = try await rpc.call("inspect", try await p.requestPayload(contents: text), timeout: 6)
                guard request == requestID else { return }
                contexts = try ClusterInfo.inspected(raw)
                checkedFile = p.file
                inspectedText = text ?? ""
                if !existing, draft.context.isEmpty, let first = contexts.first, first.needsSelection != true {
                    choose(first.name)
                }
                if info?.execDigest != draft.execDigest { draft.trustExec = false }
                store.inspectObserver?(draft, contexts.map(\.name))
                task = nil
            } catch {
                if requestID == request { contexts = [] }
                finish(request, error)
            }
        }
    }
    private func test() {
        guard ready, task == nil else { return }
        cancel()
        guard let rpc = store.rpc else { return }
        let request = requestID
        let p = profile()
        let text = draft.demo ? nil : sourceText
        activity = .testing
        task = Task {
            do {
                let raw = try await rpc.call("test", try await p.requestPayload(contents: text), timeout: 26)
                guard request == requestID else { return }
                task = nil
                guard p == profile() else { return }
                let e = try JSONDecoder().decode(Event.self, from: Data(raw.utf8))
                success = e.state == "online"
                message = success ? "连接通过 · \(e.version) · Pods 可读" : e.stage.uppercased() + " · " + e.message
            } catch { finish(request, error) }
        }
    }
    private func save() {
        cancel()
        let request = requestID
        let p = profile()
        guard !draft.demo, ready else { return }
        let text = sourceText
        activity = .saving
        task = Task {
            do { try await store.saveDraft(p, contents: text) } catch { finish(request, error) }
        }
    }
}

/// Plain text only. Avoid smart quotes, substitutions and an undo history of credentials.
private struct ConfigTextInput: NSViewRepresentable {
    @Binding var text: String
    let replaceAll: (String) -> Void
    let tooLarge: () -> Void
    @MainActor final class Coordinator: NSObject, NSTextViewDelegate {
        var input: ConfigTextInput
        var replacing = false
        init(_ input: ConfigTextInput) { self.input = input }
        func textView(_ textView: NSTextView, shouldChangeTextIn range: NSRange, replacementString value: String?)
            -> Bool
        {
            // Reject a large paste before AppKit lays it out or the old context can be reused.
            if let value {
                let limit = Profile.kubeconfigLimit
                let added = value.utf8.count
                let existing = textView.string
                if added > limit || existing.utf8.count > limit - added {
                    // The replacement range is UTF-16. Count removed bytes, including
                    // multibyte comments, only when we are near the UTF-8 limit.
                    guard added <= limit, let cut = Range(range, in: existing),
                        existing.utf8.count - existing[cut].utf8.count <= limit - added
                    else {
                        replacing = false
                        input.tooLarge()
                        return false
                    }
                }
            }
            replacing =
                range.location == 0 && range.length == (textView.string as NSString).length
                && (value?.utf8.count ?? 0) > 1
            return true
        }
        func textDidChange(_ notification: Notification) {
            guard let t = notification.object as? NSTextView, !t.hasMarkedText() else { return }
            if replacing { input.replaceAll(t.string) } else { input.text = t.string }
            replacing = false
            if !input.text.utf8.elementsEqual(t.string.utf8) { t.string = input.text }
        }
    }
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        let t = scroll.documentView as! NSTextView
        t.isRichText = false
        t.allowsUndo = false
        t.drawsBackground = false
        t.isAutomaticQuoteSubstitutionEnabled = false
        t.isAutomaticDashSubstitutionEnabled = false
        t.isAutomaticTextReplacementEnabled = false
        t.isAutomaticSpellingCorrectionEnabled = false
        t.isAutomaticLinkDetectionEnabled = false
        t.isAutomaticDataDetectionEnabled = false
        t.isContinuousSpellCheckingEnabled = false
        t.textContainerInset = NSSize(width: 7, height: 10)
        t.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        t.setAccessibilityLabel("kubeconfig 内容")
        t.identifier = .init("kubeconfig.input")
        t.delegate = context.coordinator
        if text.isEmpty {
            DispatchQueue.main.async { [weak t] in
                guard let t, let window = t.window, t.string.isEmpty else { return }
                window.makeFirstResponder(t)
            }
        }
        scroll.drawsBackground = false
        return scroll
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.input = self
        guard let t = scroll.documentView as? NSTextView, !t.hasMarkedText() else { return }
        if !t.string.utf8.elementsEqual(text.utf8) { t.string = text }
    }
}
