import AppKit
import SwiftUI

extension AppDelegate {
    func checkSecretPostflightAuth() async throws {
        let w = workspace
        guard qaMode, w.sessions.count == 2, w.sessions.allSatisfy({ $0.profile.demo && $0.isOnline }),
            w.selection == "tunnel", let alpha = w.current, let rpc = w.rpc
        else { throw Failure("isolated Secret postflight fixtures") }
        let beta = w.sessions[1].connectionEpoch
        w.sessions[0].route = .secrets
        defer {
            w.simulate(.normal)
            w.secretWriter = nil
            w.sessions[0].route = alpha.route
        }
        guard let editor = OpaqueEditor(store: w, action: .create, scope: "default", item: nil) else {
            throw Failure("Secret postflight target")
        }
        func wait(_ label: String, _ test: () -> Bool) async throws {
            for _ in 0..<250 {
                if test() { return }
                try await Task.sleep(for: .milliseconds(60))
            }
            throw Failure("Secret postflight " + label)
        }
        editor.setName("qa-postflight-" + UUID().uuidString.lowercased())
        editor.begin()
        editor.entries[0].key = "fixture"
        editor.entries[0].value = "synthetic"
        editor.prepare()
        try await wait("preview") { editor.phase == .preview }
        try w.simulateForCheck("secret-postflight-unauthorized")
        try await Task.sleep(for: .milliseconds(180))
        editor.confirmation = editor.target
        editor.submit()
        try await wait("submission") { !editor.busy }
        editor.requestClose()
        guard editor.phase == .manualCheck, editor.entries.isEmpty, editor.review == nil, !editor.canSubmit,
            !editor.dismissRequested, applicationShouldTerminate(NSApp) == .terminateCancel,
            w.sessions[0].stage == "auth", !w.sessions[0].active, w.sessions[0].pods.isEmpty,
            w.sessions[1].connectionEpoch == beta, w.sessions[1].isOnline
        else { throw Failure("Secret postflight outcome, session isolation or close guard") }
        w.simulate(.normal)
        w.connect(alpha.id)
        try await wait("reconnect") { w.sessions[0].isOnline }
        let list = try await ExtraListing.read(rpc, profile: alpha.profile, namespace: "default", helm: false)
        guard list.latest.contains(where: { $0.name == editor.name }), editor.phase == .manualCheck,
            !editor.canSubmit, w.needsQuitConfirmation
        else { throw Failure("Secret postflight readback or replay protection") }
        print("PASS accepted Secret then namespace 401, manual verification, quit guard and Beta isolation")
    }

    /// Only runs against the two disposable in-process QA profiles. Never reads
    /// current values or prints RPC responses, input values or confirmation tokens.
    func checkOpaque() async throws {
        let w = workspace
        guard qaMode, w.sessions.count == 2, w.sessions.allSatisfy({ $0.profile.demo && $0.isOnline }),
            w.sessions[0].id == "tunnel", w.sessions[1].id == "direct", w.selection == "tunnel",
            let client = w.rpc
        else { throw Failure("isolated Opaque Secret lab") }
        let profile = w.sessions[0].profile
        let old = w.sessions[0].route
        let name = "macubernetes-qa-opaque-" + UUID().uuidString.prefix(8).lowercased()
        w.sessions[0].route = .secrets
        defer {
            if w.demo != .normal { w.simulate(.normal) }
            w.selection = "tunnel"
            if let i = w.sessions.firstIndex(where: { $0.profile == profile }) {
                w.sessions[i].route = old
            }
        }
        func wait(_ editor: OpaqueEditor, _ phase: OpaqueEditor.Phase) async throws {
            for _ in 0..<250 {
                if editor.phase == phase { return }
                if !editor.busy { break }
                try await Task.sleep(for: .milliseconds(75))
            }
            throw Failure("Opaque expected \(phase), got \(editor.phase)")
        }
        func locate() async throws -> ExtraMetadata? {
            let listing = try await ExtraListing.read(
                client, profile: profile, namespace: "default", helm: false)
            guard listing.error.isEmpty else { throw Failure("Opaque metadata") }
            return listing.latest.first(where: { $0.name == name && $0.namespace == "default" })
        }
        func open(_ action: OpaqueAction, _ item: ExtraMetadata? = nil) throws -> OpaqueEditor {
            guard w.current?.profile == profile, profile.demo,
                let editor = OpaqueEditor(store: w, action: action, scope: "default", item: item)
            else { throw Failure("isolated Opaque target") }
            if action == .create { editor.setName(name) }
            editor.begin()
            return editor
        }
        guard !OpaqueEditor.validTarget("kube-system", name),
            !OpaqueEditor.validTarget("default", "sh.helm.release.v1.site.v1"),
            !OpaqueEditor.validTarget("default", "../bad")
        else { throw Failure("reserved Secret target") }
        let abandoned = try open(.create)
        abandoned.entries[0].value = "synthetic"
        w.selection = "direct"
        abandoned.validate()
        guard abandoned.phase == .invalid, abandoned.entries.isEmpty, !abandoned.canSubmit else {
            throw Failure("Secret input invalidation")
        }
        w.selection = "tunnel"
        let create = try open(.create)
        create.entries[0].key = "first"
        create.prepare()
        guard create.phase == .draft, !create.info.isEmpty else {
            throw Failure("implicit empty Secret")
        }
        create.entries[0].value = "synthetic"
        create.entries.append(OpaqueEntry(key: "second", value: "AP8=", base64: true))
        create.prepare()
        try await wait(create, .preview)
        guard create.review?.added == ["first", "second"], !create.canSubmit,
            try await locate() == nil
        else { throw Failure("Secret dry run") }
        var previewWindow: NSWindow?
        if ProcessInfo.processInfo.environment["KH_TEST_IMAGES"] != nil {
            let panel = NSWindow(
                contentRect: NSRect(x: -16000, y: -16000, width: 688, height: 498), styleMask: [.borderless],
                backing: .buffered, defer: false)
            panel.isReleasedWhenClosed = false
            panel.contentView = NSHostingView(
                rootView: OpaqueSheet(model: create, store: w).background(Color(nsColor: .windowBackgroundColor)))
            panel.orderBack(nil)
            previewWindow = panel
            try await Task.sleep(for: .milliseconds(210))
            try snapshot("secret-preview", panel.contentView)
        }
        create.confirmation = name
        guard !create.canSubmit else { throw Failure("incomplete confirmation") }
        create.confirmation = create.target
        create.submit()
        create.submit()
        try await wait(create, .committed)
        previewWindow?.close()
        guard create.entries.isEmpty, create.review == nil, let item = try await locate() else {
            throw Failure("Secret creation")
        }
        let edit = try open(.edit, item)
        try await wait(edit, .draft)
        guard edit.entries.map(\.key) == ["first", "second"],
            edit.entries.allSatisfy({ $0.value.isEmpty && $0.operation == .keep })
        else { throw Failure("Secret keys only") }
        edit.entries[0].choose(.update)
        edit.entries[0].value = "next-synthetic"
        edit.entries[1].choose(.remove)
        edit.entries.append(OpaqueEntry(key: "third", empty: true))
        edit.prepare()
        try await wait(edit, .preview)
        guard edit.review?.added == ["third"], edit.review?.updated == ["first"],
            edit.review?.removed == ["second"]
        else { throw Failure("Secret preview keys") }
        w.simulate(.unknown)
        try await Task.sleep(for: .milliseconds(180))
        edit.confirmation = edit.target
        edit.submit()
        edit.requestClose()
        guard !edit.dismissRequested, applicationShouldTerminate(NSApp) == .terminateCancel else {
            throw Failure("quit during Secret submission")
        }
        try await wait(edit, .ambiguous)
        edit.requestClose()
        w.requestConnection(profile.id)
        guard !edit.dismissRequested, edit.review != nil, !edit.canSubmit, edit.entries.isEmpty,
            edit.online, w.needsQuitConfirmation
        else {
            throw Failure("Secret replay or quit")
        }
        w.simulate(.normal)
        try await Task.sleep(for: .milliseconds(180))
        edit.check()
        edit.requestClose()
        guard !edit.dismissRequested, edit.phase == .checking, w.needsQuitConfirmation else {
            throw Failure("Secret close during verification")
        }
        try await wait(edit, .verified)
        guard applicationShouldTerminate(NSApp) == .terminateNow else {
            throw Failure("Secret verification blocked quit")
        }
        print("PASS quit guard for pending workload and Secret changes, cleared after verification")
        // Lose the response to a second edit, then simulate sleep while checking.
        // Losing the receipt must not make a pending write safe to repeat or silently dismiss.
        let interrupted = try open(.edit, item)
        try await wait(interrupted, .draft)
        guard interrupted.entries.first?.key == "first" else { throw Failure("Secret re-read") }
        interrupted.entries[0].choose(.update)
        interrupted.entries[0].value = "final-synthetic"
        interrupted.prepare()
        try await wait(interrupted, .preview)
        w.simulate(.unknown)
        try await Task.sleep(for: .milliseconds(180))
        interrupted.confirmation = interrupted.target
        interrupted.submit()
        try await wait(interrupted, .ambiguous)
        w.simulate(.normal)
        interrupted.check()
        interrupted.invalidate()
        interrupted.invalidate()
        interrupted.requestClose()
        await Task.yield()
        guard interrupted.phase == .manualCheck, interrupted.review == nil, interrupted.entries.isEmpty,
            !interrupted.canSubmit, !interrupted.dismissRequested,
            applicationShouldTerminate(NSApp) == .terminateCancel
        else { throw Failure("Secret pending outcome lost after invalidation") }
        w.toggleLab()
        guard w.labEnabled, w.alertText?.contains("Secret") == true, w.needsQuitConfirmation else {
            throw Failure("pending Secret sheet lost on Lab shutdown")
        }
        w.alertText = nil
        w.startLab()
        guard w.alertText?.contains("Secret") == true, w.secretWriter === interrupted else {
            throw Failure("pending Secret sheet lost on Lab reset")
        }
        w.alertText = nil
        print("PASS pending Secret sheet protected against Lab shutdown and reset")
        // Tear down the fixture after confirming the original object is still present.
        guard try await locate()?.uid == item.uid else { throw Failure("Secret target changed") }
        w.secretWriter = nil
        print("PASS Secret close and quit guards survive lost response, interrupted check and receipt removal")
        let denied = try open(.edit, item)
        try await wait(denied, .draft)
        denied.entries[0].choose(.update)
        denied.entries[0].value = "changed-synthetic"
        denied.prepare()
        try await wait(denied, .preview)
        w.simulate(.unknown)
        try await Task.sleep(for: .milliseconds(180))
        denied.confirmation = denied.target
        denied.submit()
        try await wait(denied, .ambiguous)
        try w.simulateForCheck("reveal-forbidden")
        try await Task.sleep(for: .milliseconds(180))
        denied.check()
        try await wait(denied, .manualCheck)
        denied.requestClose()
        guard denied.review == nil, denied.entries.isEmpty, denied.info.contains("403"),
            !denied.canSubmit, !denied.dismissRequested, applicationShouldTerminate(NSApp) == .terminateCancel,
            w.sessions.allSatisfy({ $0.isOnline })
        else { throw Failure("denied Secret readback retained keys or lost the quit guard") }
        w.simulate(.normal)
        try await Task.sleep(for: .milliseconds(180))
        w.secretWriter = nil
        print("PASS denied Secret readback purged key names and receipt, both subscriptions remained online")
        let detail = try await ExplicitReveal.request(item, client: client, profile: profile)
        guard detail.editable == true, let version = detail.resourceVersion,
            let focused = OpaqueEditor(
                store: w, action: .edit, scope: "default", item: item,
                focus: SecretKeyTarget(key: "first", version: version))
        else { throw Failure("focused Secret edit") }
        focused.begin()
        try await wait(focused, .draft)
        guard focused.entries.map(\.operation) == [.update, .keep], focused.entries.allSatisfy({ $0.value.isEmpty })
        else { throw Failure("focused Secret opened with existing values") }
        focused.loadCurrentValue()
        for _ in 0..<120 {
            if !focused.loadingCurrentValue { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        guard focused.entries.first?.value == "changed-synthetic", focused.entries.last?.value.isEmpty == true
        else { throw Failure("focused Secret editor loaded the wrong value") }
        let multiline = "first line\n第二行\n"
        focused.entries[0].value = multiline
        focused.prepare()
        try await wait(focused, .preview)
        guard focused.review?.updated == ["first"], focused.review?.removed.isEmpty == true, !focused.canSubmit
        else { throw Failure("focused Secret preview") }
        focused.confirmation = focused.target
        focused.submit()
        try await wait(focused, .committed)
        let updated = try await ExplicitReveal.request(item, client: client, profile: profile)
        guard let updatedVersion = updated.resourceVersion, updatedVersion != version,
            updated.keys == ["first", "third"]
        else { throw Failure("focused Secret write identity") }
        let value = try await ExplicitReveal.request(
            item, target: SecretKeyTarget(key: "first", version: updatedVersion), client: client, profile: profile)
        guard value.values?.first?.value == multiline else { throw Failure("multiline Secret readback") }
        print("PASS focused Secret editing, explicit prefill, key-only preview and multiline readback")
        let remove = try open(.delete, item)
        try await wait(remove, .draft)
        guard remove.entries.map(\.key) == ["first", "third"] else {
            throw Failure("Secret key update")
        }
        remove.prepare()
        try await wait(remove, .preview)
        remove.confirmation = remove.target
        guard !remove.canSubmit else { throw Failure("Secret deletion acknowledgement") }
        remove.understood = true
        remove.submit()
        try await wait(remove, .committed)
        guard try await locate() == nil else { throw Failure("fixture Secret cleanup") }
        print(
            "PASS isolated Opaque Secret creation, key-only preview, replacement, removal, unknown outcome, readback and deletion"
        )
    }
}
