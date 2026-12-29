import AppKit
import SwiftUI

// The transparent title bar shares its space with SwiftUI controls. Mark just its
// background so AppKit's hit test keeps buttons, dividers and traffic lights intact.
private struct TitlebarBackground: NSViewRepresentable {
    var toolTip: String?

    final class DragArea: NSView {
        override var mouseDownCanMoveWindow: Bool { true }
    }
    func makeNSView(context: Context) -> DragArea { DragArea() }
    func updateNSView(_ view: DragArea, context: Context) { view.toolTip = toolTip }
}

final class WorkspaceWindow: NSWindow {
    func isTitlebarDoubleClick(_ event: NSEvent) -> Bool {
        event.type == .leftMouseDown && event.clickCount == 2
            && attachedSheet == nil && !styleMask.contains(.fullScreen)
            && contentView?.superview?.hitTest(event.locationInWindow) is TitlebarBackground.DragArea
    }

    override func sendEvent(_ event: NSEvent) {
        guard isTitlebarDoubleClick(event) else {
            super.sendEvent(event)
            return
        }
        switch UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") {
        case "Minimize": performMiniaturize(nil)
        case "None": break
        default: performZoom(nil)
        }
    }
}

struct MainWindow: View {
    @Environment(\.workspaceTheme) private var theme
    private let titlebarHeight: CGFloat = 48
    @ObservedObject var store: Workspace
    @LocalState private var showingConnection = false
    @LocalState private var showingSimulation = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private func binding(_ s: Session) -> Binding<Session> {
        Binding(
            get: { store.sessions.first(where: { $0.id == s.id }) ?? s },
            set: { updated in
                if let i = store.sessions.firstIndex(where: { $0.id == s.id }) {
                    store.sessions[i] = updated
                }
            })
    }
    var body: some View {
        HStack(spacing: 0) {
            if store.layout.showNav {
                Navigator(store: store, folders: store.folders, collapse: toggle)
                    .frame(width: store.layout.navWidth)
                    .background(alignment: .top) { TitlebarBackground().frame(height: titlebarHeight) }
                    .background(NavigationMaterial())
                    .transition(.move(edge: .leading).combined(with: .opacity))
                PaneDivider(size: $store.layout.navWidth, limits: 180...285)
            }
            VStack(spacing: 0) {
                toolbar.frame(height: titlebarHeight).background(TitlebarBackground())
                if !store.status.isEmpty {
                    HStack {
                        Label(store.status, systemImage: "exclamationmark.triangle").foregroundStyle(
                            Color.khOrange)
                        Spacer()
                        Button("重启引擎") { store.supervise() }
                    }.padding(10)
                }
                let detached = store.detachedInlineChanges.filter { change in
                    change.awaitingResult
                        && (change.profile.id == store.selection
                            || !store.sessions.contains(where: { $0.id == change.profile.id }))
                }
                if !detached.isEmpty {
                    VStack(alignment: .leading, spacing: 5) {
                        ForEach(detached, id: \.id) { change in
                            HStack {
                                Label(
                                    "YAML 结果待确认 · " + change.profile.name + " / " + change.target,
                                    systemImage: "exclamationmark.triangle"
                                )
                                .foregroundStyle(Color.khOrange)
                                .lineLimit(1)
                                Spacer()
                                Button("关闭提示") { change.requestClose() }
                            }
                            Text("原核对回执已失效。请在原实例手动核对结果，避免重复提交。")
                                .foregroundStyle(.secondary)
                        }
                    }.font(.callout).padding(.horizontal, 12).padding(.vertical, 8)
                }
                if let writer = store.secretWriter, writer.profile.id == store.selection {
                    DetachedSecretNotice(model: writer)
                }
                if let current = store.current {
                    WorkArea(store: store, s: binding(current)).frame(minWidth: 700)
                } else {
                    empty
                }
            }.background(Color(nsColor: theme.color("workbench.background") ?? .textBackgroundColor))
        }
        .frame(minWidth: 1020, minHeight: 655)
        .background(WindowBackdrop())
        .ignoresSafeArea()
        .sheet(item: $store.editing) { profile in ConnectSheet(store: store, draft: profile) }
        .alert(
            "移除此连接？",
            isPresented: Binding(get: { store.removal != nil }, set: { if !$0 { store.removal = nil } }),
            presenting: store.removal
        ) { p in
            Button("移除", role: .destructive) { Task { await store.remove(p) } }
            Button("取消", role: .cancel) {}
        } message: { p in
            Text(
                p.managedID != nil
                    ? "将删除 \(p.name) 及其应用内加密副本。外部文件和集群不会改变。" : "只删除 Macubernetes 中的 \(p.name) 连接记录，保留外部文件和集群。"
            )
        }
        .alert(
            "Macubernetes",
            isPresented: Binding(
                get: { store.alertText != nil }, set: { if !$0 { store.alertText = nil } })
        ) {
            Button("知道了") {}
        } message: {
            Text(store.alertText ?? "")
        }
    }
    private func toggle() {
        withAnimation(reduceMotion ? nil : .snappy(duration: 0.23)) { store.layout.showNav.toggle() }
    }
    private var empty: some View {
        VStack(spacing: 15) {
            Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 88, height: 88)
            Text("Macubernetes").font(.largeTitle.weight(.semibold))
            Text(store.labStatus.isEmpty ? "从本机导入 kubeconfig，或直接粘贴配置内容。" : store.labStatus)
                .foregroundStyle(
                    .secondary)
            HStack {
                if !store.labEnabled {
                    Button("打开实验环境") { store.toggleLab() }
                } else if store.labStatus.contains("未能") {
                    Button("重建实验环境") { store.startLab() }
                }
                Button("添加集群") { store.editing = Profile() }.buttonStyle(.borderedProminent)
            }.controlSize(.large)
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    private var toolbar: some View {
        HStack(spacing: 12) {
            if !store.layout.showNav {
                IconAction("sidebar.left", "显示导航器  ⌘0", action: toggle).padding(.leading, 73)
            }
            if let i = store.index, let s = store.current {
                HStack(spacing: 4) {
                    if s.active {
                        IconAction("arrow.clockwise", "重新连接") { store.requestConnection(s.id) }
                    } else {
                        IconAction("play.fill", "连接集群") { store.requestConnection(s.id) }
                    }
                    Divider().frame(height: 14)
                    Button {
                        store.openTerminal(s)
                    } label: {
                        Label("终端", systemImage: "terminal").font(.system(size: 12, weight: .medium))
                            .padding(.horizontal, 6).frame(height: 26).contentShape(Rectangle())
                    }.buttonStyle(HoverAction()).fixedSize().disabled(!s.isOnline)
                        .help("在本机打开此实例的 kubectl 终端  ⌘T")
                }.padding(.horizontal, 5).frame(height: 32).liquidSurface()
                Text(s.profile.name).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                    .truncationMode(.middle).overlay(TitlebarBackground(toolTip: s.profile.context))
                    .accessibilityHint(s.profile.context)
                Spacer(minLength: 0)
                Button {
                    showingConnection.toggle()
                } label: {
                    HStack(spacing: 7) {
                        if !s.version.isEmpty {
                            Text(s.version).foregroundStyle(.secondary)
                            Image(systemName: "chevron.right").font(.system(size: 9)).foregroundStyle(.secondary)
                        }
                        ConnectionMark(state: s.state, color: s.tint)
                        Text(s.stateText).fontWeight(.medium)
                        Image(systemName: "chevron.up.chevron.down").font(.system(size: 9))
                    }.font(.system(size: 12)).padding(.horizontal, 12).frame(height: 30)
                }.buttonStyle(.plain).fixedSize()
                    .background(s.tint.opacity(0.08), in: Capsule()).liquidSurface()
                    .popover(isPresented: $showingConnection, arrowEdge: .bottom) {
                        VStack(alignment: .leading, spacing: 11) {
                            Text(s.profile.name).font(.headline)
                            DetailRow("Context", s.profile.context)
                            DetailRow("连接方式", s.profile.ssh ? "SSH · " + s.profile.host : "直连")
                            DetailRow("Kubernetes", s.version)
                            DetailRow("最近同步", clockStamp(s.updated))
                            Divider()
                            HStack {
                                if s.active {
                                    Button("断开连接") {
                                        showingConnection = false
                                        store.pause(s.id)
                                    }
                                }
                                Button("连接信息") {
                                    showingConnection = false
                                    store.sessions[i].route = .connection
                                }
                                Spacer()
                                Button(s.profile.demo ? "查看配置…" : "编辑连接…") {
                                    showingConnection = false
                                    store.editing = s.profile
                                }
                            }
                        }.frame(width: 275).padding(16)
                    }
                    .help("配置和状态 · " + s.profile.context + " · " + s.version)
                Spacer(minLength: 0)
                HStack(spacing: 5) {
                    if s.id == "tunnel" {
                        Button {
                            showingSimulation.toggle()
                        } label: {
                            Image(systemName: "flask").font(.system(size: 14))
                                .foregroundStyle(store.demo == .normal ? Color.primary : Color.khOrange)
                                .frame(width: 28, height: 28)
                        }.buttonStyle(HoverAction()).help("模拟连接与写入故障")
                            .accessibilityLabel("模拟网络故障")
                            .popover(isPresented: $showingSimulation) {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text("本机模拟 · Lab Alpha").font(.headline).padding(7)
                                    ForEach(DemoMode.allCases) { mode in
                                        Button {
                                            showingSimulation = false
                                            store.simulate(mode)
                                        } label: {
                                            HStack {
                                                Image(systemName: "checkmark").opacity(store.demo == mode ? 1 : 0)
                                                Text(mode.title)
                                                Spacer()
                                            }.padding(.horizontal, 9).frame(height: 28).contentShape(Rectangle())
                                        }.buttonStyle(HoverAction())
                                    }
                                }.padding(8).frame(width: 190)
                            }
                    }
                    IconAction("rectangle.bottomthird.inset.filled", "底部控制台  ⌘J") {
                        store.sessions[i].toggleBottomPane()
                    }.foregroundStyle(s.dockedLog != nil || s.showDock ? Color.accentColor : Color.primary)
                    if s.route == .pods && s.selectedTab == nil {
                        IconAction("sidebar.right", "检查器  ⌥⌘0") { store.sessions[i].showInspector.toggle() }
                            .foregroundStyle(s.showInspector ? Color.accentColor : Color.primary)
                    }
                }.padding(.horizontal, 6).frame(height: 32).liquidSurface()
            } else {
                Spacer()
            }
        }
        .padding(.horizontal, 13)
        .onReceive(
            NotificationCenter.default.publisher(for: Notification.Name("MacubernetesNavigator"))
        ) { _ in
            toggle()
        }
    }
}
