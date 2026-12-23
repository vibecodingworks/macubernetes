import AppKit
import Transport

// Explicit commands only. --self-check and lab runs never use saved credentials.
let connectionCommand = ["--check-connection", "--check-kubeconfig", "--import-kubeconfig"].contains(
    CommandLine.arguments.dropFirst().first ?? "")

extension AppDelegate {
    func runConnectionCommand() async {
        var result: Int32 = 1
        do {
            let args = Array(CommandLine.arguments.dropFirst())
            guard args.count >= 2, !qaMode, !args.contains("--preview-only"), !args[1].isEmpty else {
                throw Failure("invalid-arguments")
            }
            let w = workspace
            w.start()
            guard w.alertText == nil else { throw Failure("connection-store") }
            try await waitForConnection("engine", seconds: 15) { w.rpc != nil }
            guard let rpc = w.rpc else { throw Failure("engine") }
            let profile: Profile
            if args[0] == "--check-connection" {
                let matches = w.sessions.filter { $0.profile.name == args[1] && !$0.profile.demo }
                guard matches.count == 1, let p = matches.first?.profile, p.managedID != nil,
                    args.count == 2 || args.count == 3 && args[2] == "--sample"
                else {
                    throw Failure("expected-one-managed-connection")
                }
                profile = p
                w.selection = p.id
                w.connect(p.id)
            } else {
                // Path, display name, context, then optional SSH host and remote target.
                guard [4, 6].contains(args.count), args[1].hasPrefix("/"), !args[2].isEmpty, !args[3].isEmpty,
                    !w.sessions.contains(where: { $0.profile.name == args[2] })
                else {
                    throw Failure("invalid-or-duplicate-connection")
                }
                let file = URL(fileURLWithPath: args[1])
                let source = try await Profile.importFile(file)
                var draft = Profile(name: args[2], file: "managed://draft", context: args[3])
                draft.baseDir = file.deletingLastPathComponent().path
                if args.count == 6 {
                    draft.ssh = true
                    draft.host = args[4]
                    draft.target = args[5]
                }
                let request = try draft.requestPayload(contents: source)
                let raw = try await rpc.call("inspect", request, timeout: 8)
                let contexts = try JSONDecoder().decode([ClusterInfo].self, from: Data(raw.utf8))
                guard let selected = contexts.first(where: { $0.name == draft.context }), selected.exec.isEmpty,
                    !selected.server.isEmpty
                else { throw Failure("missing-context-or-external-auth") }
                draft.namespace = selected.namespace
                let test = try await rpc.call("test", try draft.requestPayload(contents: source), timeout: 26)
                let verdict = try JSONDecoder().decode(Event.self, from: Data(test.utf8))
                guard verdict.state == "online" else { throw Failure("preflight-" + verdict.stage) }
                try await w.saveDraft(draft, contents: source)
                guard let saved = w.current?.profile, saved.id == draft.id, let id = saved.managedID,
                    try await ConfigVault.shared.read(id).utf8.elementsEqual(source.utf8)
                else {
                    throw Failure("encrypted-roundtrip")
                }
                profile = saved
                print(benchMode ? "PASS temporary encrypted copy" : "PASS saved encrypted copy")
            }
            try await waitForConnection("subscription", seconds: 35) {
                w.current?.isOnline == true || w.current?.state == "blocked"
            }
            guard let session = w.current, session.profile == profile, session.isOnline else {
                throw Failure("subscription-" + (w.current?.stage ?? "missing"))
            }
            print("PASS", profile.ssh ? "managed-ssh" : "direct", "online pods", session.pods.count)
            if args[0] == "--check-kubeconfig" || (args[0] == "--check-connection" && args.count == 3) {
                try await sampleReadOnly(session, rpc)
            }
            w.pause(profile.id)
            result = 0
        } catch let error as Failure {
            print("FAIL", error.errorDescription ?? "connection")
        } catch {
            print("FAIL", String(describing: type(of: error)))
        }
        workspace.shutdown()
        try? await Task.sleep(for: .milliseconds(800))
        fflush(stdout)
        exit(result)
    }
    private func waitForConnection(_ step: String, seconds: Int, test: () -> Bool) async throws {
        for _ in 0..<(seconds * 10) {
            if test() { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw Failure(step + "-timeout")
    }

    // No raw response, path, log line, config, user or object name is printed.
    private func sampleReadOnly(_ session: Session, _ rpc: EngineRPC) async throws {
        let profile = session.profile
        guard
            let pod = session.pods.first(where: {
                $0.phase == "Running" && !$0.namespace.hasPrefix("kube-") && $0.containers?.first != nil
            }), let container = pod.containers?.first
        else { throw Failure("running-pod") }
        let yaml = ResourceDocument(
            resource: "pods", namespace: pod.namespace, name: pod.name, uid: pod.uid, isLog: false)
        let doc = try await yaml.read(profile, via: rpc)
        guard doc.error.isEmpty, !doc.text.isEmpty, doc.text.contains("kind: Pod") else {
            throw Failure("pod-document")
        }
        print("PASS Pod YAML")
        let log = ResourceDocument(
            resource: "pods", namespace: pod.namespace, name: pod.name, uid: pod.uid, isLog: true,
            container: container, tail: 10)
        let lines = try await log.read(profile, via: rpc)
        guard lines.error.isEmpty else { throw Failure("pod-logs-" + lines.stage) }
        print("PASS logs lines", lines.text.split(separator: "\n").count)
        var live = log
        live.automatic = true
        let stream = try await live.stream(profile, via: rpc)
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                for try await raw in stream {
                    let frame = try await DocumentReply.decodeLog(raw)
                    guard frame.error.isEmpty else { throw Failure("log-stream-" + frame.stage) }
                    if !frame.text.isEmpty || lines.text.isEmpty { return }
                }
                throw Failure("log-stream-ended")
            }
            group.addTask {
                try await Task.sleep(for: .seconds(15))
                throw Failure("log-stream-timeout")
            }
            defer { group.cancelAll() }
            try await group.next()
        }
        print("PASS live log stream")
        let data = try await profile.runtimePayload()
        let edit: [String: Any] = [
            "profile": try JSONSerialization.jsonObject(with: Data(data.utf8)),
            "resource": "pods", "name": pod.name, "namespace": pod.namespace, "uid": pod.uid, "action": "apply",
        ]
        let body = String(decoding: try JSONSerialization.data(withJSONObject: edit), as: UTF8.self)
        let raw = try await rpc.call("editDocument", body, timeout: 14)
        let editable = try JSONDecoder().decode(ChangeReply.self, from: Data(raw.utf8))
        guard editable.state == "loaded", !editable.before.isEmpty, !editable.resourceVersion.isEmpty else {
            throw Failure("editable-get-" + editable.stage)
        }
        print("PASS Pod editable fields via GET only")
        let deployments = try await CatalogResponse.fetch(
            rpc, profile: profile, resource: "deployments", namespace: pod.namespace)
        guard deployments.snapshot != nil, deployments.error.isEmpty else {
            throw Failure("deployments-" + deployments.stage)
        }
        print("PASS namespace deployments")
        guard let terminal = workspace.openTerminal(session) else { throw Failure("terminal") }
        defer { terminal.window?.close() }
        try await waitForConnection("terminal", seconds: 12) {
            terminal.phase == .running && terminal.shell.screenContains("macubernetes % ")
        }
        guard terminal.context == profile.context else { throw Failure("terminal-binding") }
        terminal.shell.sendInput(
            "kubectl get --raw=/version --request-timeout=8s >/dev/null 2>&1 && print -r -- MACU''CHECKOK\r")
        try await waitForConnection("terminal-kubectl", seconds: 12) {
            terminal.shell.screenContains("MACUCHECKOK")
        }
        print("PASS instance terminal kubectl GET version")
        guard workspace.current?.isOnline == true, workspace.current?.profile == profile else {
            throw Failure("session-changed")
        }
    }
}
