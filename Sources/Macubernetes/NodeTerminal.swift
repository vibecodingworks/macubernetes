import AppKit
import SwiftUI
import Transport

struct NodeSSHTarget: Codable, Equatable {
    var host = ""
    var configPath = ""

    var valid: Bool {
        host.utf8.count <= 253 && host.wholeMatch(of: #/[A-Za-z0-9_][A-Za-z0-9_.-]*/#) != nil
            && (configPath.isEmpty || configPath.hasPrefix("/"))
            && !configPath.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }

    func arguments() throws -> [String] {
        guard valid else { throw Failure("请输入有效的 SSH Host 别名和配置文件。") }
        var args = [
            "-tt", "-a", "-x",
            "-o", "BatchMode=yes",
            "-o", "StrictHostKeyChecking=yes",
            "-o", "NoHostAuthenticationForLocalhost=no",
            "-o", "VerifyHostKeyDNS=no",
            "-o", "UpdateHostKeys=no",
            "-o", "PermitLocalCommand=no",
            "-o", "RemoteCommand=none",
            "-o", "ClearAllForwardings=yes",
            "-o", "ControlMaster=no",
            "-o", "ControlPath=none",
            "-o", "ControlPersist=no",
            "-o", "ForkAfterAuthentication=no",
            "-o", "Tunnel=no",
            "-o", "EscapeChar=none",
            "-o", "ConnectTimeout=9",
            "-o", "ConnectionAttempts=1",
            "-o", "ServerAliveInterval=5",
            "-o", "ServerAliveCountMax=2",
        ]
        if !configPath.isEmpty { args += ["-F", configPath] }
        return args + ["--", host]
    }
}

@MainActor final class NodeSSHSettings {
    // The managed copy gets a new identifier after every successful save.
    // A snapshot restored into a different cluster can still have the same Node UID.
    private struct Key: Hashable, Codable { let instance, configuration, context, nodeUID: String }
    private let defaults: UserDefaults?
    private let preference = "nodeSSH.v2"
    private var targets: [Key: NodeSSHTarget]

    init() {
        let defaults = benchMode ? nil : UserDefaults.standard
        self.defaults = defaults
        targets =
            defaults?.data(forKey: preference).flatMap {
                try? JSONDecoder().decode([Key: NodeSSHTarget].self, from: $0)
            } ?? [:]
    }
    private func key(_ profile: Profile, _ node: ResourceRow) -> Key? {
        guard let uid = node.uid, !uid.isEmpty else { return nil }
        return Key(instance: profile.id, configuration: profile.file, context: profile.context, nodeUID: uid)
    }
    func target(profile: Profile, node: ResourceRow) -> NodeSSHTarget? {
        guard let key = key(profile, node) else { return nil }
        return targets[key]
    }
    func set(_ target: NodeSSHTarget?, profile: Profile, node: ResourceRow) {
        guard let key = key(profile, node) else { return }
        targets[key] = target
        defaults?.set(try? JSONEncoder().encode(targets), forKey: preference)
    }
    func remove(instance: String) {
        guard targets.keys.contains(where: { $0.instance == instance }) else { return }
        targets = targets.filter { $0.key.instance != instance }
        defaults?.set(try? JSONEncoder().encode(targets), forKey: preference)
    }
}

struct NodeTerminalOrigin: Equatable {
    let profile: Profile
    let generation, accessEpoch, connectionEpoch: UUID

    init(_ session: Session) {
        profile = session.profile
        generation = session.generation
        accessEpoch = session.accessEpoch
        connectionEpoch = session.connectionEpoch
    }

    func matches(_ session: Session) -> Bool {
        session.isOnline && self == Self(session)
    }
    func contains(_ node: ResourceRow, in session: Session) -> Bool {
        matches(session) && node.uid?.isEmpty == false
            && session.directory[.nodes]?.items.contains {
                $0.uid == node.uid && $0.name == node.name
            } == true
    }
}

extension Workspace {
    func setNodeSSHTarget(_ target: NodeSSHTarget?, origin: NodeTerminalOrigin, node: ResourceRow) {
        guard let session = current, session.route == .nodes, session.selectedTab == nil,
            origin.contains(node, in: session),
            target?.valid != false
        else { return }
        nodeSSH.set(target, profile: session.profile, node: node)
        for terminal in nodeTerminals.values { terminal.verify(sessions) }
        if target != nil { openNodeTerminal(origin, node) }
    }

    @discardableResult
    func openNodeTerminal(_ origin: NodeTerminalOrigin, _ node: ResourceRow) -> NodeTerminal? {
        guard let session = current, session.route == .nodes, session.selectedTab == nil,
            origin.contains(node, in: session), let rpc,
            let target = nodeSSH.target(profile: session.profile, node: node), target.valid
        else { return nil }
        guard nodeTerminals.count < 12 else {
            alertText = "请先关闭部分节点终端。"
            return nil
        }
        let terminal = NodeTerminal(owner: self, origin: origin, node: node, target: target, rpc: rpc)
        nodeTerminals[terminal.id] = terminal
        selectWorkspaceShell(terminal.id, instance: session.id)
        terminal.open()
        return terminal
    }
}

@MainActor final class NodeTerminal: ObservableObject {
    let id = UUID()
    let opened = ContinuousClock.now
    let origin: NodeTerminalOrigin
    let node: ResourceRow
    let target: NodeSSHTarget
    let shell = ContextShell()
    private let rpc: EngineRPC
    private weak var owner: Workspace?
    private var opener: Task<Void, Never>?
    private var invalidated = false
    private var discarding = false
    @Published private(set) var message = "正在核对节点身份…"
    @Published private(set) var ended = false

    init(owner: Workspace, origin: NodeTerminalOrigin, node: ResourceRow, target: NodeSSHTarget, rpc: EngineRPC) {
        self.owner = owner
        self.origin = origin
        self.node = node
        self.target = target
        self.rpc = rpc
    }

    func open() {
        shell.onExit = { [weak self] in self?.finish("SSH 已退出。", clear: false) }
        opener = Task { [weak self] in
            guard let self, let uid = node.uid else { return }
            do {
                let payload = try await origin.profile.scopedPayload(["name": node.name, "uid": uid])
                let response = try await rpc.call("nodeIdentity", payload, timeout: 12)
                try Task.checkCancellation()
                let reply = try JSONDecoder().decode(NodeIdentityReply.self, from: Data(response.utf8))
                verify(owner?.sessions ?? [])
                guard !ended else { return }
                if !reply.error.isEmpty {
                    finish(reply.error)
                    if reply.stage == "auth", let owner,
                        let i = owner.sessions.firstIndex(where: { self.origin.matches($0) })
                    {
                        owner.sessions[i].clearSensitiveSnapshots()
                    }
                    return
                }
                try shell.startSSH(target, focus: false)
                message = "OpenSSH · 严格校验主机密钥"
                focusIfActive()
            } catch {
                if !Task.isCancelled { finish("未能打开节点终端，请检查连接和 SSH 配置。") }
            }
        }
    }

    func verify(_ sessions: [Session]) {
        if !sessions.contains(where: {
            $0.profile == origin.profile && $0.accessEpoch == origin.accessEpoch
        }) {
            guard !discarding else { return }
            discarding = true
            invalidate("目标或权限已变化，会话已清除。")
            DispatchQueue.main.async { [weak self] in self?.close() }
            return
        }
        if owner?.rpc !== rpc || !sessions.contains(where: { origin.contains(node, in: $0) })
            || owner?.nodeSSH.target(profile: origin.profile, node: node) != target
        {
            invalidate("节点、SSH 目标或实例连接已变化，请从节点列表重新打开。")
        }
    }

    func invalidate(_ reason: String) {
        guard !invalidated else { return }
        invalidated = true
        if ended {
            shell.clearOutput()
            message = reason
        } else {
            finish(reason)
        }
    }

    func finish(_ reason: String, clear: Bool = true) {
        guard !ended else { return }
        ended = true
        message = reason
        opener?.cancel()
        opener = nil
        shell.stop(clear: clear)
    }

    func close() {
        finish("标签已关闭")
        guard owner?.nodeTerminals.removeValue(forKey: id) != nil else { return }
        owner?.clearWorkspaceShellSelection(id, instance: origin.profile.id)
    }

    func focusIfActive() {
        DispatchQueue.main.async { [weak self] in
            guard let self, !ended, owner?.selection == origin.profile.id, owner?.current?.selectedTab == id,
                let window = shell.view.window, window.isKeyWindow
            else { return }
            window.makeFirstResponder(shell.view)
        }
    }
}

private struct NodeIdentityReply: Decodable {
    let stage, error: String
}

struct NodeTerminalView: View {
    @ObservedObject var terminal: NodeTerminal

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "server.rack")
                Text(terminal.node.name).fontWeight(.medium)
                Text(terminal.target.host).monospaced().foregroundStyle(.secondary)
                Spacer()
                Text(terminal.message).foregroundStyle(.secondary).textSelection(.enabled)
                if terminal.ended { Button("关闭") { terminal.close() }.controlSize(.small) }
            }.font(.system(size: 12)).lineLimit(1).padding(.horizontal, 15).frame(height: 38)
            Divider()
            ContextSurface(shell: terminal.shell)
                .padding(.horizontal, 12).padding(.vertical, 9)
                .background(Color(nsColor: terminal.shell.view.nativeBackgroundColor))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }.background(Color(nsColor: .windowBackgroundColor))
            .accessibilityIdentifier("workspace.node-ssh-shell").onAppear { terminal.focusIfActive() }
    }
}
