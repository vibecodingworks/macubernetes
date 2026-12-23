import AppKit
import ApplicationServices
import Darwin

extension AppDelegate {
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
        guard let rejected = w.openNodeTerminal(origin, node) else { throw Failure("SSH negative test tab") }
        defer { rejected.close() }
        try await wait("changed host key rejected") { rejected.ended }
        guard rejected.shell.screenContains("Host key verification failed"),
            rejected.shell.view.window === window,
            w.current.map({ w.selectedNodeShell(in: $0) === rejected }) == true
        else {
            throw Failure("OpenSSH did not report host identity refusal")
        }
        try snapshot("node-ssh-host-key-rejected")
        guard w.closeWorkspaceTabs([rejected.id], in: alpha.id), w.nodeTerminals[rejected.id] == nil else {
            throw Failure("node SSH refusal tab was not closed")
        }

        w.nodeSSH.set(
            NodeSSHTarget(host: "kh-node-lab", configPath: alpha.profile.sshConfig),
            profile: alpha.profile, node: node)
        var replacedConnection = alpha.profile
        replacedConnection.file = "managed://replacement-test-copy"
        let opened: NodeTerminal?
        if AXIsProcessTrusted() {
            let app = AXUIElementCreateApplication(getpid())
            func attribute(_ name: String, on element: AXUIElement) -> CFTypeRef? {
                var result: CFTypeRef?
                return AXUIElementCopyAttributeValue(element, name as CFString, &result) == .success ? result : nil
            }
            func findRow(in element: AXUIElement, depth: Int = 0) -> AXUIElement? {
                guard depth < 24 else { return nil }
                if attribute(kAXIdentifierAttribute, on: element) as? String == "directory.row." + node.name {
                    return element
                }
                let children = attribute(kAXChildrenAttribute, on: element) as? [AXUIElement] ?? []
                return children.lazy.compactMap { findRow(in: $0, depth: depth + 1) }.first
            }
            try await wait("activate Node row") {
                guard let row = findRow(in: app) else { return false }
                return AXUIElementPerformAction(row, kAXPressAction as CFString) == .success
            }
            try await wait("Node row opens the workspace tab") {
                w.current.flatMap { w.selectedNodeShell(in: $0) } != nil
            }
            opened = w.current.flatMap { w.selectedNodeShell(in: $0) }
            print("PASS Node row press opens the configured SSH target in the workspace tab")
        } else {
            opened = w.openNodeTerminal(origin, node)
        }
        guard let terminal = opened,
            w.nodeSSH.target(profile: w.sessions[1].profile, node: node) == nil,
            w.nodeSSH.target(profile: replacedConnection, node: node) == nil
        else { throw Failure("node SSH settings crossed a connection identity boundary") }
        defer { terminal.close() }
        try await wait("verified SSH session inside the main window") {
            terminal.shell.screenContains("Macubernetes Lab node SSH") && terminal.shell.view.window === window
        }
        terminal.shell.sendInput("hello\r")
        try await wait("interactive input") { terminal.shell.screenContains("Hello from Macubernetes Lab") }
        try snapshot("node-ssh")
        let process = terminal.shell.testProcessID
        w.selection = "direct"
        let wrongInstance = w.openNodeTerminal(origin, node)
        try await wait("hidden in the other instance") { terminal.shell.view.window == nil }
        guard w.current.map({ w.shellTabs(in: $0).isEmpty }) == true else {
            throw Failure("node SSH tab leaked into the other instance")
        }
        w.selection = "tunnel"
        try await wait("restored original node tab") { terminal.shell.view.window === window }
        guard wrongInstance == nil, !terminal.ended, process != nil, process == terminal.shell.testProcessID else {
            throw Failure("node terminal did not stay pinned")
        }
        terminal.shell.sendInput("exit\r")
        try await wait("interactive exit") { terminal.ended }
        guard terminal.shell.screenContains("Hello from Macubernetes Lab"),
            let closing = w.openNodeTerminal(origin, node)
        else { throw Failure("Node SSH transcript disappeared before target changed") }
        defer { closing.close() }
        try await wait("second SSH session") { closing.shell.screenContains("Macubernetes Lab node SSH") }
        guard let pid = closing.shell.testProcessID, pid > 1 else { throw Failure("Node SSH PTY process") }
        guard w.closeWorkspaceTabs([closing.id], in: alpha.id), w.nodeTerminals[closing.id] == nil,
            w.current?.selectedTab != closing.id
        else { throw Failure("closing node tab did not remove the session") }
        try await wait("PTY process reaped after close") { kill(pid, 0) == -1 && errno == ESRCH }
        w.nodeSSH.set(nil, profile: alpha.profile, node: node)
        terminal.verify(w.sessions)
        guard !terminal.shell.screenContains("Hello from Macubernetes Lab") else {
            throw Failure("ended Node SSH terminal retained output after target was removed")
        }
        print("PASS Node SSH in the main window, tab close reaps PTY, and removing target clears transcript")
        print(
            "PASS Node SSH explicit alias, UID validation, changed host key refusal, interactive PTY and instance isolation"
        )
    }
}
