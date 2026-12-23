import AppKit

/// No cluster, login files, clipboard or kubectl. All shell statements here are zsh builtins.
@MainActor func checkContextShell() async throws {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent("Macubernetes-check-" + UUID().uuidString)
    try fm.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? fm.removeItem(at: dir) }
    let fixture = dir.appendingPathComponent("isolated-" + UUID().uuidString)
    try Data().write(to: fixture)
    let shell = ContextShell()
    defer { shell.stop() }
    var exits = 0
    shell.onExit = { exits += 1 }
    try shell.start(kubeconfig: fixture.path, id: UUID())
    guard let home = shell.temporaryHome,
        let permissions = try fm.attributesOfItem(atPath: home.path)[.posixPermissions] as? NSNumber,
        permissions.intValue == 0o700
    else { throw Failure("终端未使用私有临时目录") }

    func waitFor(_ text: String) async throws {
        for _ in 0..<150 {
            if shell.screenContains(text) { return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        throw Failure("本机终端自检未收到预期标记 " + text)
    }
    try await waitFor("macubernetes % ")
    let checks = [
        "$KUBECONFIG == */" + fixture.lastPathComponent, "-f $KUBECONFIG", "$HOME -ef $PWD", "$ZDOTDIR == $HOME",
        "-z $HISTFILE", "! -o rcs", "$KUBERNETES_MASTER == https://127.0.0.1:0",
        "-z $KUBERNETES_SERVICE_HOST", "-z $KUBERNETES_SERVICE_PORT", "-z $SSH_AUTH_SOCK",
    ]
    shell.sendInput("[[ " + checks.joined(separator: " && ") + " ]] && print -r -- MACU''ENVOK\r")
    try await waitFor("MACUENVOK")
    shell.sizeChanged(source: shell.view, newCols: 87, newRows: 23)
    try await Task.sleep(nanoseconds: 80_000_000)
    shell.sendInput("[[ $COLUMNS == 87 && $LINES == 23 ]] && print -r -- MACU''SIZEOK\r")
    try await waitFor("MACUSIZEOK")
    shell.sendInput("exit\r")
    for _ in 0..<150 {
        if exits > 0 { break }
        try await Task.sleep(nanoseconds: 20_000_000)
    }
    guard exits == 1, shell.temporaryHome == nil, !shell.screenContains("MACUENVOK") else {
        throw Failure("退出终端后未清除本次会话")
    }

    let other = ContextShell()
    defer { other.stop() }
    other.onExit = { exits += 1 }
    try other.start(kubeconfig: fixture.path, id: UUID())
    guard let second = other.temporaryHome, second != home else { throw Failure("终端临时目录复用") }
    // This fixture owns both directories in place of the engine. A PTY stop must
    // release its references without traversing or deleting the lease's files.
    let marker = second.appendingPathComponent("cache-entry")
    try Data().write(to: marker)
    other.stop()
    other.stop()
    guard exits == 1, other.temporaryHome == nil, fm.fileExists(atPath: home.path),
        fm.fileExists(atPath: marker.path), fm.fileExists(atPath: fixture.path)
    else {
        throw Failure("终端主动关闭未正确释放资源")
    }
}

extension AppDelegate {
    func checkInstanceTerminal() async throws {
        let w = workspace
        guard qaMode, w.sessions.count == 2, w.sessions.allSatisfy({ $0.profile.demo && $0.isOnline }) else {
            throw Failure("expected isolated lab for instance terminal")
        }
        try await checkContextShell()
        let original = w.selection
        defer { w.selection = original }
        w.selection = "tunnel"
        guard let session = w.current, let a = w.openTerminal(session) else { throw Failure("instance terminal") }
        defer { a.window?.close() }
        func wait(_ result: String, until condition: () -> Bool) async throws {
            for _ in 0..<240 {
                if condition() { return }
                try await Task.sleep(for: .milliseconds(50))
            }
            throw Failure("terminal " + result)
        }
        try await wait("prompt") { a.phase == .running && a.shell.screenContains("macubernetes % ") }
        guard let home = a.shell.temporaryHome, a.context == "tunnel-lab", a.namespace == "default" else {
            throw Failure("instance terminal context")
        }
        let config = home.deletingLastPathComponent().appendingPathComponent("kubeconfig")
        let data = try Data(contentsOf: config)
        guard let body = try JSONSerialization.jsonObject(with: data) as? [String: Any],
            body["current-context"] as? String == a.context, let list = body["clusters"] as? [[String: Any]],
            list.count == 1, let c = list[0]["cluster"] as? [String: Any], let server = c["server"] as? String,
            let api = URL(string: server), api.scheme == "https", api.host == "127.0.0.1",
            !String(decoding: data, as: UTF8.self).contains("synthetic-lab-token")
        else { throw Failure("instance terminal configuration") }
        w.selection = "direct"
        a.shell.sendInput("print -r -- MACU''PINNED\r")
        try await wait("pinning") { a.shell.screenContains("MACUPINNED") }
        guard a.context == "tunnel-lab", w.current?.id == "direct" else { throw Failure("terminal retargeted") }
        if ProcessInfo.processInfo.environment["KH_QA_KUBECTL"] == "1" {
            guard FileManager.default.isExecutableFile(atPath: "/usr/local/bin/kubectl") else {
                throw Failure("missing opt-in kubectl")
            }
            a.shell.sendInput("clear\r")
            try await wait("clear") { !a.shell.screenContains("MACUPINNED") }
            a.shell.sendInput("kubectl config current-context\r")
            try await wait("kubectl context") { a.shell.screenContains("tunnel-lab") }
            a.shell.sendInput("kubectl get pods -n default --request-timeout=8s | head -9\r")
            try await wait("kubectl get") { a.shell.screenContains("api-gateway-91d23") }
            try await Task.sleep(for: .milliseconds(330))
            guard let panel = a.window?.contentView else { throw Failure("instance terminal window") }
            try snapshot("context-terminal", panel, terminalBackground: a.shell.view.nativeBackgroundColor)
            print("PASS native kubectl over SSH in the instance terminal after switching sidebar")
        }
        // Exercise actual closeContext with a populated HOME while Beta is active.
        try await Task.detached(priority: .utility) {
            let cache = home.appendingPathComponent("lab-cache", isDirectory: true)
            try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: false)
            for i in 0..<512 {
                try Data().write(to: cache.appendingPathComponent(String(i)), options: .withoutOverwriting)
            }
        }.value
        let start = ProcessInfo.processInfo.systemUptime
        a.window?.close()
        let elapsed = (ProcessInfo.processInfo.systemUptime - start) * 1000
        guard a.phase == .ended, a.shell.temporaryHome == nil, w.current?.id == "direct",
            w.current?.isOnline == true
        else { throw Failure("closing cached terminal affected active session") }
        try await wait("cleanup") {
            !FileManager.default.fileExists(atPath: home.deletingLastPathComponent().path)
        }
        guard w.terminals.isEmpty else { throw Failure("terminal retained") }
        print("SAMPLE terminal window close ms", elapsed, "with 512 cache files, full lease cleanup verified")
        print("PASS local shell, resize, context isolation and terminal cleanup")
    }
}
