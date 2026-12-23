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
                if !s.documents.isEmpty { DocumentTabs(s: $s) }
                if let doc = s.currentDocument {
                    DocumentPage(store: store, s: $s, doc: doc).id(doc.id)
                } else {
                    switch s.route {
                    case .pods:
                        PodBrowser(s: $s, inspectorWidth: $store.layout.inspectorWidth) { pod, kind in
                            store.openStream(s, pod, kind)
                        }
                    case .connection: ConnectionDetails(store: store, s: $s)
                    case .nodes, .groups: DirectoryBrowser(store: store, s: $s)
                    case .helm, .secrets: ExtraBrowser(store: store, s: $s).id(s.id + s.route.rawValue)
                    case .summary: PodReport(s: $s)
                    default: CatalogBrowser(store: store, s: $s) { item in s.open(item) }
                    }
                }
            }.frame(maxWidth: .infinity, minHeight: 276, maxHeight: .infinity)
                .alert("当前实例已打开 12 个标签", isPresented: $s.tooManyTabs) {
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
                Button(s.active ? "立即重试" : "连接") { store.connect(s.id) }
            }
        }.font(.callout).padding(.horizontal, 15).padding(.vertical, 8).background(s.tint.opacity(0.1))
    }
}

struct PodBrowser: View {
    @Binding var s: Session
    @FocusState private var focus: Bool
    @Binding var inspectorWidth: CGFloat
    let stream: (Pod, StreamKind) -> Void
    var body: some View {
        let rows = s.filtered
        let chosen = s.selected.flatMap { id in rows.first(where: { $0.uid == id }) } ?? rows.first
        let spaces = s.snapshot.namespaces
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text("Pods").font(.system(size: 13, weight: .medium))
                Text("\(rows.count)").monospacedDigit().foregroundStyle(.secondary).font(.callout)
                Image(systemName: "chevron.right").font(.system(size: 9)).foregroundStyle(.tertiary)
                if !s.node.isEmpty { Button(s.node + "  ×") { s.node = "" }.controlSize(.small) }
                Picker("Namespace", selection: $s.space) {
                    Text(s.profile.namespace.isEmpty ? "All namespaces" : s.profile.namespace).tag("")
                    if s.profile.namespace.isEmpty {
                        ForEach(
                            s.space.isEmpty || spaces.contains(s.space) ? spaces : spaces + [s.space],
                            id: \.self
                        ) { Text($0).tag($0) }
                    }
                }.labelsHidden().pickerStyle(.menu).buttonStyle(.borderless).frame(
                    maxWidth: 185, alignment: .leading
                ).controlSize(.small)
                Spacer(minLength: 4)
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
            GeometryReader { area in
                HStack(spacing: 0) {
                    GeometryReader { geo in
                        PodGrid(
                            rows: rows, connection: s.id, revision: s.updated,
                            filters: [s.space, s.node, s.search],
                            selected: chosen?.uid, width: geo.size.width, openLogs: { s.open($0, logs: true) }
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
                            p: pod, stale: s.stale, open: { s.open(pod, logs: $0) }, stream: { stream(pod, $0) }
                        )
                        .frame(width: min(inspectorWidth, max(245, area.size.width - 445)))
                    }
                }
            }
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
    let p: Pod, stale: Bool
    let open: (Bool) -> Void
    let stream: (StreamKind) -> Void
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
                        stream(.terminal)
                    } label: {
                        Image(systemName: "terminal")
                    }.help("容器终端…").accessibilityLabel("容器终端").disabled(stale)
                    Button {
                        stream(.forward)
                    } label: {
                        Image(systemName: "arrow.left.arrow.right")
                    }.help("端口转发…").accessibilityLabel("端口转发").disabled(stale)
                }.buttonStyle(.borderless).font(.callout).padding(.horizontal, 16).frame(height: 34)
                Divider().opacity(0.65)
                section("Identity", $showIdentity) {
                    DetailRow("Namespace", p.namespace)
                    DetailRow("Node", p.node)
                    DetailRow("Pod IP", p.ip)
                }
                section(stale ? "Status · 离线快照" : "Status", $showRuntime) {
                    HStack(spacing: 12) {
                        Text("Phase").foregroundStyle(.secondary).frame(width: 77, alignment: .trailing)
                        HStack(spacing: 6) {
                            StatusDot(color: p.running ? Color.khGreen : Color.khOrange)
                            Text(p.phase).textSelection(.enabled)
                        }
                    }.font(.callout)
                    DetailRow("Ready", p.ready)
                    DetailRow("Restarts", "\(p.restarts)")
                    DetailRow("Age", p.age)
                }
                section("Containers", $showContainers) {
                    ForEach(Array((p.containers ?? []).enumerated()), id: \.offset) { i, name in
                        VStack(alignment: .leading, spacing: 5) {
                            Text(name).fontWeight(.medium).textSelection(.enabled)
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
                    Button("重新连接") { store.connect(s.id) }.buttonStyle(.borderedProminent)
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
struct PodReport: View {
    @Binding var s: Session
    var body: some View {
        let byNode = s.route == .nodes
        let groups = Dictionary(grouping: s.pods, by: { byNode ? $0.node : $0.namespace })
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text(s.route.rawValue).font(.title2.bold())
                Text("按当前范围内的 Pod 统计。完整资源请打开 Nodes 或 Namespaces。").foregroundStyle(.secondary)
                if s.route == .summary {
                    HStack(spacing: 26) {
                        value("Pods", s.pods.count)
                        value("Running", s.pods.filter { $0.phase == "Running" }.count)
                        value("Nodes", Set(s.pods.map(\.node).filter { !$0.isEmpty }).count)
                        value("Namespaces", groups.count)
                    }.padding(.vertical, 15)
                }
                Divider()
                ForEach(groups.keys.sorted(), id: \.self) { key in
                    let group = groups[key] ?? []
                    Button {
                        s.node = byNode ? key : ""
                        s.space = byNode || !s.profile.namespace.isEmpty ? "" : key
                        s.search = ""
                        s.route = .pods
                    } label: {
                        HStack {
                            Image(systemName: byNode ? "server.rack" : "square.stack.3d.up").foregroundStyle(
                                .secondary)
                            Text(key.isEmpty ? "未调度" : key).fontWeight(.medium)
                            Spacer()
                            Text("\(group.filter{$0.phase=="Running"}.count) Running").foregroundStyle(
                                Color.khGreen)
                            Text("\(group.count) Pods").frame(width: 94, alignment: .trailing)
                            Image(systemName: "chevron.right").foregroundStyle(.secondary)
                        }.frame(height: 30).contentShape(Rectangle())
                    }.buttonStyle(.plain).disabled(key.isEmpty)
                    Divider()
                }
            }.padding(22)
        }
    }
    func value(_ name: String, _ n: Int) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(name).foregroundStyle(.secondary)
            Text("\(n)").font(.system(size: 26, weight: .medium, design: .rounded))
        }
    }
}
