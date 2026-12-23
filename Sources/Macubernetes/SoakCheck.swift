import AppKit
import Darwin

extension AppDelegate {
    /// Finite, opt-in endurance test in this process. Only the two disposable lab connections are allowed.
    func endurance() async throws {
        let env = ProcessInfo.processInfo.environment
        let idle = min(1800, max(0, Int(env["KH_QA_IDLE_SECONDS"] ?? "") ?? 0))
        let mixed = min(28800, max(0, Int(env["KH_QA_MIXED_SECONDS"] ?? "") ?? 0))
        guard qaMode, idle > 0 || mixed > 0 else { return }
        let w = workspace
        guard let pid = w.pid, let rpc = w.rpc else { throw Failure("missing engine") }
        func verify() throws {
            guard w.pid == pid, w.rpc === rpc, w.sessions.count == 2,
                w.sessions.allSatisfy({
                    $0.profile.demo && $0.isOnline && !$0.pods.isEmpty
                        && ["tunnel", "direct"].contains($0.id)
                })
            else { throw Failure("lab process changed or watch offline") }
        }
        func now() -> Double { ProcessInfo.processInfo.systemUptime }
        try verify()
        for active in [false, true] {
            let seconds = active ? mixed : idle
            if seconds == 0 { continue }
            let original = w.sessions.map(\.updated)
            let start = now()
            var loops = 0
            var delays = [Double]()
            let label = active ? "mixed" : "idle"
            print("BEGIN", label, seconds, "s")
            fflush(stdout)
            while now() - start < Double(seconds) {
                try verify()
                if active {
                    let index = loops % 2
                    let id = w.sessions[index].id
                    let timestamp = now()
                    w.selection = id
                    w.sessions[index].route = .pods
                    window.contentView?.layoutSubtreeIfNeeded()
                    window.displayIfNeeded()
                    await Task.yield()
                    delays.append((now() - timestamp) * 1000)
                    w.sessions[index].search = "api-gateway"
                    guard let pod = w.sessions[index].filtered.first else {
                        throw Failure("filter during endurance")
                    }
                    w.sessions[index].search = ""
                    w.sessions[index].open(pod, logs: true)
                    guard
                        let j = w.sessions[index].documents.firstIndex(where: {
                            $0.id == w.sessions[index].selectedTab
                        })
                    else {
                        throw Failure("log during endurance")
                    }
                    w.sessions[index].documents[j].request()
                    for _ in 0..<80 {
                        if !w.sessions[index].documents[j].requestPending { break }
                        try await Task.sleep(for: .milliseconds(100))
                    }
                    let read = w.sessions[index].documents[j]
                    guard read.error.isEmpty, !read.requestPending, !read.body.isEmpty else {
                        throw Failure("log unavailable during endurance")
                    }
                    w.sessions[index].closeTab(read.id)
                    let page = try await CatalogResponse.fetch(
                        rpc, profile: w.sessions[index].profile, resource: "deployments", namespace: "default")
                    guard page.error.isEmpty, page.snapshot != nil else {
                        throw Failure("catalog during endurance")
                    }
                    if loops % 10 == 0 {
                        try await checkInstanceTerminal()
                        let streams = try await checkStreams()
                        for stream in [streams.0, streams.1, streams.2] { stream.window?.close() }
                        guard w.streams.isEmpty else { throw Failure("stream cleanup during endurance") }
                    }
                }
                loops += 1
                if loops == 1 || loops % 10 == 0 {
                    print(
                        "SAMPLE", label, "elapsed", Int(now() - start), "s cycles", loops, "max layout ms",
                        Int(delays.max() ?? 0))
                    fflush(stdout)
                }
                let remaining = Double(seconds) - (now() - start)
                if remaining > 0 { try await Task.sleep(for: .seconds(min(active ? 12 : 30, remaining))) }
            }
            try verify()
            guard seconds < 20 || zip(w.sessions.map(\.updated), original).allSatisfy({ $0.0 != $0.1 }) else {
                throw Failure("watches stopped during endurance")
            }
            print(
                "PASS endurance", label, Int(now() - start), "s cycles", loops, "max layout ms",
                Int(delays.max() ?? 0))
            fflush(stdout)
        }
    }
}
