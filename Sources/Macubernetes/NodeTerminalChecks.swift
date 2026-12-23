import AppKit
import Darwin

extension AppDelegate {
    func checkNodeShell() async throws {
        let w = workspace
        guard qaMode, w.selection == "tunnel", let alpha = w.current, alpha.profile.demo,
            let node = alpha.directory[.nodes]?.items.first, node.uid?.isEmpty == false,
            w.nodeSSH.target(profile: alpha.profile, node: node) == nil
        else { throw Failure("isolated node shell fixtures") }
        let origin = NodeTerminalOrigin(alpha)
        func wait(_ label: String, _ test: () -> Bool) async throws {
            for _ in 0..<120 {
                if test() { return }
                try await Task.sleep(for: .milliseconds(50))
            }
            throw Failure("node shell " + label)
        }
        var stale = node
        stale.uid = "old-node-shell-uid"
        guard w.openNodeShell(origin, stale) == nil,
            let shell = w.openNodeShell(origin, node),
            shell.window?.title == "节点 Shell · \(alpha.profile.name) / \(node.name)",
            shell.phase == .starting, shell.message.contains("调试 Pod")
        else { throw Failure("node shell identity and startup") }
        defer {
            shell.window?.close()
            try? w.simulateForCheck("normal")
            w.selection = "tunnel"
        }
        w.selection = "direct"
        guard w.openNodeShell(origin, node) == nil else { throw Failure("node shell crossed instances") }
        try await wait("ready") {
            shell.phase == .ended || shell.testTail.contains("Macubernetes Lab · simulated shell")
        }
        guard shell.phase == .running, shell.shell == "/bin/sh" else {
            throw Failure("node shell failed · " + shell.message)
        }
        shell.send(source: shell.terminal, data: Array("hello\r".utf8)[...])
        try await wait("input") { shell.testTail.contains("Hello from Macubernetes Lab") }
        try snapshot(
            "node-shell", shell.window?.contentView, terminalBackground: shell.terminal.nativeBackgroundColor)
        shell.send(source: shell.terminal, data: Array("exit\r".utf8)[...])
        try await wait("exit") { shell.phase == .ended }
        guard shell.testTail.contains("logout"), shell.message == "会话已结束" else {
            throw Failure("node shell exit · " + shell.message)
        }
        shell.window?.close()
        w.selection = "tunnel"
        try w.simulateForCheck("node-shell-forbidden")
        try await Task.sleep(for: .milliseconds(180))
        guard let denied = w.openNodeShell(origin, node) else { throw Failure("node shell permission window") }
        defer { denied.window?.close() }
        try await wait("create denied") { denied.phase == .ended }
        guard denied.message.contains("拒绝创建节点调试 Pod"), denied.testTail.isEmpty,
            w.current?.directory[.nodes]?.items.first?.uid == node.uid, w.current?.isOnline == true
        else { throw Failure("node shell create failure · " + denied.message) }
        print(
            "PASS Kubernetes Node Shell without SSH, instance and UID checks, input, exit and create policy refusal"
        )
    }

    func checkNodeTerminal() async throws {
        let w = workspace
        guard qaMode, w.selection == "tunnel", let alpha = w.current, alpha.profile.demo,
            let node = alpha.directory[.nodes]?.items.first, node.uid?.isEmpty == false,
            let rpc = w.rpc
        else { throw Failure("isolated node terminal fixtures") }
        let origin = NodeTerminalOrigin(alpha)
        func wait(_ label: String, _ test: () -> Bool) async throws {
            for _ in 0..<120 {
                if test() { return }
                try await Task.sleep(for: .milliseconds(50))
            }
            throw Failure("node terminal " + label)
        }
        guard w.openNodeTerminal(origin, node) == nil,
            !NodeSSHTarget(host: "-ProxyCommand", configPath: "").valid
        else { throw Failure("node terminal opened without an explicit valid target") }

        let stale = try await alpha.profile.scopedPayload(["name": node.name, "uid": "old-node-test-uid"])
        let result = try await rpc.call("nodeIdentity", stale, timeout: 12)
        let reply = try JSONSerialization.jsonObject(with: Data(result.utf8)) as? [String: Any]
        guard reply?["stage"] as? String == "stale" else {
            throw Failure("same-name Node replacement not detected")
        }

        defer { w.nodeSSH.set(nil, profile: alpha.profile, node: node) }
        w.nodeSSH.set(
            NodeSSHTarget(host: "kh-node-lab-wrong", configPath: alpha.profile.sshConfig),
            profile: alpha.profile, node: node)
        guard let rejected = w.openNodeTerminal(origin, node) else { throw Failure("SSH negative test window") }
        defer { rejected.window?.close() }
        try await wait("changed host key rejected") { rejected.ended }
        guard rejected.shell.screenContains("Host key verification failed") else {
            throw Failure("OpenSSH did not report host identity refusal")
        }
        try snapshot(
            "node-ssh-host-key-rejected", rejected.window?.contentView,
            terminalBackground: rejected.shell.view.nativeBackgroundColor)

        w.nodeSSH.set(
            NodeSSHTarget(host: "kh-node-lab", configPath: alpha.profile.sshConfig),
            profile: alpha.profile, node: node)
        var replacedConnection = alpha.profile
        replacedConnection.file = "managed://replacement-test-copy"
        guard let terminal = w.openNodeTerminal(origin, node),
            w.nodeSSH.target(profile: w.sessions[1].profile, node: node) == nil,
            w.nodeSSH.target(profile: replacedConnection, node: node) == nil
        else { throw Failure("node SSH settings crossed a connection identity boundary") }
        defer { terminal.window?.close() }
        try await wait("verified SSH session") { terminal.shell.screenContains("Macubernetes Lab node SSH") }
        terminal.shell.sendInput("hello\r")
        try await wait("interactive input") { terminal.shell.screenContains("Hello from Macubernetes Lab") }
        try snapshot(
            "node-ssh", terminal.window?.contentView, terminalBackground: terminal.shell.view.nativeBackgroundColor)
        w.selection = "direct"
        let wrongInstance = w.openNodeTerminal(origin, node)
        w.selection = "tunnel"
        guard wrongInstance == nil, !terminal.ended else { throw Failure("node terminal did not stay pinned") }
        terminal.shell.sendInput("exit\r")
        try await wait("interactive exit") { terminal.ended }
        guard terminal.shell.screenContains("Hello from Macubernetes Lab"),
            let closing = w.openNodeTerminal(origin, node)
        else { throw Failure("Node SSH transcript disappeared before target changed") }
        defer { closing.window?.close() }
        try await wait("second SSH session") { closing.shell.screenContains("Macubernetes Lab node SSH") }
        guard let pid = closing.shell.testProcessID, pid > 1 else { throw Failure("Node SSH PTY process") }
        closing.window?.close()
        try await wait("PTY process reaped after close") { kill(pid, 0) == -1 && errno == ESRCH }
        w.nodeSSH.set(nil, profile: alpha.profile, node: node)
        terminal.verify(w.sessions)
        guard !terminal.shell.screenContains("Hello from Macubernetes Lab") else {
            throw Failure("ended Node SSH terminal retained output after target was removed")
        }
        print("PASS Node SSH process cleanup after closing and transcript clearing after target removal")
        print(
            "PASS Node SSH explicit alias, UID validation, changed host key refusal, interactive PTY and instance isolation"
        )
    }
}
