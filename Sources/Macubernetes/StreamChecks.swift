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
            guard let stream = w.openStream(alpha, pod, kind) else { throw Failure("stream permission window") }
            defer { stream.window?.close() }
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
        defer { editor.window?.close() }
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
        print("PASS background stream 401, Pod GET vs exec-only 403, editor purge and old window isolation")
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
        func open(_ i: Int, kind: StreamKind, container: String? = nil) throws -> PodStream {
            let session = w.sessions[i]
            guard qaMode, session.profile.demo,
                let pod = session.pods.first(where: { $0.name.hasPrefix("api-gateway-") }),
                let stream = w.openStream(session, pod, kind, container: container)
            else { throw Failure("stream sample") }
            return stream
        }
        let tty = try open(0, kind: .terminal)
        let proxy = try open(0, kind: .terminal, container: "proxy")
        defer { proxy.window?.close() }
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
        try await Task.sleep(for: .milliseconds(240))
        try snapshot("terminal", tty.window?.contentView, terminalBackground: tty.terminal.nativeBackgroundColor)
        try snapshot(
            "pod-shell-ash", proxy.window?.contentView, terminalBackground: proxy.terminal.nativeBackgroundColor)
        try snapshot("forward", alpha.window?.contentView)
        print("PASS one-click default Bash and selected proxy with Bash/sh to ash fallback")
        print("PASS SSH interactive terminal, dual independent loopback forwards and HTTP GET")
        return (tty, alpha, beta)
    }
}
