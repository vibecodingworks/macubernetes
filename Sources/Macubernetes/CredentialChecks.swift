import AppKit

extension AppDelegate {
    func checkCredentialRotation(_ root: URL, _ draft: Profile, _ source: Data) async throws {
        let w = workspace
        guard qaMode, !connectionCommand, SelfCheckPaths.sandbox == root, w.sessions.count == 2,
            w.sessions.allSatisfy({ $0.profile.demo && $0.isOnline }),
            draft.ssh, draft.sshConfig == w.sessions[0].profile.sshConfig, draft.host == "kh-lab",
            let rpc = w.rpc, var lab = try JSONSerialization.jsonObject(with: source) as? [String: Any]
        else { throw Failure("isolated rotation fixture") }
        func wait(_ title: String, _ done: () -> Bool) async throws {
            for _ in 0..<240 {
                if done() { return }
                try await Task.sleep(for: .milliseconds(50))
            }
            throw Failure("credential rotation " + title)
        }
        let beta = w.sessions[1].connectionEpoch
        let token = root.appendingPathComponent("lab-credential")
        try Data("synthetic-lab-token".utf8).write(to: token, options: .atomic)
        defer { try? FileManager.default.removeItem(at: token) }
        lab["users"] = [["name": "lab-user", "user": ["tokenFile": token.path]]]
        let text = String(decoding: try JSONSerialization.data(withJSONObject: lab), as: UTF8.self)
        try await w.saveDraft(draft, contents: text)
        try await wait("first watch") { w.current?.id == draft.id && w.current?.isOnline == true }
        guard let i = w.index, let pod = w.current?.pods.first, pod.name == "api-gateway-91d23" else {
            throw Failure("rotation Pod")
        }
        w.sessions[i].open(pod, logs: false)
        try await wait("YAML") { w.current?.currentDocument?.canEditYAML == true }
        guard let original = w.current, let doc = original.currentDocument,
            let editor = w.changeWindow(original, doc, .apply), editor.window == nil
        else { throw Failure("rotation inline editor") }
        defer { editor.closeNow() }
        try await wait("editor") { editor.phase == "draft" }
        editor.yaml = editor.yaml.replacingOccurrences(of: "team: platform", with: "team: rotated")
        guard editor.hasDraft, editor.canPreview else { throw Failure("rotation draft") }
        // Obtain a real engine receipt without driving the UI's one-step save.
        // The actual editor must keep its unsaved text during this read-only test.
        let input = try await original.profile.scopedPayload([
            "resource": doc.resource, "namespace": doc.namespace, "name": doc.name, "uid": doc.uid,
            "action": "apply", "resourceVersion": editor.version,
            "fullDocument": true, "yaml": editor.yaml,
        ])
        let raw = try await rpc.call("previewMutation", input, timeout: 8)
        let preview = try JSONDecoder().decode(ChangeReply.self, from: Data(raw.utf8))
        guard preview.state == "preview", !preview.token.isEmpty, editor.phase == "draft", editor.hasDraft
        else { throw Failure("rotation fixture preview") }
        let commit = try await original.profile.scopedPayload([
            "resource": doc.resource, "namespace": doc.namespace, "name": doc.name, "uid": doc.uid,
            "action": "apply", "resourceVersion": preview.resourceVersion,
            "token": preview.token, "confirmation": editor.target, "fullDocument": true,
        ])
        try Data("synthetic-lab-rotated".utf8).write(to: token, options: .atomic)
        try await wait("replacement watch") {
            w.current?.isOnline == true && w.current?.accessEpoch != original.accessEpoch
        }
        guard let current = w.current, current.profile == original.profile,
            current.generation == original.generation, current.connectionEpoch != original.connectionEpoch,
            current.documents.isEmpty, !current.pods.isEmpty, editor.phase == "invalid",
            editor.preview == nil, !editor.canSubmit, editor.yaml.isEmpty,
            w.sessions[1].isOnline, w.sessions[1].connectionEpoch == beta
        else { throw Failure("credential rotation retained protected state or broke Beta") }
        // A previously issued receipt must fail in the engine after credential rotation.
        let result = try await rpc.call("commitMutation", commit, timeout: 8)
        let reply = try JSONDecoder().decode(ChangeReply.self, from: Data(result.utf8))
        let readback = try await doc.read(current.profile, via: rpc)
        guard reply.state == "error", ["session", "stale"].contains(reply.stage),
            readback.error.isEmpty, readback.text.contains("team: platform")
        else { throw Failure("old preview survived valid credential rotation") }
        try snapshot("credential-rotation", window.contentView)
        await w.remove(current.profile)
        guard w.sessions.count == 2 else { throw Failure("rotation cleanup") }
        print(
            "PASS external token rotation, new Watch, purged snapshots, rejected old commit, unchanged Pod and Beta"
        )
    }
}
