import AppKit

extension AppDelegate {
    func checkChanges() async throws {
        let w = workspace
        guard qaMode, w.sessions.count == 2, w.sessions.allSatisfy({ $0.profile.demo }),
            let client = w.rpc,
            let doc = w.sessions[0].documents.first(where: { $0.resource == "deployments" }),
            doc.name == "api-gateway", doc.namespace == "default"
        else { throw Failure("isolated mutation lab") }
        let p = w.sessions[0].profile
        w.sessions[0].route = .helm
        let helm = try await ExtraListing.read(client, profile: p, namespace: "default", helm: true)
        guard helm.history["default/demo"]?.count == 2 else { throw Failure("helm \(helm.stage)") }
        try await Task.sleep(for: .milliseconds(350))
        try snapshot("helm")
        w.sessions[0].route = .secrets
        let metadata = try await ExtraListing.read(
            client, profile: p, namespace: "default", helm: false)
        guard let synthetic = metadata.latest.first(where: { $0.name == "demo-settings" && !$0.helm })
        else {
            throw Failure("secret metadata")
        }
        let reveal = try await ExplicitReveal.request(synthetic, client: client, profile: p)
        guard reveal.error.isEmpty, reveal.values?.isEmpty == false else {
            throw Failure("synthetic reveal")
        }
        try await Task.sleep(for: .milliseconds(200))
        try snapshot("metadata")
        w.sessions[0].route = .pods
        print("PASS Helm release history, metadata and explicit fixture-only reveal")
        guard DiffLine.compute("é", "e\u{301}").count == 2 else { throw Failure("unicode diff") }
        let diff = DiffLine.compute("a\nb\nc", "a\nx\nc")
        guard diff.map(\.sign) == [" ", "−", "+", " "] else { throw Failure("diff") }
        func wait(_ m: ChangeWindow, _ expected: String) async throws {
            for _ in 0..<180 {
                if m.phase == expected && (expected != "preview" || m.previewVisible) { return }
                if m.terminal { break }
                try await Task.sleep(for: .milliseconds(70))
            }
            throw Failure("expected \(expected), received \(m.phase), \(m.info)")
        }
        func open(_ action: ChangeAction) throws -> ChangeWindow {
            guard let m = w.changeWindow(w.sessions[0], doc, action), m.profile.demo,
                m.profile.id == "tunnel", m.action == action
            else {
                throw Failure("target mismatch")
            }
            return m
        }
        let first = try open(.scale)
        guard w.changeWindow(w.sessions[0], doc, .delete) == nil, w.alertText != nil else {
            throw Failure("competing actions")
        }
        w.alertText = nil
        first.replicas = "4"
        first.prepare()
        try await wait(first, "preview")
        guard !first.canSubmit, first.preview?.after.contains("replicas: 4") == true else {
            throw Failure("scale")
        }
        for _ in 0..<40 {
            if first.previewVisible { break }
            try await Task.sleep(for: .milliseconds(60))
        }
        first.confirmation = first.target
        guard first.canSubmit else { throw Failure("confirmation") }
        try await Task.sleep(for: .milliseconds(300))
        try snapshot("change", first.window?.contentView)
        w.selection = "direct"
        w.simulate(.unknown)
        try await Task.sleep(for: .milliseconds(160))
        guard !w.needsQuitConfirmation else { throw Failure("draft blocked quit") }
        first.submit()
        first.submit()
        guard applicationShouldTerminate(NSApp) == .terminateCancel else {
            throw Failure("quit during workload submission")
        }
        try await wait(first, "ambiguous")
        guard !first.canSubmit, w.needsQuitConfirmation else { throw Failure("unsafe replay or quit") }
        try await Task.sleep(for: .milliseconds(180))
        try snapshot("unknown", first.window?.contentView)
        guard let height = first.window?.contentView?.bounds.height, height <= 640 else {
            throw Failure("unexpected resize")
        }
        w.simulate(.normal)
        first.check()
        try await wait(first, "verified")
        guard !w.needsQuitConfirmation else { throw Failure("workload verification blocked quit") }
        first.window?.close()
        let other = try await doc.read(w.sessions[1].profile, via: client)
        guard !other.error.isEmpty else { throw Failure("UID separation") }
        w.selection = "tunnel"
        let apply = try open(.apply)
        try await wait(apply, "draft")
        guard apply.yaml.contains("replicas: 4") else { throw Failure("scale readback") }
        try await Task.sleep(for: .milliseconds(500))
        guard let editorWindow = apply.window, let editor = YAMLTextView.inWindow(editorWindow), editor.isEditable
        else { throw Failure("workload YAML editor") }
        try snapshot("yaml-edit", editorWindow.contentView)
        let invalid = try await YAMLDiagnostic.check("kind: Pod\nkind: Service\n", via: client)
        let valid = try await YAMLDiagnostic.check(apply.yaml, via: client)
        guard invalid.line > 0, !invalid.message.isEmpty, valid.message.isEmpty else {
            throw Failure("local syntax feedback")
        }
        print("PASS local YAML lint and duplicate key feedback")
        apply.yaml = apply.yaml.replacingOccurrences(of: "replicas: 4", with: "replicas: 2")
        apply.prepare()
        try await wait(apply, "preview")
        w.sessions[0].route = .deployments
        w.sessions[0].catalog[.deployments, default: CatalogListing()].search = "api-gateway"
        let oldRevision = w.sessions[0].catalog[.deployments]?.revision
        apply.confirmation = apply.target
        apply.submit()
        try await wait(apply, "committed")
        apply.window?.close()
        for _ in 0..<40 {
            if w.sessions[0].catalog[.deployments]?.filtered.count == 1 { break }
            try await Task.sleep(for: .milliseconds(80))
        }
        guard let listing = w.sessions[0].catalog[.deployments], listing.revision != oldRevision,
            listing.search == "api-gateway",
            listing.filtered.count == 1
        else { throw Failure("catalog reload preserving filter") }
        w.sessions[0].catalog[.deployments]?.search = ""
        w.sessions[0].route = .pods
        let restart = try open(.restart)
        restart.prepare()
        try await wait(restart, "preview")
        restart.confirmation = restart.target
        w.simulate(.conflict)
        try await Task.sleep(for: .milliseconds(180))
        restart.submit()
        try await wait(restart, "error")
        guard !restart.canSubmit else { throw Failure("conflict") }
        restart.window?.close()
        w.simulate(.normal)
        try await Task.sleep(for: .milliseconds(180))
        let delete = try open(.delete)
        delete.prepare()
        try await wait(delete, "preview")
        delete.confirmation = delete.target
        guard !delete.canSubmit else { throw Failure("missing deletion guard") }
        delete.deletionAcknowledged = true
        guard delete.canSubmit else { throw Failure("double check") }
        var cleared = w.sessions[0]
        cleared.clearSensitiveSnapshots()
        delete.validate([cleared])
        guard delete.preview == nil, !delete.canSubmit, delete.initial.isEmpty else {
            throw Failure("purge mutation previews")
        }
        delete.window?.close()
        guard w.changes.isEmpty else { throw Failure("change window cleanup") }
        print(
            "PASS scale, diff, lost response, explicit readback, no replay, cross-instance UID, apply, 409 and protected deletion UI"
        )
    }
}
