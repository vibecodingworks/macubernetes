import SwiftUI
import Transport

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
    @LocalState private var managed = false
    @LocalState private var reveal = false
    @LocalState private var rejectedKey = false
    @LocalState private var task: Task<Void, Never>?
    @LocalState private var requestID = UUID()
    private var info: ClusterInfo? { contexts.first { $0.name == draft.context } }
    private var inputIssue: String? {
        rejectedKey ? "已拦截私钥正文。请选择私钥文件，或清空此项使用默认身份。" : draft.metadataIssue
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
            checkedFile == draft.file, !managed || sourceText == inspectedText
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
            if !draft.demo {
                Picker("来源", selection: Binding(get: { managed }, set: { changeMode($0) })) {
                    Text("本机文件 · 只读").tag(false)
                    Text("独立配置 · 加密").tag(true)
                }.pickerStyle(.segmented)
            }
            if managed {
                HStack {
                    Label("独立 kubeconfig", systemImage: "lock.doc")
                    Spacer()
                    Button("导入副本…") { selectFile("导入副本") { loadCopy($0) } }
                    Button(reveal ? "隐藏内容" : "编辑 YAML") { reveal.toggle() }
                    Button("解析") { inspect() }.disabled(sourceText.isEmpty || task != nil)
                }
                if reveal {
                    TextEditor(
                        text: Binding(
                            get: { sourceText },
                            set: { value in
                                invalidate()
                                sourceText = value
                            })
                    ).font(.system(size: 12, design: .monospaced)).autocorrectionDisabled(true)
                        .scrollContentBackground(.hidden).padding(7).frame(height: 140)
                        .background(Color.surface, in: RoundedRectangle(cornerRadius: 9))
                        .overlay(alignment: .topLeading) {
                            if sourceText.isEmpty {
                                Text("粘贴 kubeconfig YAML，然后点击「解析」").foregroundStyle(.tertiary).padding(12)
                                    .allowsHitTesting(false)
                            }
                        }
                        .accessibilityLabel("独立 kubeconfig YAML")
                }
                if let base = draft.baseDir, !base.isEmpty {
                    LabeledContent("相对路径基准") {
                        Text(base).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary).help(base)
                        Button("清除") {
                            invalidate()
                            draft.baseDir = nil
                        }
                    }
                }
            } else {
                if !draft.demo {
                    HStack(spacing: 10) {
                        Image(systemName: "folder").foregroundStyle(.blue)
                        Text("~/.kube").font(.body.monospaced())
                        Spacer()
                        if choices.isEmpty {
                            Text(finding.isEmpty ? "未发现配置" : finding).foregroundStyle(.secondary).font(.callout)
                        } else {
                            Menu {
                                ForEach(choices) { c in
                                    Button("\(c.label)    ·    \(c.contexts) 个 Context") { useFile(c.file) }
                                }
                            } label: {
                                Text(
                                    choices.contains(where: { $0.file == draft.file })
                                        ? (draft.file as NSString).lastPathComponent
                                        : "发现 \(choices.count) 个配置，选择文件")
                            }.frame(maxWidth: 245)
                        }
                        IconAction("arrow.clockwise", "重新扫描 ~/.kube") { Task { await discover() } }
                    }
                }
                LabeledContent("kubeconfig") {
                    HStack {
                        TextField(
                            "~/.kube/config",
                            text: Binding(
                                get: { draft.demo ? "本机实验环境 · 临时文件" : draft.file },
                                set: { v in
                                    invalidate()
                                    draft.file = v
                                })
                        )
                        .labelsHidden().truncationMode(.middle).onSubmit { inspect() }
                        Button("选择…") { selectFile("kubeconfig") { useFile($0.path) } }
                        Button("读取") { inspect() }.disabled(draft.file.isEmpty || task != nil)
                    }
                }.disabled(draft.demo)
            }
            if !contexts.isEmpty {
                Picker("Context", selection: Binding(get: { draft.context }, set: { choose($0) })) {
                    ForEach(contexts) { c in Text(c.name).tag(c.name) }
                }.disabled(draft.demo)
                if let info {
                    LabeledContent("API Server", value: info.server.isEmpty ? "需要有效的 HTTPS 地址" : info.server)
                    LabeledContent("身份", value: info.user.isEmpty ? "未指定" : info.user)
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
            if draft.demo {
                EmptyView()
            } else if managed {
                Text("在本机独立加密保存，密钥由钥匙串管理。不会修改 ~/.kube。仅复制 YAML，引用的证书、密钥等文件仍需可用。")
            } else {
                Text("仅在 Macubernetes 中切换 Context，kubectl 的默认配置保持不变。")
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
        let source: CGFloat = managed && reveal ? 126 : 0
        let extra: CGFloat = draft.ssh ? 163 : (advanced ? 36 : 0)
        return min(529 + rows + source + extra, 756, (NSScreen.main?.visibleFrame.height ?? 860) - 104)
    }
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text(
                    draft.demo
                        ? "实验集群连接" : (store.sessions.contains(where: { $0.id == draft.id }) ? "编辑连接" : "添加集群")
                ).font(.system(size: 14, weight: .semibold))
                Spacer()
                if draft.demo { Text("临时试用 · 不保存").foregroundStyle(.secondary) }
            }.padding(.horizontal, 22).padding(.top, 19)
            Form {
                source
                network
            }.formStyle(.grouped).scrollContentBackground(.hidden)
            HStack(spacing: 8) {
                if let issue = inputIssue {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Color.khOrange)
                    Text(issue).lineLimit(3).help(issue)
                    if rejectedKey { Button("清空") { rejectedKey = false } }
                } else if task != nil {
                    ProgressView().controlSize(.small)
                    Text("正在处理，可随时停止").foregroundStyle(.secondary)
                } else if !message.isEmpty {
                    Image(systemName: success ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(success ? Color.khGreen : Color.khOrange)
                    Text(message).lineLimit(3).help(message).textSelection(.enabled)
                } else {
                    EmptyView()
                }
                Spacer()
            }.font(.callout).padding(.horizontal, 22).frame(
                height: inputIssue == nil && message.isEmpty && task == nil ? 0 : 46)
            HStack {
                if task != nil { Button("停止") { cancel() } } else { Button("测试连接") { test() }.disabled(!ready) }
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
            if let id = draft.managedID {
                managed = true
                do {
                    sourceText = try await ConfigVault.shared.read(id)
                    inspect()
                } catch { message = error.localizedDescription }
            } else {
                if !draft.file.isEmpty { inspect() }
                if !draft.demo { await discover() }
            }
        }
        .onDisappear {
            cancel()
            sourceText = ""
            inspectedText = ""
        }
        .onChange(of: draft) { _, _ in if task == nil { message = "" } }
    }
    private func changeMode(_ value: Bool) {
        guard managed != value else { return }
        invalidate()
        managed = value
        reveal = value
        draft.file = value ? "managed://draft" : ""
        draft.baseDir = nil
        draft.context = ""
        sourceText = ""
        if !value { Task { await discover() } }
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
    private func useFile(_ path: String) {
        invalidate()
        draft.file = path
        draft.baseDir = nil
        inspect()
    }
    private func loadCopy(_ url: URL) {
        invalidate()
        let request = requestID
        task = Task {
            do {
                let input = try await Profile.importFile(url)
                guard requestID == request else { return }
                draft.file = "managed://draft"
                sourceText = input
                reveal = false
                draft.baseDir = url.deletingLastPathComponent().path
                task = nil
                inspect()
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
        contexts = []
        checkedFile = ""
        inspectedText = ""
        draft.trustExec = false
        draft.execDigest = ""
    }
    private func choose(_ id: String) {
        if draft.name.isEmpty || draft.name == draft.context { draft.name = id }
        if draft.context != id {
            draft.trustExec = false
            draft.namespace = contexts.first { $0.name == id }?.namespace ?? ""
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
    private func inspect() {
        cancel()
        guard let rpc = store.rpc else {
            message = "引擎尚未就绪，请稍后读取。"
            return
        }
        let request = requestID
        let p = draft
        let text = managed ? sourceText : nil
        task = Task {
            do {
                let raw = try await rpc.call("inspect", try p.requestPayload(contents: text), timeout: 6)
                guard request == requestID else { return }
                contexts = try JSONDecoder().decode([ClusterInfo].self, from: Data(raw.utf8))
                checkedFile = p.file
                inspectedText = text ?? ""
                if !contexts.contains(where: { $0.name == draft.context }), let first = contexts.first {
                    choose(first.name)
                }
                if info?.execDigest != draft.execDigest { draft.trustExec = false }
                task = nil
            } catch {
                if requestID == request { contexts = [] }
                finish(request, error)
            }
        }
    }
    private func test() {
        cancel()
        guard let rpc = store.rpc else { return }
        let request = requestID
        let p = profile()
        let text = managed ? sourceText : nil
        task = Task {
            do {
                let raw = try await rpc.call("test", try p.requestPayload(contents: text), timeout: 26)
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
        let text = managed ? sourceText : nil
        task = Task {
            do { try await store.saveDraft(p, contents: text) } catch { finish(request, error) }
        }
    }
}
