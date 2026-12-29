import SwiftUI

struct Navigator: View {
    @ObservedObject var store: Workspace
    @ObservedObject var folders: InstanceFolders
    let collapse: () -> Void
    @Environment(\.workspaceTheme) private var theme
    @LocalState private var filter = ""
    @LocalState private var naming = false
    @LocalState private var folderName = ""
    @LocalState private var renaming: String?
    @LocalState private var filing: String?
    @LocalState private var removing: InstanceFolder?
    @LocalState private var issue = ""

    private func begin(_ folder: InstanceFolder? = nil, moving id: String? = nil) {
        renaming = folder?.id
        folderName = folder?.name ?? ""
        filing = id
        issue = ""
        naming = true
    }
    private func saveFolder() {
        do {
            if let renaming {
                try folders.rename(renaming, to: folderName)
            } else {
                let id = try folders.create(folderName)
                if let filing { folders.move(filing, to: id) }
            }
            filter = ""
            naming = false
        } catch {
            issue = error.localizedDescription
        }
    }
    private var folderEditor: some View {
        VStack(alignment: .leading, spacing: 15) {
            Text(renaming == nil ? "新建文件夹" : "重命名文件夹").font(.headline)
            TextField("名称", text: $folderName).onSubmit(saveFolder)
            if !issue.isEmpty { Text(issue).font(.callout).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("取消") { naming = false }.keyboardShortcut(.cancelAction)
                Button(renaming == nil ? "创建" : "保存", action: saveFolder)
                    .keyboardShortcut(.defaultAction)
                    .disabled(folderName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }.padding(22).frame(width: 345)
    }
    private func heading(_ name: String) -> some View {
        Text(name).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
            .padding(.leading, 10).padding(.bottom, 5).padding(.top, 9)
    }
    private func section(_ title: String, _ options: [Route], _ expanded: Binding<Bool>, _ s: Session)
        -> some View
    {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                expanded.wrappedValue.toggle()
            } label: {
                HStack {
                    Text(title)
                    Spacer()
                    Image(systemName: expanded.wrappedValue ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .semibold)).foregroundStyle(.tint)
                }.font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                    .padding(.horizontal, 10).frame(height: 26).contentShape(Rectangle())
            }.buttonStyle(.plain)
            if expanded.wrappedValue {
                ForEach(options) { item in resource(item, s) }
                if options.contains(.customresourcedefinitions) {
                    ForEach(store.customResourcePins[s.id] ?? [], id: \.self) { name in
                        customResourcePin(name, s).id("custom.pin." + name)
                    }
                }
            }
        }.padding(.top, 7)
    }
    private func expanded(_ group: String) -> Binding<Bool> {
        Binding(
            get: { store.layout.expandedGroups?.contains(group) == true },
            set: { value in
                var groups = store.layout.expandedGroups ?? []
                if value { groups.insert(group) } else { groups.remove(group) }
                store.layout.expandedGroups = groups
            })
    }
    private func resourceLabel(_ title: String, icon: String, active: Bool, attention: Int = 0) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon).frame(width: 17)
                .foregroundStyle(active ? Color.accentColor : .secondary)
            Text(verbatim: title).lineLimit(1).truncationMode(.middle).fontWeight(active ? .semibold : .regular)
            Spacer(minLength: 0)
            if attention > 0 {
                let amber = Color(nsColor: PodHealth.unready.ink(in: theme))
                HStack(spacing: 3) {
                    Image(systemName: "exclamationmark.triangle").font(.system(size: 10))
                    Text("\(attention)").monospacedDigit()
                }
                .font(.system(size: 11, weight: .semibold)).foregroundStyle(amber)
                .padding(.horizontal, 6).frame(height: 18).background(amber.opacity(0.1), in: Capsule())
                .accessibilityHidden(true)
            }
        }.padding(.horizontal, 10).frame(height: 27)
            .background(Color.accentColor.opacity(active ? 0.14 : 0), in: RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
    }
    private func resource(_ route: Route, _ s: Session) -> some View {
        let currentCRD = s.customResourcePin ?? s.customResources?.definition.name
        let pinActive = currentCRD.map { store.isCustomResourcePinned($0, in: s.id) } ?? false
        let active = s.route == route && (route != .customresourcedefinitions || !pinActive)
        let attention = route == .pods ? s.attentionCount : 0
        let status = attention > 0 ? "当前筛选范围内有 \(attention) 个 Pod 需关注" : ""
        return Button {
            guard store.selection == s.id, let i = store.index else { return }
            store.sessions[i].route = route
            if route == .customresourcedefinitions { store.sessions[i].closeCustomResourceList() }
        } label: {
            resourceLabel(route.navigatorTitle, icon: route.icon, active: active, attention: attention)
        }.buttonStyle(HoverAction()).accessibilityAddTraits(active ? .isSelected : [])
            .help(status.isEmpty ? route.rawValue : status).accessibilityValue(status)
    }
    private func customResourcePin(_ name: String, _ s: Session) -> some View {
        let currentCRD = s.customResourcePin ?? s.customResources?.definition.name
        let active = s.route == .customresourcedefinitions && currentCRD == name
        return Button {
            store.openCustomResourcePin(name, in: s.id)
        } label: {
            resourceLabel(store.pinTitle(name, in: s), icon: "pin", active: active)
        }.buttonStyle(HoverAction()).help(name)
            .accessibilityAddTraits(active ? .isSelected : [])
            .accessibilityIdentifier("custom.pin." + name)
            .contextMenu {
                Button("取消固定", systemImage: "pin.slash") { store.removeCustomResourcePin(name, from: s.id) }
            }
    }
    @ViewBuilder private func instanceMenu(_ s: Session) -> some View {
        Button(s.profile.demo ? "查看连接…" : "编辑连接…") { store.editing = s.profile }
        Button("打开实例终端") { store.openTerminal(s) }.disabled(!s.isOnline)
        Button("连接信息") {
            store.selection = s.id
            if let i = store.index { store.sessions[i].route = .connection }
        }
        Button(s.active ? "断开连接" : "连接") {
            if s.active { store.pause(s.id) } else { store.requestConnection(s.id) }
        }
        Divider()
        Menu("移到文件夹") {
            if folders.folderID(for: s.id) != nil {
                Button("移出文件夹") { folders.move(s.id, to: nil) }
                Divider()
            }
            ForEach(folders.folders) { folder in
                Button(folder.name) {
                    folders.move(s.id, to: folder.id)
                    store.layout.closed.remove(folder.id)
                }.disabled(folders.folderID(for: s.id) == folder.id)
            }
            Button("新建文件夹…") { begin(moving: s.id) }
        }
        if !s.profile.demo {
            Divider()
            Button("移除实例…", role: .destructive) { store.removal = s.profile }
        }
    }
    private func instance(_ s: Session, nested: Bool = false) -> some View {
        let active = store.selection == s.id
        return Button {
            store.selection = s.id
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "square.stack.3d.up.fill").symbolRenderingMode(.hierarchical)
                    .foregroundStyle(active ? Color.accentColor : .secondary).frame(width: 17)
                Text(s.profile.name).fontWeight(active ? .semibold : .regular)
                    .lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 2)
                ConnectionMark(state: s.state, color: s.tint)
            }.padding(.leading, nested ? 27 : 10).padding(.trailing, 11)
                .frame(height: 28).contentShape(Rectangle())
                .overlay(alignment: .leading) {
                    if active {
                        Capsule().fill(Color.accentColor).frame(width: 3, height: 15).allowsHitTesting(false)
                    }
                }
        }.buttonStyle(HoverAction()).accessibilityAddTraits(active ? .isSelected : [])
            .accessibilityValue(s.stateText)
            .help(s.profile.name + " · " + s.stateText)
            .contextMenu { instanceMenu(s) }
    }
    private func matches(_ name: String) -> Bool {
        filter.isEmpty || name.localizedCaseInsensitiveContains(filter)
    }
    @ViewBuilder private func group(_ folder: InstanceFolder) -> some View {
        let expanded = !store.layout.closed.contains(folder.id) || !filter.isEmpty
        let members = store.sessions.filter {
            folders.folderID(for: $0.id) == folder.id
                && (matches(folder.name) || matches($0.profile.name))
        }
        if !members.isEmpty || matches(folder.name) {
            Button {
                if expanded {
                    store.layout.closed.insert(folder.id)
                } else {
                    store.layout.closed.remove(folder.id)
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary).frame(width: 10)
                    Image(systemName: "folder.fill").foregroundStyle(.tint)
                    Text(folder.name).lineLimit(1)
                    Spacer()
                    Text("\(members.count)").foregroundStyle(.secondary).font(.caption)
                }.padding(.leading, 6).padding(.trailing, 10).frame(height: 28).contentShape(Rectangle())
            }.buttonStyle(HoverAction()).contextMenu {
                Button("重命名…") { begin(folder) }
                Button("删除文件夹…", role: .destructive) { removing = folder }
            }
            if expanded { ForEach(members) { s in instance(s, nested: true) } }
        }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Spacer()
                IconAction("sidebar.left", "隐藏导航器  ⌘0", action: collapse)
            }.frame(height: 48).padding(.horizontal, 5)
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        heading("实例")
                        ForEach(folders.folders) { f in group(f) }
                        ForEach(store.sessions) { s in
                            if folders.folderID(for: s.id) == nil && matches(s.profile.name) { instance(s) }
                        }
                        if let s = store.current {
                            heading("资源").padding(.top, 13)
                            ForEach([Route.summary, .nodes, .groups, .events, .podmetrics]) { r in resource(r, s) }
                            section("工作负载", Route.workloads, $store.layout.workloads, s)
                            section("配置与存储", Route.storage, $store.layout.storageExpanded, s)
                            section("网络", Route.network, $store.layout.network, s)
                            section("访问控制", Route.access, expanded("access"), s)
                            section("扩展", [.helm, .customresourcedefinitions], expanded("extensions"), s)
                        }
                    }
                }
                .onChange(of: store.customResourcePins) { old, new in
                    let id = store.selection
                    guard let name = new[id]?.last, old[id]?.contains(name) != true else { return }
                    proxy.scrollTo("custom.pin." + name, anchor: .bottom)
                }
            }
            HStack(spacing: 2) {
                IconAction("plus", "添加集群  ⌘N") { store.editing = Profile() }
                IconAction("folder.badge.plus", "新建文件夹") { begin() }
                HStack(spacing: 5) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("筛选实例", text: $filter).textFieldStyle(.plain)
                    if !filter.isEmpty {
                        Button {
                            filter = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                        }.buttonStyle(.plain)
                    }
                }.font(.system(size: 12)).padding(.horizontal, 7).frame(height: 24)
                    .background(.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 8))
                Menu {
                    if let current = store.current {
                        Button(current.profile.demo ? "查看连接配置…" : "编辑连接…") { store.editing = current.profile }
                        Divider()
                    }
                    Button(store.labEnabled ? "关闭本机实验环境" : "打开本机实验环境") { store.toggleLab() }
                    if store.labEnabled { Button("重建实验环境") { store.startLab() } }
                    Button("重启本地引擎") { store.supervise() }
                } label: {
                    Image(systemName: "ellipsis.circle").frame(width: 25, height: 28)
                }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("集群与实验环境")
            }.padding(.vertical, 6)
        }.padding(.horizontal, 8)
            .sheet(isPresented: $naming) { folderEditor }
            .alert(
                "删除文件夹？",
                isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                presenting: removing
            ) { f in
                Button("删除文件夹", role: .destructive) { folders.remove(f.id) }
                Button("取消", role: .cancel) {}
            } message: { f in
                Text("“\(f.name)”里的实例将回到列表，配置和连接都会保留。")
            }
    }
}
