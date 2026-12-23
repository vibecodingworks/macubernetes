import AppKit

extension AppDelegate {
    /// Only the synthetic SSH-backed instance. Restores the original label after reading it back.
    func checkPodEditing() async throws {
        let store = workspace
        guard qaMode, !connectionCommand, store.sessions.count == 2, store.sessions.allSatisfy({ $0.profile.demo }),
            let rpc = store.rpc,
            let doc = store.sessions[0].documents.first(where: { $0.resource == "pods" && !$0.isLog }),
            doc.canEditYAML, doc.name == "api-gateway-91d23",
            let fileMenu = NSApp.mainMenu?.items.first(where: { $0.submenu?.title == "集群" })?.submenu,
            let saveItem = fileMenu.item(withTitle: "保存 YAML…"), saveItem.action == #selector(saveYAML),
            saveItem.keyEquivalent == "s", saveItem.keyEquivalentModifierMask == .command
        else { throw Failure("Pod editing unavailable") }
        let original = store.selection
        defer { store.selection = original }
        func wait(_ title: String, _ done: () -> Bool) async throws {
            for _ in 0..<180 {
                if done() { return }
                try await Task.sleep(for: .milliseconds(65))
            }
            throw Failure("Pod YAML " + title)
        }
        for restore in [false, true] {
            store.selection = "tunnel"
            let from = restore ? "team: console" : "team: platform"
            let to = restore ? "team: platform" : "team: console"
            guard let m = store.changeWindow(store.sessions[0], doc, .apply), let panel = m.window else {
                throw Failure("Pod edit command")
            }
            defer { panel.close() }
            try await wait("editor") { m.phase == "draft" && YAMLTextView.inWindow(panel) != nil }
            guard let editor = YAMLTextView.inWindow(panel), editor.isEditable,
                !m.canPreview, m.yaml.contains(from), m.yaml.contains("image:"),
                !m.yaml.contains("synthetic-value-canary"), !m.yaml.contains("env:")
            else {
                throw Failure("Pod writable projection")
            }
            if !restore {
                let sample = YAMLTextView()
                sample.isEditable = true
                sample.indentWidth = 4
                sample.string = "metadata:"
                sample.setSelectedRange(NSRange(location: 9, length: 0))
                sample.insertNewline(nil)
                guard sample.string.hasSuffix("\n    ") else { throw Failure("YAML indent preference") }
                sample.insertBacktab(nil)
                guard sample.string.hasSuffix("\n") else { throw Failure("YAML outdent") }
            }
            editor.insertText(to, replacementRange: (editor.string as NSString).range(of: from))
            guard m.yaml.contains(to), m.hasDraft, m.canPreview, store.needsQuitConfirmation,
                !m.windowShouldClose(panel)
            else { throw Failure("unsaved Pod changes") }
            if !restore {
                try await Task.sleep(for: .milliseconds(500))
                try snapshot("pod-edit", panel.contentView)
            }
            store.selection = "direct"
            prepareSave(in: panel)
            try await wait("dry run") { m.phase == "preview" && m.previewVisible }
            let unchanged = try await doc.read(m.profile, via: rpc)
            guard unchanged.text.contains(from), !m.canSubmit, m.preview?.after.contains(to) == true,
                m.preview?.after.contains("synthetic-value-canary") == false
            else { throw Failure("Pod dry run wrote or disclosed data") }
            if !restore {
                try await Task.sleep(for: .milliseconds(220))
                try snapshot("pod-save", panel.contentView)
            }
            m.confirmation = m.target
            m.submit()
            try await wait("save") { m.phase == "committed" }
            let updated = try await doc.read(m.profile, via: rpc)
            guard updated.text.contains(to), !m.hasDraft, !store.needsQuitConfirmation, !m.canSubmit,
                !updated.text.contains("synthetic-value-canary")
            else { throw Failure("Pod save readback") }
        }
        print("PASS SSH Pod native editor, indent, command-S preview, unsaved changes, pinned save and restore")
    }
}
