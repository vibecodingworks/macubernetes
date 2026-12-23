import AppKit
import SwiftTerm
import SwiftUI
import Transport

enum StreamKind: String {
    case terminal, forward, nodeShell

    var title: String {
        switch self {
        case .terminal: "容器终端"
        case .forward: "端口转发"
        case .nodeShell: "节点 Shell"
        }
    }
    var isTerminal: Bool { self != .forward }
}

enum StreamTarget: Sendable {
    case pod(Pod)
    case node(ResourceRow, uid: String)

    var name: String {
        switch self {
        case .pod(let pod): pod.name
        case .node(let node, _): node.name
        }
    }
}

struct StreamEvent: Decodable, Sendable {
    let streamID, state, stage, error, text: String
    let localPort: Int
    let readDenied: Bool?
    let shell: String?
}

extension Workspace {
    @discardableResult func openStream(_ session: Session, _ pod: Pod, _ kind: StreamKind, container: String? = nil)
        -> PodStream?
    {
        guard kind != .nodeShell, let rpc, session.isOnline,
            let live = sessions.first(where: { $0.profile == session.profile }),
            live.isOnline, live.generation == session.generation, live.accessEpoch == session.accessEpoch,
            live.connectionEpoch == session.connectionEpoch, let index = live.snapshot.index[pod.uid],
            live.pods[index].name == pod.name, live.pods[index].namespace == pod.namespace
        else {
            alertText = "实例已断开，请重新连接后再操作。"
            return nil
        }
        let current = live.pods[index]
        let selected = container ?? current.terminalContainers.first ?? ""
        if kind == .terminal && !current.terminalContainers.contains(selected) {
            alertText = "所选容器未运行。"
            return nil
        }
        return presentStream(live, .pod(current), rpc, kind, container: selected)
    }

    @discardableResult func openNodeShell(_ origin: NodeTerminalOrigin, _ node: ResourceRow) -> PodStream? {
        guard let rpc, let session = current, session.route == .nodes, session.selectedTab == nil,
            origin.contains(node, in: session),
            let uid = node.uid
        else { return nil }
        return presentStream(session, .node(node, uid: uid), rpc, .nodeShell)
    }

    private func presentStream(
        _ session: Session, _ target: StreamTarget, _ rpc: EngineRPC, _ kind: StreamKind, container: String = ""
    ) -> PodStream? {
        guard streams.count < 16 else {
            alertText = "请先关闭部分终端标签或端口转发窗口。"
            return nil
        }
        let stream = PodStream(
            owner: self, session: session, target: target, rpc: rpc, kind: kind, container: container)
        streams[stream.id] = stream
        if kind.isTerminal {
            selectWorkspaceShell(stream.tabID, instance: session.id)
            stream.start()
        } else {
            stream.presentForward()
        }
        return stream
    }
}

/// A stream is bound to a single resource UID and connection generation. It is never reused.
@MainActor final class PodStream: NSObject, ObservableObject, NSWindowDelegate, TerminalViewDelegate {
    enum Phase { case initial, starting, running, ended }
    let tabID = UUID()
    let opened = ContinuousClock.now
    var id: String { tabID.uuidString }
    let accessEpoch, connectionEpoch: UUID
    let profile: Profile, generation: UUID, target: StreamTarget, kind: StreamKind, rpc: EngineRPC
    var pod: Pod? {
        if case .pod(let pod) = target { return pod }
        return nil
    }
    private weak var workspace: Workspace?
    private(set) var window: NSWindow?
    @Published private(set) var phase: Phase = .initial
    @Published private(set) var message = ""
    let container: String
    @Published private(set) var shell = ""
    @Published var remote = "8080"
    @Published var local = ""
    private(set) var port = 0
    var endpoint: String { "127.0.0.1:\(port)" }
    private(set) var testTail = ""
    private var reader: Task<Void, Never>?, sender: Task<Void, Never>?
    private var pending = [(command: String, payload: String)]()
    private var columns = 92, rows = 26
    private var discarding = false
    lazy var terminal: TerminalView = {
        let t = TerminalView(frame: NSRect(x: 0, y: 0, width: 800, height: 460))
        t.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        t.nativeBackgroundColor = NSColor(srgbRed: 0.095, green: 0.105, blue: 0.12, alpha: 1)
        t.nativeForegroundColor = NSColor(white: 0.92, alpha: 1)
        t.changeScrollback(2500)
        t.terminalDelegate = self
        return t
    }()
    init(
        owner: Workspace, session: Session, target: StreamTarget, rpc: EngineRPC, kind: StreamKind,
        container: String
    ) {
        self.workspace = owner
        self.profile = session.profile
        self.accessEpoch = session.accessEpoch
        self.connectionEpoch = session.connectionEpoch
        self.generation = session.generation
        self.target = target
        self.rpc = rpc
        self.kind = kind
        self.container = container
        super.init()
    }
    func presentForward() {
        guard kind == .forward, let pod else { return }
        let w = NSWindow(
            contentRect: .zero, styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
        w.title = "\(kind.title) · \(profile.name) / \(pod.namespace) / \(pod.name)"
        w.isReleasedWhenClosed = false
        w.delegate = self
        let host = NSHostingView(
            rootView: StreamPanel(stream: self).background(Color(nsColor: .windowBackgroundColor)))
        host.sizingOptions = []
        w.contentView = host
        w.contentMinSize = .init(width: 470, height: 220)
        w.setContentSize(.init(width: 470, height: 220))
        w.center()
        window = w
        if qaMode {
            w.setFrameOrigin(.init(x: -16000, y: -16000))
            w.orderBack(nil)
        } else {
            w.makeKeyAndOrderFront(nil)
        }
    }
    func windowWillClose(_ notification: Notification) {
        finish("窗口已关闭")
        window?.contentView = nil
        window = nil
        workspace?.streams.removeValue(forKey: id)
    }
    func close() {
        if kind == .forward {
            window?.close()
            return
        }
        finish("标签已关闭")
        guard workspace?.streams.removeValue(forKey: id) != nil else { return }
        workspace?.clearWorkspaceShellSelection(tabID, instance: profile.id)
    }

    func focusIfActive() {
        DispatchQueue.main.async { [weak self] in
            guard let self, phase == .running,
                workspace?.selection == profile.id, workspace?.current?.selectedTab == tabID,
                let window = terminal.window, window.isKeyWindow
            else { return }
            window.makeFirstResponder(terminal)
        }
    }

    func verify(_ sessions: [Session]) {
        if !sessions.contains(where: { $0.profile == profile && $0.accessEpoch == accessEpoch }) {
            guard !discarding else { return }
            discarding = true
            if kind.isTerminal {
                terminal.resetToInitialState()
                terminal.clearScrollback()
                testTail = ""
            }
            window?.contentView = NSHostingView(rootView: Text("目标或权限已变化，会话已清除。").padding())
            finish("会话已清除")
            DispatchQueue.main.async { [weak self] in self?.close() }
            return
        }
        guard phase != .ended else { return }
        guard workspace?.rpc === rpc, let s = sessions.first(where: matches), targetExists(in: s)
        else {
            let resource = kind == .nodeShell ? "节点" : "Pod"
            finish("连接中断或\(resource)已变更。请从实例重新打开。")
            return
        }
    }
    private func targetExists(in session: Session) -> Bool {
        switch target {
        case .pod(let pod):
            guard let i = session.snapshot.index[pod.uid] else { return false }
            return session.pods[i].namespace == pod.namespace && session.pods[i].name == pod.name
        case .node(let node, _):
            return NodeTerminalOrigin(session).contains(node, in: session)
        }
    }
    private func matches(_ s: Session) -> Bool {
        s.profile == profile && s.generation == generation && s.accessEpoch == accessEpoch
            && s.connectionEpoch == connectionEpoch && s.isOnline
    }
    func openContainer(_ container: String) {
        guard let pod, let workspace, let live = workspace.sessions.first(where: matches) else { return }
        workspace.openStream(live, pod, .terminal, container: container)
    }
    var valid: Bool {
        switch kind {
        case .terminal: return !container.isEmpty
        case .nodeShell: return true
        case .forward:
            return (1...65535).contains(Int(remote) ?? -1)
                && (local.isEmpty || (1...65535).contains(Int(local) ?? -1))
        }
    }
    func start() {
        guard phase == .initial, valid, let workspace else { return }
        verify(workspace.sessions)
        guard phase == .initial else { return }
        phase = .starting
        message = kind == .nodeShell ? "正在启动节点调试 Pod…" : "正在连接"
        reader = Task {
            [weak self, kind, rpc, profile, id, target, container, columns, rows, local, remote] in
            do {
                var fields: [String: Any] = ["streamID": id, "name": target.name, "columns": columns, "rows": rows]
                switch target {
                case .pod(let pod):
                    fields["namespace"] = pod.namespace
                    fields["uid"] = pod.uid
                    fields["container"] = container
                    fields["localPort"] = Int(local) ?? 0
                    fields["remotePort"] = Int(remote) ?? 0
                case .node(_, let uid):
                    fields["uid"] = uid
                }
                let payload = try await profile.scopedPayload(fields)
                try Task.checkCancellation()
                for try await line in rpc.subscribe(payload, command: kind.rawValue) {
                    try Task.checkCancellation()
                    let e = try JSONDecoder().decode(StreamEvent.self, from: Data(line.utf8))
                    guard let self, e.streamID == id else { throw Failure("stream identity") }
                    self.accept(e)
                    if self.phase == .ended { return }
                    await Task.yield()
                }
                self?.finish("会话已结束")
            } catch {
                if !Task.isCancelled {
                    let resource = kind == .nodeShell ? "节点" : "Pod"
                    self?.finish("会话中断，请从\(resource)重新打开。")
                }
            }
        }
    }
    private func accept(_ e: StreamEvent) {
        guard phase != .ended else { return }
        switch e.state {
        case "ready":
            port = e.localPort
            shell = e.shell ?? ""
            phase = .running
            message = "已连接"
            if kind.isTerminal {
                resize()
                focusIfActive()
            }
        case "output" where kind.isTerminal:
            terminal.feed(text: e.text)
            if qaMode { testTail = String((testTail + e.text).suffix(4096)) }
        case "closed": finish("会话已结束")
        default:
            finish(e.error.isEmpty ? "会话异常，请重新打开。" : e.error)
            // The stream can belong to an instance hidden by the sidebar selection.
            guard e.state == "error", let workspace, workspace.rpc === rpc,
                let i = workspace.sessions.firstIndex(where: matches)
            else { return }
            if e.stage == "auth" {
                workspace.sessions[i].clearSensitiveSnapshots()
            } else if e.stage == "rbac", e.readDenied == true, let pod {
                workspace.sessions[i].revokeDocumentAccess(
                    resource: "pods", namespace: pod.namespace, message: e.error)
            }
        }
    }
    func finish(_ reason: String) {
        guard phase != .ended else { return }
        let started = phase != .initial
        phase = .ended
        message = reason
        pending.removeAll()
        reader?.cancel()
        sender?.cancel()
        reader = nil
        sender = nil
        if started {
            Task { [id, rpc] in
                _ = try? await rpc.call("streamClose", "{\"streamID\":\"\(id)\"}", timeout: 2)
            }
        }
    }
    private func enqueue(_ action: String, _ body: [String: Any]) {
        guard phase == .running else { return }
        var data = body
        data["streamID"] = id
        guard let json = try? JSONSerialization.data(withJSONObject: data), pending.count < 128 else {
            finish("输入队列已满，会话已停止。请检查远程执行结果。")
            return
        }
        if action == "terminalResize", pending.last?.command == action { pending.removeLast() }
        pending.append((action, String(decoding: json, as: UTF8.self)))
        guard sender == nil else { return }
        sender = Task { [weak self] in
            guard let self else { return }
            defer { self.sender = nil }
            while !Task.isCancelled && self.phase == .running && !self.pending.isEmpty {
                let next = self.pending.removeFirst()
                do {
                    let raw = try await self.rpc.call(next.command, next.payload, timeout: 4)
                    let e = try JSONDecoder().decode(StreamEvent.self, from: Data(raw.utf8))
                    guard e.streamID == self.id, e.state == "ok" else {
                        self.finish(e.error.isEmpty ? "输入未确认，会话已关闭。" : e.error)
                        return
                    }
                } catch {
                    self.finish("输入状态未知，会话已停止。请检查远程执行结果。")
                }
            }
        }
    }
    private func resize() { enqueue("terminalResize", ["columns": columns, "rows": rows]) }
    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        guard newCols > 0, newRows > 0 else { return }
        columns = newCols
        rows = newRows
        resize()
    }
    func send(source: TerminalView, data: ArraySlice<UInt8>) {
        guard phase == .running else { return }
        guard data.count <= 16384, let value = String(bytes: data, encoding: .utf8) else {
            finish("仅支持单次 16 KiB 以内的 UTF-8 输入，终端已关闭。")
            return
        }
        if !value.isEmpty { enqueue("terminalInput", ["text": value]) }
    }
    // Remote escape sequences must not change the window identity, open links,
    // send notifications, or use the system clipboard.
    func setTerminalTitle(source: TerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    func scrolled(source: TerminalView, position: Double) {}
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    func requestOpenLink(source: TerminalView, request: TerminalLinkRequest) {}
    func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {}
    func clipboardCopy(source: TerminalView, content: Data) {}
    func clipboardRead(source: TerminalView) -> Data? { nil }
    func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}
    func notification(source: TerminalView, title: String, body: String) {}
    func bell(source: TerminalView) {}
}
