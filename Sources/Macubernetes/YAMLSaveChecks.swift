import AppKit
import ScreenCaptureKit

extension AppDelegate {
    // AppKit draws the material and button titles of modern alerts in a
    // separate compositing window. cacheDisplay alone misses those layers.
    private func snapshotDraftWarning(_ alert: NSAlert) async throws {
        guard qaMode, !connectionCommand, workspace.sessions.allSatisfy({ $0.profile.demo }),
            let folder = ProcessInfo.processInfo.environment["KH_TEST_IMAGES"]
        else { return }
        alert.layout()
        let panel = alert.window
        panel.center()
        panel.orderBack(nil)
        defer { panel.orderOut(nil) }
        try await Task.sleep(for: .milliseconds(350))
        let own = try await SCShareableContent.currentProcess.windows.filter {
            $0.owningApplication?.processID == getpid()
        }
        guard let source = own.first(where: { $0.windowID == CGWindowID(panel.windowNumber) }) else {
            throw Failure("missing Lab alert")
        }
        let visible = own.filter {
            $0.isOnScreen && $0.frame.contains(source.frame)
                && abs($0.frame.midX - source.frame.midX) < 1 && abs($0.frame.midY - source.frame.midY) < 1
                && $0.frame.width - source.frame.width <= 200 && $0.frame.height - source.frame.height <= 200
        }
        guard let window = source.isOnScreen ? source : (visible.count == 1 ? visible.first : nil) else {
            throw Failure("missing composited Lab alert")
        }
        let config = SCStreamConfiguration()
        config.width = Int(window.frame.width * 2)
        config.height = Int(window.frame.height * 2)
        config.ignoreShadowsSingleWindow = true
        config.showsCursor = false
        let image = try await SCScreenshotManager.captureImage(
            contentFilter: SCContentFilter(desktopIndependentWindow: window), configuration: config)
        guard let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
            throw Failure("alert PNG")
        }
        try png.write(to: URL(fileURLWithPath: folder).appendingPathComponent("reconnect-draft.png"))
    }

    /// Only the synthetic SSH-backed instance. Restores the original label after reading it back.
    func checkPodEditing() async throws {
        let store = workspace
        guard qaMode, !connectionCommand, store.sessions.count == 2, store.sessions.allSatisfy({ $0.profile.demo }),
            let rpc = store.rpc,
            let doc = store.sessions[0].documents.first(where: { $0.resource == "pods" && !$0.isLog }),
            doc.canEditYAML, doc.name == "api-gateway-91d23",
            let fileMenu = NSApp.mainMenu?.items.first(where: { $0.submenu?.title == "集群" })?.submenu,
            let saveItem = fileMenu.item(withTitle: "保存"), saveItem.action == #selector(saveYAML),
            saveItem.keyEquivalent == "s", saveItem.keyEquivalentModifierMask == .command
        else { throw Failure("Pod editing unavailable") }
        let original = store.selection
        defer {
            if store.demo != .normal { store.simulate(.normal) }
            store.selection = original
        }
        func wait(_ title: String, _ done: () -> Bool) async throws {
            for _ in 0..<180 {
                if done() { return }
                try await Task.sleep(for: .milliseconds(65))
            }
            throw Failure("Pod YAML " + title)
        }
        let podCanary = "synthetic-value-canary"
        func hasFullPod(_ yaml: String) -> Bool {
            yaml.contains("kind: Pod") && yaml.contains("image:") && yaml.contains("env:")
                && yaml.contains("LAB_MARKER") && yaml.contains(podCanary)
        }
        for restore in [false, true] {
            store.selection = "tunnel"
            store.sessions[0].selectedTab = doc.id
            let from = restore ? "team: console" : "team: platform"
            let to = restore ? "team: platform" : "team: console"
            let panel = window!
            let windows = Set(NSApp.windows.filter(\.isVisible).map(\.windowNumber))
            let tabs = store.sessions[0].documents.map(\.id)
            guard let m = store.changeWindow(store.sessions[0], doc, .apply), m.window == nil,
                m.inlineDocumentID == doc.id
            else { throw Failure("Pod inline edit command") }
            defer { m.closeNow() }
            // The previously selected tab can still have an editable native
            // view during SwiftUI's update. Wait for this Pod's actual text.
            try await wait("editor") {
                guard m.phase == "draft", store.current?.currentDocument?.id == doc.id,
                    let editor = YAMLTextView.inWindow(panel), editor.isEditable, editor.change != nil
                else { return false }
                return editor.string.utf8.elementsEqual(m.yaml.utf8) && editor.string.contains(from)
            }
            guard let editor = YAMLTextView.inWindow(panel), editor.isEditable, editor.window === window,
                store.current?.currentDocument?.id == doc.id,
                store.sessions[0].documents.map(\.id) == tabs,
                Set(NSApp.windows.filter(\.isVisible).map(\.windowNumber)) == windows,
                !m.canPreview, m.yaml.contains(from), hasFullPod(m.yaml)
            else { throw Failure("Pod editor omitted fields from full YAML") }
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
            let range = (editor.string as NSString).range(of: from)
            guard range.location != NSNotFound else { throw Failure("Pod label missing in native editor") }
            editor.insertText(to, replacementRange: range)
            guard m.yaml.contains(to), m.hasDraft, m.canPreview else {
                throw Failure("native Pod edit failed to reach the draft")
            }
            guard m.yaml.contains(to), m.hasDraft, m.canPreview, store.needsQuitConfirmation,
                !m.mayClose(), !store.closeDocumentTabs(sessionID: "tunnel", ids: Set(tabs)),
                store.sessions[0].documents.map(\.id) == tabs
            else { throw Failure("unsaved Pod changes or partial tab close") }
            if !restore {
                try await Task.sleep(for: .milliseconds(500))
                try snapshot("pod-edit", panel.contentView)
                store.selection = "direct"
                let generation = store.sessions[0].generation
                let engine = store.pid
                guard
                    let alert = store.connectionWarning("重新连接", affecting: { $0.id == "tunnel" }),
                    alert.buttons.count == 2, alert.buttons.first?.keyEquivalent == "\r",
                    alert.buttons.last?.hasDestructiveAction == true,
                    alert.informativeText.contains("Lab Alpha"), !alert.informativeText.contains("Lab Beta"),
                    store.connectionWarning("重新连接", affecting: { $0.id == "direct" }) == nil
                else { throw Failure("draft warning target and default action") }
                try await snapshotDraftWarning(alert)
                store.requestConnection("tunnel")
                store.pause("tunnel")
                store.supervise()
                store.toggleLab()
                store.startLab()
                store.simulate(.down)
                guard store.pid == engine, store.labEnabled, store.demo == .normal, store.sessions.count == 2,
                    store.sessions[0].generation == generation, store.sessions[0].isOnline,
                    m.hasDraft, m.canPreview, m.yaml.contains(to), store.needsQuitConfirmation
                else { throw Failure("manual connection action lost a draft") }
                print("PASS scoped guards for reconnect, pause, engine restart, Lab reset and fault simulation")
            }
            store.selection = "direct"
            prepareSave(in: panel)
            guard m.phase == "draft", m.hasDraft else { throw Failure("Beta shortcut touched the Alpha draft") }
            store.selection = "tunnel"
            let unchanged = try await doc.read(m.profile, via: rpc)
            guard unchanged.text.contains(from), hasFullPod(unchanged.text), !m.canSubmit,
                m.preview == nil
            else { throw Failure("Pod draft changed the server before saving") }
            if restore {
                // Dry-run still succeeds. Only the response to the actual restoration is lost.
                store.simulate(.unknown)
                try await Task.sleep(for: .milliseconds(180))
            }
            guard let log = store.sessions[0].documents.first(where: { $0.isLog && $0.uid == doc.uid }) else {
                throw Failure("Pod log tab missing")
            }
            prepareSave(in: panel)
            guard m.busy, m.phase != "preview", !m.previewVisible, !m.canSubmit else {
                throw Failure("Pod save did not start a direct transaction")
            }
            prepareSave(in: panel)  // Repeated shortcut must not dispatch a second write.
            try await wait("single save") { m.phase == (restore ? "ambiguous" : "committed") }
            guard !m.previewVisible, !m.canSubmit, !m.info.contains(podCanary),
                m.preview?.before.contains(podCanary) != true, m.preview?.after.contains(podCanary) != true
            else { throw Failure("Pod save required confirmation or exposed protected values") }
            if !restore {
                try await wait("return to the YAML editor") {
                    YAMLTextView.inWindow(panel)?.isEditable == true
                        && YAMLTextView.inWindow(panel)?.string.contains(to) == true
                }
                try snapshot("pod-save", panel.contentView)
            }
            guard let i = store.sessions[0].documents.firstIndex(where: { $0.id == doc.id }) else {
                throw Failure("Pod tab lost after save")
            }
            if restore {
                try store.simulateForCheck("replaced-before-stream")
                try await Task.sleep(for: .milliseconds(180))
                m.check()
                try await wait("replaced verification target") { !m.busy }
                m.check()
                m.prepare()
                m.submit()
                guard m.phase == "invalid", m.awaitingResult, !m.canSubmit, !m.hasDraft,
                    m.preview == nil, m.yaml.isEmpty, m.initial.isEmpty, m.confirmation.isEmpty,
                    m.info.contains("手动核对"), !m.mayClose(),
                    applicationShouldTerminate(NSApp) == .terminateCancel,
                    store.sessions[0].documents[i].fromEarlierConnection,
                    !store.sessions[0].documents[i].requestPending, store.sessions.allSatisfy({ $0.isOnline })
                else { throw Failure("stale receipt allowed retry or lost manual review") }
                try await Task.sleep(for: .milliseconds(160))
                try snapshot("stale-receipt", panel.contentView)
                store.simulate(.normal)
                try await Task.sleep(for: .milliseconds(180))
                store.sessions[0].documents[i].request()
            }
            let requested = store.sessions[0].documents[i]
            let updated = try await doc.read(m.profile, via: rpc)
            store.sessions[0].received(updated, for: requested)
            guard updated.text.contains(to), !m.hasDraft, store.needsQuitConfirmation == restore, !m.canSubmit,
                store.sessions[0].documents[i].canEditYAML,
                store.sessions[0].documents.contains(where: { $0.id == log.id && $0.revision == log.revision }),
                hasFullPod(updated.text)
            else { throw Failure("Pod save readback") }
            if restore {
                // A credential change can remove the original tab even while
                // the write outcome is unknown. The notice must remain dismissible.
                let documents = store.sessions[0].documents
                store.sessions[0].closeTab(doc.id)
                guard store.detachedInlineChanges.contains(where: { $0 === m }), m.awaitingResult,
                    m.yaml.isEmpty, m.preview == nil, !m.mayClose(), store.needsQuitConfirmation
                else { throw Failure("removed YAML tab lost its pending outcome") }
                try await Task.sleep(for: .milliseconds(150))
                try snapshot("yaml-detached-review", panel.contentView)
                m.closeNow()
                store.sessions[0].documents = documents
                store.sessions[0].selectedTab = doc.id
                guard !store.needsQuitConfirmation, store.detachedInlineChanges.isEmpty
                else { throw Failure("manual review blocked exit after close") }
                print("PASS replaced Pod UID retired receipt, detached tab kept its notice and guarded exit")
            }
        }
        print(
            "PASS SSH Pod YAML edits in the original tab and window, indent, one-step save, protected tab close, pinned save and restore"
        )
    }
}
