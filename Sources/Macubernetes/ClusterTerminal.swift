import AppKit
import SwiftUI
import Transport

private struct TerminalConfig: Decodable, Sendable {
    let path, error, stage, context, namespace: String

    static func open(_ rpc: EngineRPC, id: UUID, profile: Profile) async throws -> Self {
        let payload = try await profile.runtimePayload()
        let body: [String: Any] = [
            "id": id.uuidString, "profile": try JSONSerialization.jsonObject(with: Data(payload.utf8)),
        ]
        let json = try JSONSerialization.data(withJSONObject: body)
        let response = try await rpc.call("openContext", String(decoding: json, as: UTF8.self), timeout: 12)
        return try JSONDecoder().decode(Self.self, from: Data(response.utf8))
    }
    static func release(_ rpc: EngineRPC, id: UUID) async {
        guard let json = try? JSONEncoder().encode(["id": id.uuidString]) else { return }
        _ = try? await rpc.call("closeContext", String(decoding: json, as: UTF8.self), timeout: 3)
    }
}

extension Workspace {
    @discardableResult func openTerminal(_ session: Session) -> ClusterTerminal? {
        guard let rpc, session.isOnline,
            sessions.contains(where: {
                $0.isOnline && $0.profile == session.profile && $0.generation == session.generation
                    && $0.accessEpoch == session.accessEpoch
            })
        else {
            alertText = "请先连接实例。"
            return nil
        }
        guard terminals.count < 12 else {
            alertText = "请先关闭部分实例终端。"
            return nil
        }
        let terminal = ClusterTerminal(owner: self, session: session, rpc: rpc)
        terminals[terminal.id] = terminal
        terminal.open()
        return terminal
    }
}

/// Local PTY pinned to the immutable connection, independent of the window's
/// current sidebar selection. No command history or input is replayed.
@MainActor final class ClusterTerminal: NSObject, ObservableObject, NSWindowDelegate {
    enum Phase { case opening, running, ended }
    let id = UUID()
    let profile: Profile
    let generation, accessEpoch: UUID
    let shell = ContextShell()
    private let rpc: EngineRPC
    private weak var owner: Workspace?
    private(set) var window: NSWindow?
    @Published private(set) var phase: Phase = .opening
    @Published private(set) var namespace = ""
    @Published private(set) var context = ""
    @Published private(set) var message = ""
    private var disposed = false

    init(owner: Workspace, session: Session, rpc: EngineRPC) {
        self.owner = owner
        self.rpc = rpc
        profile = session.profile
        generation = session.generation
        accessEpoch = session.accessEpoch
        super.init()
    }
    func open() {
        let panel = NSWindow(
            contentRect: .zero, styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered,
            defer: false)
        panel.title = "实例终端 · " + profile.name
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        let host = NSHostingView(rootView: ClusterTerminalView(terminal: self))
        host.sizingOptions = []
        panel.contentView = host
        panel.contentMinSize = NSSize(width: 580, height: 310)
        panel.setContentSize(NSSize(width: 865, height: 522))
        panel.center()
        window = panel
        if qaMode || connectionCommand {
            panel.setFrameOrigin(NSPoint(x: -16000, y: -16000))
            panel.orderBack(nil)
        } else {
            panel.makeKeyAndOrderFront(nil)
        }
        shell.onExit = { [weak self] in self?.finish("本机 Shell 已退出。") }
        // A late reply must close the grant even if the window was dismissed
        // while the engine was allocating its ephemeral configuration.
        Task { [self] in
            do {
                let config = try await TerminalConfig.open(rpc, id: id, profile: profile)
                guard phase == .opening, owner?.rpc === rpc, matches(owner?.sessions ?? []) else {
                    await TerminalConfig.release(rpc, id: id)
                    finish("原连接已失效。")
                    return
                }
                guard config.error.isEmpty, config.path.hasPrefix("/"), !config.context.isEmpty,
                    profile.context.isEmpty || profile.context == config.context
                else {
                    finish(config.error.isEmpty ? "无法确认实例上下文，请重新连接。" : config.error)
                    return
                }
                namespace = config.namespace.isEmpty ? "default" : config.namespace
                context = config.context
                try shell.start(kubeconfig: config.path, id: id)
                phase = .running
                await Task.yield()
                if !qaMode { window?.makeFirstResponder(shell.view) }
            } catch { finish("实例终端启动失败。请确认集群仍在线并重新打开。") }
        }
    }
    private func matches(_ sessions: [Session]) -> Bool {
        sessions.contains {
            $0.profile == profile && $0.generation == generation && $0.accessEpoch == accessEpoch && $0.isOnline
        }
    }
    func verify(_ sessions: [Session]) {
        if phase != .ended && !matches(sessions) { finish("原连接已断开或身份发生变化。重新连接实例后，请打开新的终端。") }
    }
    func finish(_ detail: String) {
        guard phase != .ended else { return }
        phase = .ended
        message = detail
        shell.stop()
        Task { [rpc, id] in await TerminalConfig.release(rpc, id: id) }
    }
    func windowWillClose(_ notification: Notification) {
        guard !disposed else { return }
        disposed = true
        finish("已关闭")
        window?.contentView = nil
        window = nil
        owner?.terminals.removeValue(forKey: id)
    }
}

private struct ClusterTerminalView: View {
    @ObservedObject var terminal: ClusterTerminal
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 9) {
                Image(systemName: "terminal")
                Text(terminal.profile.name).fontWeight(.medium).lineLimit(1)
                Image(systemName: "chevron.right").foregroundStyle(.secondary).font(.system(size: 9))
                Text(terminal.context.isEmpty ? terminal.profile.context : terminal.context)
                    .monospaced().lineLimit(1).truncationMode(.middle)
                if !terminal.namespace.isEmpty {
                    Divider().frame(height: 13)
                    Text(terminal.namespace).monospaced().lineLimit(1).help("初始命名空间")
                }
                Spacer(minLength: 6)
                StatusDot(color: terminal.phase == .running ? .green : .secondary)
                Text(terminal.phase == .running ? "本机 zsh" : terminal.phase == .opening ? "正在准备" : "已结束")
                    .foregroundStyle(.secondary).fixedSize()
            }.font(.system(size: 12)).padding(.horizontal, 15).frame(height: 38)
            Divider()
            ZStack {
                ContextSurface(shell: terminal.shell)
                    .padding(.horizontal, 12).padding(.vertical, 9)
                    .background(Color(nsColor: terminal.shell.view.nativeBackgroundColor))
                    .allowsHitTesting(terminal.phase == .running)
                    .opacity(terminal.phase == .opening ? 0 : 1)
                if terminal.phase == .opening { ProgressView().controlSize(.small) }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            HStack(spacing: 8) {
                if terminal.phase == .ended {
                    Text(terminal.message).lineLimit(2).textSelection(.enabled)
                    Spacer()
                    Button("关闭") { terminal.window?.close() }.controlSize(.small)
                } else {
                    Image(systemName: "lock")
                    Text("独立配置 · 临时主目录").help("切换实例不会改变这个终端。关闭或断开将清理临时主目录，需要保留的文件请保存在其他目录。")
                    Text("·")
                    Text("命令使用当前身份的集群权限，不经过图形界面预览。").lineLimit(1)
                    Spacer(minLength: 4)
                    Text(terminal.profile.ssh ? "SSH 隧道" : "直连")
                }
            }.font(.system(size: 11.5)).foregroundStyle(.secondary).padding(.horizontal, 14).frame(minHeight: 30)
        }.background(Color(nsColor: .windowBackgroundColor))
    }
}
