import AppKit

extension AppDelegate {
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
        func open(_ i: Int, kind: StreamKind) throws -> PodStream {
            let session = w.sessions[i]
            guard qaMode, session.profile.demo,
                let pod = session.pods.first(where: { $0.name.hasPrefix("api-gateway-") }),
                let stream = w.openStream(session, pod, kind)
            else { throw Failure("stream sample") }
            return stream
        }
        let tty = try open(0, kind: .terminal)
        let alpha = try open(0, kind: .forward)
        let beta = try open(1, kind: .forward)
        if tty.pod.containers?.contains("proxy") == true { tty.container = "proxy" }
        alpha.remote = "65536"
        guard !alpha.valid else { throw Failure("port range") }
        alpha.remote = "8080"
        tty.start()
        alpha.start()
        beta.start()
        for _ in 0..<180 {
            if tty.testTail.contains("Macubernetes Lab") && alpha.phase == .running && beta.phase == .running {
                break
            }
            if [tty, alpha, beta].contains(where: { $0.phase == .ended }) { break }
            try await Task.sleep(for: .milliseconds(70))
        }
        guard tty.phase == .running, alpha.phase == .running, beta.phase == .running, alpha.port != beta.port else {
            throw Failure("stream failed \(tty.message) / \(alpha.message) / \(beta.message)")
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
        try snapshot("forward", alpha.window?.contentView)
        print("PASS SSH interactive terminal, dual independent loopback forwards and HTTP GET")
        return (tty, alpha, beta)
    }
}
