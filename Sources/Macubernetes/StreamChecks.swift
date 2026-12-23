import AppKit

extension AppDelegate {
    func checkStreamPermissions() async throws {
        let w = workspace
        guard qaMode, w.sessions.count == 2, w.sessions.allSatisfy({ $0.profile.demo && $0.isOnline }),
            w.selection == "tunnel", let alpha = w.current,
            let pod = alpha.pods.first(where: { $0.name.hasPrefix("api-gateway-") })
        else { throw Failure("isolated stream permission fixtures") }
        let beta = w.sessions[1].connectionEpoch
        defer {
            w.simulate(.normal)
            w.selection = "tunnel"
        }
        func wait(_ label: String, _ test: () -> Bool) async throws {
            for _ in 0..<200 {
                if test() { return }
                try await Task.sleep(for: .milliseconds(50))
            }
            throw Failure("stream permissions " + label)
        }
        func denied(_ mode: String, _ kind: StreamKind) async throws {
            w.selection = "direct"
            try w.simulateForCheck(mode)
            try await Task.sleep(for: .milliseconds(180))
            guard let stream = w.openStream(alpha, pod, kind) else { throw Failure("stream permission session") }
            defer { stream.close() }
            if kind == .forward { stream.start() }
            try await wait(mode) { stream.phase == .ended }
            guard stream.port == 0, stream.testTail.isEmpty, w.selection == "direct",
                w.sessions[1].connectionEpoch == beta, w.sessions[1].isOnline
            else { throw Failure("permission failure leaked to Beta or started a stream") }
        }
        w.sessions[0].open(pod, logs: false)
        try await wait("Pod YAML") { w.current?.currentDocument?.canEditYAML == true }
        guard let doc = w.current?.currentDocument, let editor = w.changeWindow(w.sessions[0], doc, .apply)
        else { throw Failure("stream permission editor") }
        defer { editor.closeNow() }
        try await wait("editor") { editor.phase == "draft" && !editor.yaml.isEmpty }
        try await denied("streams-forbidden", .terminal)
        guard editor.phase == "draft", w.sessions[0].currentDocument?.canEditYAML == true else {
            throw Failure("exec-only denial cleared Pod YAML")
        }
        try await denied("document-forbidden", .forward)
        guard editor.phase == "invalid", editor.yaml.isEmpty, w.sessions[0].isOnline,
            w.sessions[0].currentDocument?.stage == "rbac", w.sessions[0].currentDocument?.body.isEmpty == true
        else { throw Failure("forward preflight GET denial retained Pod YAML") }
        try await denied("document-unauthorized", .terminal)
        guard w.sessions[0].stage == "auth", w.sessions[0].state == "blocked",
            w.sessions[0].documents.isEmpty, w.sessions[0].pods.isEmpty, !w.sessions[0].active
        else { throw Failure("stream 401 retained Alpha session") }
        w.simulate(.normal)
        w.connect(alpha.id)
        try await wait("reconnect") { w.sessions[0].isOnline }
        guard w.openStream(alpha, pod, .forward) == nil, w.streams.isEmpty else {
            throw Failure("stale stream action after reauthentication")
        }
        w.alertText = nil
        print("PASS background stream 401, Pod GET vs exec-only 403, editor purge and instance isolation")
    }

    func checkForward(_ stream: PodStream) async throws {
        guard qaMode, stream.profile.demo, (1...65535).contains(stream.port),
            let url = URL(string: "http://127.0.0.1:\(stream.port)/")
        else { throw Failure("test port") }
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.timeoutIntervalForRequest = 3
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let (data, response) = try await session.data(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
            String(decoding: data, as: UTF8.self).contains("Macubernetes Lab")
        else { throw Failure("forward GET") }
    }

    func checkStreams() async throws -> (PodStream, PodStream, PodStream) {
        let w = workspace
        let priorSelection = w.selection
        let priorTab = w.sessions[0].selectedTab
        w.selection = w.sessions[0].id
        defer {
            w.sessions[0].selectedTab = priorTab
            w.selection = priorSelection
        }
        func mounted(_ stream: PodStream, inMainWindow: Bool) async throws {
            for _ in 0..<90 {
                if (stream.terminal.window === window) == inMainWindow { return }
                try await Task.sleep(for: .milliseconds(50))
            }
            throw Failure("Pod terminal did not follow its workspace tab")
        }
        func open(_ i: Int, kind: StreamKind, container: String? = nil) throws -> PodStream {
            let session = w.sessions[i]
            guard qaMode, session.profile.demo,
                let pod = session.pods.first(where: { $0.name.hasPrefix("api-gateway-") }),
                let stream = w.openStream(session, pod, kind, container: container)
            else { throw Failure("stream sample") }
            return stream
        }
        let tty = try open(0, kind: .terminal)
        guard tty.window == nil, w.current?.selectedTab == tty.tabID else {
            throw Failure("one-click Pod terminal did not select a workspace tab")
        }
        try await mounted(tty, inMainWindow: true)
        let proxy = try open(0, kind: .terminal, container: "proxy")
        defer { proxy.close() }
        let alpha = try open(0, kind: .forward)
        let beta = try open(1, kind: .forward)
        alpha.remote = "65536"
        guard !alpha.valid else { throw Failure("port range") }
        alpha.remote = "8080"
        alpha.start()
        beta.start()
        for _ in 0..<180 {
            if tty.testTail.contains("Macubernetes Lab") && proxy.testTail.contains("Macubernetes Lab")
                && alpha.phase == .running && beta.phase == .running
            {
                break
            }
            if [tty, alpha, beta].contains(where: { $0.phase == .ended }) { break }
            try await Task.sleep(for: .milliseconds(70))
        }
        guard tty.phase == .running, tty.container == "api-gateway", tty.shell == "/bin/bash",
            tty.testTail.contains("Lab shell startup"),
            proxy.phase == .running, proxy.shell == "/bin/ash",
            !tty.testTail.contains("MACUBERNETES_SHELL_READY"),
            !proxy.testTail.contains("MACUBERNETES_SHELL_READY"),
            alpha.phase == .running, beta.phase == .running, alpha.port != beta.port
        else {
            throw Failure("stream failed \(tty.message) / \(proxy.message) / \(alpha.message) / \(beta.message)")
        }
        tty.send(source: tty.terminal, data: Array("hello\r".utf8)[...])
        try await checkForward(alpha)
        try await checkForward(beta)
        for _ in 0..<70 {
            if tty.testTail.contains("Hello from Macubernetes Lab") { break }
            try await Task.sleep(for: .milliseconds(65))
        }
        guard tty.testTail.contains("Hello from Macubernetes Lab") else {
            throw Failure("shell input \(tty.message)")
        }
        guard proxy.window == nil, w.current?.selectedTab == proxy.tabID else {
            throw Failure("alternate Pod container did not select a workspace tab")
        }
        try await mounted(proxy, inMainWindow: true)
        try snapshot("pod-shell-ash")
        w.selection = w.sessions[1].id
        try await mounted(proxy, inMainWindow: false)
        guard w.current.map({ w.shellTabs(in: $0).isEmpty }) == true,
            tty.phase == .running, proxy.phase == .running
        else { throw Failure("Pod terminal crossed instances or stopped when hidden") }
        w.selection = w.sessions[0].id
        try await mounted(proxy, inMainWindow: true)
        w.cycleWorkspaceTab(-1)
        guard w.current?.selectedTab == tty.tabID else { throw Failure("cycle between Pod Shell tabs") }
        try await mounted(tty, inMainWindow: true)
        try snapshot("terminal")
        guard w.closeWorkspaceTabs([proxy.tabID], in: w.sessions[0].id),
            w.streams[proxy.id] == nil, proxy.phase == .ended, w.current?.selectedTab == tty.tabID
        else { throw Failure("closing a background Pod Shell tab stopped the current terminal") }
        let closeProbe = "{\"streamID\":\"\(proxy.id)\",\"columns\":92,\"rows\":26}"
        var closed = false
        for _ in 0..<30 {
            let reply = try await proxy.rpc.call("terminalResize", closeProbe, timeout: 2)
            let event = try JSONDecoder().decode(StreamEvent.self, from: Data(reply.utf8))
            if event.state == "error", event.stage == "session" {
                closed = true
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        guard closed else { throw Failure("Pod Shell still attached in engine after closing its tab") }
        try snapshot("forward", alpha.window?.contentView)
        print("PASS one-click Bash and proxy ash in workspace tabs, instance switches, cycling and stream cleanup")
        print("PASS SSH interactive terminal, dual independent loopback forwards and HTTP GET")
        return (tty, alpha, beta)
    }
}
