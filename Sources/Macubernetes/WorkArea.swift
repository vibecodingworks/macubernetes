import SwiftUI

struct WorkArea: View {
    @ObservedObject var store: Workspace
    @Binding var s: Session
    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 0) {
                if !s.isOnline {
                    notice
                    Divider()
                }
                let tabs = store.workspaceTabs(in: s)
                if !tabs.isEmpty { WorkspaceTabs(store: store, s: $s, tabs: tabs) }
                if let doc = s.currentDocument {
                    DocumentPage(store: store, s: $s, doc: doc).id(doc.id)
                } else if let terminal = store.selectedRemoteShell(in: s) {
                    StreamPanel(stream: terminal).id(terminal.tabID)
                } else if let terminal = store.selectedNodeShell(in: s) {
                    NodeTerminalView(terminal: terminal).id(terminal.id)
                } else {
                    switch s.route {
                    case .pods:
                        PodBrowser(store: store, s: $s, inspectorWidth: $store.layout.inspectorWidth)
                    case .connection: ConnectionDetails(store: store, s: $s)
                    case .nodes, .groups: DirectoryBrowser(store: store, s: $s)
                    case .helm, .secrets: ExtraBrowser(store: store, s: $s).id(s.id + s.route.rawValue)
                    case .summary: PodReport(s: $s)
                    default: CatalogBrowser(store: store, s: $s) { item in s.open(item) }
                    }
                }
            }.frame(maxWidth: .infinity, minHeight: 276, maxHeight: .infinity)
                .alert("当前实例已打开 12 个文档标签", isPresented: $s.tooManyTabs) {
                    Button("知道了") {}
                } message: {
                    Text("请先关闭不再使用的标签，再打开新内容。")
                }
            if let log = s.dockedLog {
                PaneDivider(size: $s.podLogHeight, limits: 155...310, vertical: true, reversed: true)
                DocumentPage(store: store, s: $s, doc: log, docked: true).id(log.id).frame(height: s.podLogHeight)
            } else if s.showDock {
                PaneDivider(
                    size: $store.layout.dockHeight, limits: 106...225, vertical: true, reversed: true)
                VStack(spacing: 0) {
                    HStack(spacing: 6) {
                        ForEach([false, true], id: \.self) { changes in
                            let active = s.changesTab == changes
                            Button {
                                s.changesTab = changes
                            } label: {
                                Label(
                                    changes ? "资源变化" : "连接诊断",
                                    systemImage: changes ? "list.bullet.rectangle" : "waveform.path.ecg"
                                )
                                .font(.callout.weight(.medium)).foregroundStyle(
                                    active ? Color.accentColor : Color.secondary
                                )
                                .padding(.horizontal, 11).frame(height: 28)
                                .background(active ? Color.accentColor.opacity(0.11) : Color.clear, in: Capsule())
                            }.buttonStyle(HoverAction())
                        }
                        Spacer()
                        if s.profile.demo { Text("本机实验环境").foregroundStyle(.secondary).font(.caption) }
                        IconAction("xmark", "收起底部面板") { s.showDock = false }
                    }.padding(.horizontal, 12).padding(.top, 7).padding(.bottom, 1)
                    Divider().opacity(0.36).padding(.horizontal, 16)
                    LogPane(entries: s.changesTab ? s.changes : s.logs).id(s.changesTab)
                }.frame(height: store.layout.dockHeight).background(Color.primary.opacity(0.016))
            }
        }
    }
    private var notice: some View {
        HStack(spacing: 8) {
            if s.offline || s.state == "idle" {
                Image(systemName: s.stale ? "clock.arrow.circlepath" : "info.circle").foregroundStyle(
                    s.tint)
            } else {
                ProgressView().controlSize(.small)
            }
            Text(s.stale ? "离线快照  " + clockStamp(s.updated) : s.stateText).fontWeight(.semibold)
                .monospacedDigit()
            Text(s.message).lineLimit(2).help(s.message).foregroundStyle(.secondary)
            Spacer(minLength: 0)
            if let retry = s.retryDate {
                TimelineView(.periodic(from: Date(), by: 1)) { t in
                    Text("\(max(0,Int(ceil(retry.timeIntervalSince(t.date))))) 秒后重试").monospacedDigit()
                }
            }
            if s.state == "blocked" { Button("检查配置") { store.editing = s.profile } }
            if s.offline || s.stale || s.state == "idle" {
                Button(s.active ? "立即重试" : "连接") { store.requestConnection(s.id) }
            }
        }.font(.callout).padding(.horizontal, 15).padding(.vertical, 8).background(s.tint.opacity(0.1))
    }
}

struct PodBrowser: View {
    @Environment(\.workspaceTheme) private var theme
    let store: Workspace
    @Binding var s: Session
    @FocusState private var focus: Bool
    @Binding var inspectorWidth: CGFloat
    @LocalState private var usageRefresh = UUID()

    private var usageRequest: PodUsageRequest? {
        guard s.isOnline, s.updated != nil, let rpc = store.rpc else { return nil }
        return PodUsageRequest(
            instance: s.id, connection: s.connectionEpoch, access: s.accessEpoch,
            engine: ObjectIdentifier(rpc), refresh: usageRefresh)
    }

    var body: some View {
        let rows = s.filtered
        let chosen = s.selected.flatMap { id in rows.first(where: { $0.uid == id }) } ?? rows.first
        let menuOrigin = PodMenuOrigin(s)
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text("Pods").font(.system(size: 13, weight: .medium))
                Text("\(rows.count)").monospacedDigit().foregroundStyle(.secondary).font(.callout)
                Image(systemName: "chevron.right").font(.system(size: 9)).foregroundStyle(.tertiary)
                if !s.node.isEmpty {
                    Button(s.node + "  ×") { s.node = "" }.controlSize(.small)
                        .lineLimit(1).truncationMode(.middle).help(s.node)
                }
                if s.profile.namespace.isEmpty {
                    ResourceNamespacePicker(
                        options: s.resourceNamespaceOptions,
                        selection: Binding(
                            get: { s.resourceNamespaces },
                            set: {
                                if menuOrigin == PodMenuOrigin(s), store.selection == s.id,
                                    s.route == .pods, s.currentDocument == nil
                                {
                                    s.setResourceNamespaces($0)
                                }
                            }),
                        loadOptions: { await store.loadResourceNamespaces(in: s, route: .pods) },
                        accessibilityID: "pods.namespaces", allowsManualEntry: true
                    ).id([s.accessEpoch, s.connectionEpoch])
                } else {
                    Text(s.profile.namespace).font(.callout).lineLimit(1).truncationMode(.middle)
                        .frame(maxWidth: 185, alignment: .leading)
                        .help("此连接仅访问命名空间 " + s.profile.namespace)
                }
                Spacer(minLength: 4)
                Button {
                    s.attentionOnly.toggle()
                } label: {
                    HStack(spacing: 5) {
                        Image(
                            systemName: s.attentionOnly
                                ? "line.3.horizontal.decrease.circle.fill" : "exclamationmark.triangle")
                        Text("需关注").fontWeight(.medium)
                        Text("\(s.attentionCount)").monospacedDigit()
                        if s.attentionOnly { Image(systemName: "xmark").font(.system(size: 9, weight: .semibold)) }
                    }
                    .font(.system(size: 12))
                    .foregroundStyle(
                        s.attentionOnly
                            ? Color.accentColor
                            : (s.attentionCount > 0 ? Color(nsColor: PodHealth.unready.ink(in: theme)) : .secondary)
                    )
                    .padding(.horizontal, 8).frame(height: 23)
                    .background(
                        s.attentionOnly ? Color.accentColor.opacity(0.12) : .clear,
                        in: RoundedRectangle(cornerRadius: 6)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(HoverAction()).fixedSize()
                .accessibilityIdentifier("pods.attention")
                .accessibilityValue(s.attentionOnly ? "已选中" : "未选中")
                .help(s.attentionOnly ? "取消状态筛选" : "仅显示故障、未就绪或状态未知的 Pod")
                HStack(spacing: 4) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("筛选", text: $s.search).textFieldStyle(.plain).focused($focus)
                    if !s.search.isEmpty {
                        Button {
                            s.search = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                        }.buttonStyle(.plain)
                    }
                }.font(.system(size: 12)).padding(.horizontal, 8).frame(
                    minWidth: 85, idealWidth: 156, maxWidth: 200, minHeight: 23
                )
                .background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 6))
                .onReceive(
                    NotificationCenter.default.publisher(for: Notification.Name("MacubernetesSearch"))
                ) {
                    _ in
                    focus = true
                }
            }.padding(.horizontal, 15).frame(height: 36)
            Divider().opacity(0.36)
            if s.isOnline, let notice = s.podUsage.state.notice, !rows.isEmpty {
                Label(notice, systemImage: s.podUsage.state == .forbidden ? "lock" : "chart.bar.xaxis")
                    .font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 15).padding(.vertical, 4)
                    .accessibilityIdentifier("pods.usage.notice")
                Divider().opacity(0.36)
            }
            GeometryReader { area in
                HStack(spacing: 0) {
                    GeometryReader { geo in
                        PodGrid(
                            rows: rows, connection: s.id, revision: s.updated,
                            filters: [s.node, s.search, String(s.attentionOnly)] + s.resourceNamespaces.sorted(),
                            usage: s.visiblePodUsage,
                            selected: chosen?.uid, width: geo.size.width, openLogs: { s.open($0, logs: true) },
                            canRunMenu: { pod, action in
                                menuOrigin == PodMenuOrigin(s) && canRun(action, pod: pod, in: s)
                            },
                            runMenu: { pod, action in run(action, pod: pod, origin: menuOrigin) }
                        ) { id in
                            if s.selected != id { s.selected = id }
                        }
                        .overlay {
                            if rows.isEmpty {
                                ContentUnavailableView(
                                    s.updated == nil ? "暂无本地数据" : "没有匹配的 Pod", systemImage: "shippingbox",
                                    description: Text(s.updated == nil ? s.stateText : "请检查命名空间和筛选条件。"))
                            }
                        }
                    }.frame(minWidth: 430)
                    if s.showInspector, let pod = chosen {
                        PaneDivider(
                            size: $inspectorWidth, limits: 245...max(245, min(460, area.size.width - 445)),
                            reversed: true
                        )
                        Inspector(
                            p: pod, stale: s.stale, open: { s.open(pod, logs: $0) },
                            stream: { kind, container in _ = store.openStream(s, pod, kind, container: container) }
                        )
                        .frame(width: min(inspectorWidth, max(245, area.size.width - 445)))
                    }
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("MacubernetesDirectoryRefresh"))) {
            _ in
            guard s.id == store.selection, s.isOnline else { return }
            s.podUsage = PodUsageCache()
            usageRefresh = UUID()
        }
        .task(id: usageRequest) {
            guard let request = usageRequest else { return }
            await loadUsage(request)
        }
    }

    @MainActor
    private func loadUsage(_ key: PodUsageRequest) async {
        guard let rpc = store.rpc else { return }
        let profile = s.profile
        func current() -> Bool {
            !Task.isCancelled && usageRequest == key && store.selection == key.instance
                && s.route == .pods && s.currentDocument == nil && s.profile == profile && store.rpc === rpc
        }
        while current() {
            do {
                if let checked = s.podUsage.checked {
                    let delay = ContinuousClock.now.duration(to: checked.advanced(by: .seconds(30)))
                    if delay > .zero { try await Task.sleep(for: delay) }
                }
                // Rapidly switching instances should not spawn a new metrics list on every key press.
                try await Task.sleep(for: .milliseconds(300))
            } catch { return }
            guard current() else { return }
            let result =
                (try? await PodUsageCache.fetch(rpc, profile: profile, pods: s.snapshot))
                ?? PodUsageCache(checked: .now, state: .unavailable)
            guard current() else { return }
            if result.state == .unauthorized {
                s.clearSensitiveSnapshots()
                return
            }
            s.podUsage = result
        }
    }

    private struct PodMenuOrigin: Equatable {
        let id: String
        let generation, accessEpoch, connectionEpoch: UUID
        init(_ session: Session) {
            id = session.id
            generation = session.generation
            accessEpoch = session.accessEpoch
            connectionEpoch = session.connectionEpoch
        }
    }

    private func canRun(_ action: PodRowAction, pod: Pod, in session: Session) -> Bool {
        switch action {
        case .copyName, .copyPath:
            return true
        case .terminal:
            return session.isOnline && !pod.terminalContainers.isEmpty
        case .forward:
            return session.isOnline && pod.phase == "Running"
        case .yaml, .logs:
            return session.isOnline
                || session.documents.contains {
                    $0.resource == "pods" && $0.uid == pod.uid && $0.namespace == pod.namespace
                        && $0.name == pod.name
                        && $0.isLog == (action == .logs) && $0.loaded != nil && $0.error.isEmpty
                }
        }
    }

    private func run(_ action: PodRowAction, pod: Pod, origin: PodMenuOrigin) {
        // A watch or instance switch can update the table while AppKit tracks the
        // menu. Recheck the originating Pod and connection before using the action.
        guard let i = store.index, let session = store.current, origin == PodMenuOrigin(session),
            session.route == .pods, session.selectedTab == nil,
            let row = session.snapshot.index[pod.uid], session.pods[row].namespace == pod.namespace,
            session.pods[row].name == pod.name, canRun(action, pod: session.pods[row], in: session)
        else { return }
        switch action {
        case .yaml, .logs:
            store.sessions[i].selected = pod.uid
            store.sessions[i].open(session.pods[row], logs: action == .logs)
        case .terminal, .forward:
            store.sessions[i].selected = pod.uid
            store.openStream(session, session.pods[row], action == .terminal ? .terminal : .forward)
        case .copyName, .copyPath:
            let value = action == .copyName ? pod.name : [pod.namespace, pod.name].joined(separator: "/")
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(value, forType: .string)
        }
    }
}
struct DetailRow: View {
    let key: String, value: String
    init(_ key: String, _ value: String) {
        self.key = key
        self.value = value
    }
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(key).foregroundStyle(.secondary).frame(width: 77, alignment: .trailing)
            Text(value.isEmpty ? "—" : value).textSelection(.enabled).fixedSize(
                horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }.font(.callout)
    }
}
struct Inspector: View {
    @Environment(\.workspaceTheme) private var theme
    let p: Pod, stale: Bool
    let open: (Bool) -> Void
    let stream: (StreamKind, String?) -> Void
    @LocalState private var showIdentity = true
    @LocalState private var showRuntime = true
    @LocalState private var showContainers = true
    @LocalState private var showUID = false
    private func section<V: View>(
        _ title: String, _ expanded: Binding<Bool>, @ViewBuilder _ content: () -> V
    )
        -> some View
    {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                expanded.wrappedValue.toggle()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: expanded.wrappedValue ? "chevron.down" : "chevron.right")
                        .frame(width: 12).font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
                    Text(title).font(.system(size: 12, weight: .semibold))
                    Spacer()
                }.padding(.horizontal, 12).frame(height: 34).contentShape(Rectangle())
            }.buttonStyle(.plain)
            if expanded.wrappedValue {
                VStack(alignment: .leading, spacing: 9) { content() }
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 16).padding(.top, 2)
                    .padding(.bottom, 14)
            }
            Divider().opacity(0.65)
        }
    }
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Image(systemName: "cube").foregroundStyle(.tint)
                    Text(p.name).fontWeight(.semibold).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    IconAction("doc.on.doc", "复制 Pod 名称") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(p.name, forType: .string)
                    }
                }.padding(.leading, 15).padding(.trailing, 8).padding(.vertical, 8)
                Divider().opacity(0.65)
                HStack(spacing: 15) {
                    Button {
                        open(true)
                    } label: {
                        Label("日志", systemImage: "text.alignleft")
                    }
                    Button {
                        open(false)
                    } label: {
                        Label("YAML", systemImage: "doc.text")
                    }
                    Spacer(minLength: 0)
                    Button {
                        stream(.terminal, nil)
                    } label: {
                        Image(systemName: "terminal")
                    }.help("打开容器终端").accessibilityLabel("容器终端")
                        .disabled(stale || p.terminalContainers.isEmpty)
                    if p.terminalContainers.count > 1 {
                        Menu {
                            ForEach(p.terminalContainers, id: \.self) { name in
                                Button(name) { stream(.terminal, name) }
                            }
                        } label: {
                            Image(systemName: "chevron.down")
                        }
                        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                        .accessibilityLabel("选择容器终端").disabled(stale)
                    }
                    Button {
                        stream(.forward, nil)
                    } label: {
                        Image(systemName: "arrow.left.arrow.right")
                    }.help("端口转发…").accessibilityLabel("端口转发").disabled(stale || p.phase != "Running")
                }.buttonStyle(.borderless).font(.callout).padding(.horizontal, 16).frame(height: 34)
                Divider().opacity(0.65)
                section("Identity", $showIdentity) {
                    DetailRow("Namespace", p.namespace)
                    DetailRow("Node", p.node)
                    DetailRow("Pod IP", p.ip)
                }
                section(stale ? "Runtime · 离线快照" : "Runtime", $showRuntime) {
                    let health = PodHealth(p.statusText)
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        Text("Status").foregroundStyle(.secondary).frame(width: 77, alignment: .trailing)
                        HStack(alignment: .firstTextBaseline, spacing: 5) {
                            Image(systemName: health.symbol).accessibilityHidden(true)
                            Text(p.statusText).fontWeight(.medium).textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }.foregroundStyle(Color(nsColor: health.ink(in: theme))).help(p.statusHelp)
                    }.font(.callout)
                    if (p.rawPhase ?? p.phase) != p.statusText { DetailRow("Phase", p.rawPhase ?? p.phase) }
                    DetailRow("Ready", p.ready).help(p.readinessHelp)
                    if health == .unready && p.podReady == false
                        && p.readyCounts.map({ $0.ready == $0.total }) == true
                    {
                        DetailRow("Pod Ready", "未满足")
                    }
                    DetailRow("Restarts", "\(p.restarts)")
                    DetailRow("Age", p.age)
                }
                section("Containers", $showContainers) {
                    ForEach(Array((p.containers ?? []).enumerated()), id: \.offset) { i, name in
                        VStack(alignment: .leading, spacing: 5) {
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Text(name).fontWeight(.medium).textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                                Spacer(minLength: 0)
                                if let states = p.containerStates, states.indices.contains(i) {
                                    let state = states[i]
                                    let health = PodHealth(state)
                                    HStack(spacing: 4) {
                                        StatusDot(color: Color(nsColor: health.ink(in: theme)))
                                        Text(state).font(.caption).textSelection(.enabled)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }.foregroundStyle(Color(nsColor: health.ink(in: theme)))
                                }
                            }
                            if let images = p.images, i < images.count {
                                Text(images[i]).font(.system(size: 11.5, design: .monospaced))
                                    .foregroundStyle(.secondary).textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                }
                section("UID", $showUID) {
                    Text(p.uid).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                }
            }
        }.background(Color.primary.opacity(0.017))
    }
}
struct LogPane: View {
    let entries: [LogItem]
    var body: some View {
        ScrollViewReader { reader in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 5) {
                    if entries.isEmpty { Text("暂无记录").foregroundStyle(.secondary) }
                    ForEach(entries) { entry in
                        HStack(alignment: .firstTextBaseline, spacing: 14) {
                            Text(clockStamp(entry.time)).foregroundStyle(.secondary)
                            Text(entry.stage).foregroundStyle(entry.warning ? Color.khOrange : Color.accentColor)
                                .frame(width: 64, alignment: .leading)
                            Text(entry.message).fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 0)
                        }.id(entry.id)
                    }
                }.textSelection(.enabled).font(.system(size: 12, design: .monospaced)).padding(
                    .horizontal, 16
                )
                .padding(.vertical, 9).frame(maxWidth: .infinity, alignment: .leading)
            }.onChange(of: entries.last?.id, initial: true) { _, last in
                if let last { reader.scrollTo(last, anchor: .bottom) }
            }
        }
    }
}
struct ConnectionDetails: View {
    @ObservedObject var store: Workspace
    @Binding var s: Session
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 15) {
                HStack {
                    Text("连接诊断").font(.title2.bold())
                    Spacer()
                    Button("连接配置") { store.editing = s.profile }
                    Button("重新连接") { store.requestConnection(s.id) }.buttonStyle(.borderedProminent)
                }
                Divider()
                DetailRow("Context", s.profile.context)
                DetailRow("Namespace", s.profile.namespace.isEmpty ? "All namespaces" : s.profile.namespace)
                DetailRow("连接方式", s.profile.ssh ? "OpenSSH  ·  " + s.profile.host : "直连")
                DetailRow(
                    "转发目标", s.profile.ssh ? (s.profile.target.isEmpty ? "使用 API 地址" : s.profile.target) : "—")
                DetailRow("API Server", s.server)
                DetailRow("Kubernetes", s.version)
                DetailRow("最近状态", s.stateText + "  ·  " + s.message)
                DetailRow("最近同步", clockStamp(s.updated))
                Divider()
                Button("打开诊断记录") {
                    s.showDock = true
                    s.changesTab = false
                }
                if !s.profile.demo { Button("移除此连接", role: .destructive) { store.removal = s.profile } }
            }.padding(22)
        }
    }
}
