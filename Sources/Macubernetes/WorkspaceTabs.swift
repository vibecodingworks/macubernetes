import SwiftUI

struct WorkspaceTabItem: Identifiable {
    let id: UUID
    let title, icon, detail: String
}

extension Workspace {
    func shellTabs(in session: Session) -> [WorkspaceTabItem] {
        let remoteShells: [(ContinuousClock.Instant, WorkspaceTabItem)] = streams.values.compactMap { stream in
            guard stream.kind.isTerminal, stream.profile == session.profile,
                stream.accessEpoch == session.accessEpoch else { return nil }
            let item: WorkspaceTabItem
            switch stream.target {
            case .pod(let pod):
                item = WorkspaceTabItem(
                    id: stream.tabID, title: pod.name + " · " + stream.container, icon: "terminal",
                    detail: "Pod Shell · \(pod.namespace)/\(pod.name) / \(stream.container)")
            case .node(let node, _):
                item = WorkspaceTabItem(
                    id: stream.tabID, title: "节点 Shell · " + node.name, icon: "server.rack",
                    detail: "Kubernetes 节点 Shell · " + node.name)
            }
            return (stream.opened, item)
        }
        let nodes = nodeTerminals.values.filter {
            $0.origin.profile == session.profile && $0.origin.accessEpoch == session.accessEpoch
        }.map {
            (
                $0.opened,
                WorkspaceTabItem(
                    id: $0.id, title: "SSH · " + $0.node.name, icon: "server.rack",
                    detail: "节点 SSH · \($0.node.name) / \($0.target.host)")
            )
        }
        return (remoteShells + nodes).sorted { $0.0 < $1.0 }.map { $0.1 }
    }

    func workspaceTabs(in session: Session) -> [WorkspaceTabItem] {
        session.documents.map {
            WorkspaceTabItem(
                id: $0.id, title: $0.name, icon: $0.isLog ? "text.alignleft" : "doc.text", detail: $0.description)
        } + shellTabs(in: session)
    }

    func selectedRemoteShell(in session: Session) -> PodStream? {
        guard let id = session.selectedTab, let stream = streams[id.uuidString],
            stream.kind.isTerminal, stream.profile == session.profile, stream.accessEpoch == session.accessEpoch
        else { return nil }
        return stream
    }

    func selectedNodeShell(in session: Session) -> NodeTerminal? {
        guard let id = session.selectedTab, let terminal = nodeTerminals[id],
            terminal.origin.profile == session.profile, terminal.origin.accessEpoch == session.accessEpoch
        else { return nil }
        return terminal
    }

    func selectWorkspaceShell(_ id: UUID, instance: String) {
        // A shell from a background instance stays in that instance without changing the visible tab.
        if selection == instance, let i = index {
            sessions[i].selectedTab = id
        }
    }

    func clearWorkspaceShellSelection(_ id: UUID, instance: String) {
        if let i = sessions.firstIndex(where: { $0.id == instance }), sessions[i].selectedTab == id {
            sessions[i].selectedTab = nil
        } else {
            objectWillChange.send()
        }
    }

    func closeWorkspaceShells() {
        for stream in Array(streams.values) where stream.kind.isTerminal { stream.close() }
        for terminal in Array(nodeTerminals.values) { terminal.close() }
    }

    @discardableResult
    func closeWorkspaceTabs(_ ids: Set<UUID>, in instance: String) -> Bool {
        guard let current = sessions.first(where: { $0.id == instance }) else { return false }
        let documents = ids.intersection(current.documents.map(\.id))
        if !documents.isEmpty, !closeDocumentTabs(sessionID: instance, ids: documents) { return false }
        for id in ids.subtracting(documents) {
            if let stream = streams[id.uuidString], stream.kind.isTerminal, stream.profile.id == instance {
                stream.close()
            } else if let terminal = nodeTerminals[id], terminal.origin.profile.id == instance {
                terminal.close()
            }
        }
        return true
    }

    func cycleWorkspaceTab(_ offset: Int) {
        guard let i = index else { return }
        let sequence: [UUID?] = [nil] + workspaceTabs(in: sessions[i]).map { $0.id }
        let current = sequence.firstIndex(of: sessions[i].selectedTab) ?? 0
        sessions[i].selectedTab = sequence[(current + offset + sequence.count) % sequence.count]
    }
}

struct WorkspaceTabs: View {
    @ObservedObject var store: Workspace
    @Binding var s: Session
    let tabs: [WorkspaceTabItem]
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private func selection(_ active: Bool) -> some View {
        Color.accentColor.opacity(0.1)
            .overlay(alignment: .bottom) {
                Capsule().fill(Color.accentColor).frame(height: 2).padding(.horizontal, 5)
            }
            .opacity(active ? 1 : 0).allowsHitTesting(false)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: active)
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 0) {
                    Button {
                        guard store.selection == s.id else { return }
                        s.selectedTab = nil
                    } label: {
                        Label(s.route.navigatorTitle, systemImage: s.route.icon).padding(.horizontal, 14)
                            .frame(height: 30).contentShape(Rectangle())
                    }.buttonStyle(HoverAction()).id("root")
                        .accessibilityAddTraits(s.selectedTab == nil ? .isSelected : [])
                        .background { selection(s.selectedTab == nil) }
                    ForEach(tabs) { tab in
                        Divider().frame(height: 19)
                        HStack(spacing: 3) {
                            Button {
                                guard store.selection == s.id else { return }
                                s.selectedTab = tab.id
                            } label: {
                                Label(tab.title, systemImage: tab.icon)
                                    .lineLimit(1).truncationMode(.middle).frame(maxWidth: 190)
                                    .padding(.leading, 10).frame(height: 30).contentShape(Rectangle())
                            }.buttonStyle(HoverAction()).help(tab.detail)
                                .accessibilityLabel(tab.detail)
                                .accessibilityAddTraits(s.selectedTab == tab.id ? .isSelected : [])
                            Button {
                                guard store.selection == s.id else { return }
                                store.closeWorkspaceTabs([tab.id], in: s.id)
                            } label: {
                                Image(systemName: "xmark").font(.system(size: 9, weight: .medium)).frame(
                                    width: 19, height: 20)
                            }.buttonStyle(HoverAction()).help("关闭标签").accessibilityLabel("关闭 " + tab.detail)
                        }
                        .padding(.trailing, 6)
                        .background { selection(s.selectedTab == tab.id) }
                        .contextMenu {
                            Button("关闭其他标签") {
                                guard store.selection == s.id else { return }
                                if store.closeWorkspaceTabs(Set(tabs.map(\.id)).subtracting([tab.id]), in: s.id) {
                                    s.selectedTab = tab.id
                                }
                            }
                            Button("关闭全部标签") {
                                guard store.selection == s.id else { return }
                                if store.closeWorkspaceTabs(Set(tabs.map(\.id)), in: s.id) {
                                    s.selectedTab = nil
                                }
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
