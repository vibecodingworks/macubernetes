import AppKit
import ApplicationServices
import Combine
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

    /// Only runs against the two disposable QA profiles. Never prints RPC
    /// responses, synthetic input values or confirmation tokens.
    func checkOpaque() async throws {
        let w = workspace
        guard qaMode, w.sessions.count == 2, w.sessions.allSatisfy({ $0.profile.demo && $0.isOnline }),
            w.sessions[0].id == "tunnel", w.sessions[1].id == "direct", w.selection == "tunnel",
            let client = w.rpc
        else { throw Failure("isolated Opaque Secret lab") }
        let profile = w.sessions[0].profile
        let old = w.sessions[0].route
        let oldTab = w.sessions[0].selectedTab
        let name = "macubernetes-qa-opaque-" + UUID().uuidString.prefix(8).lowercased()
        w.sessions[0].route = .secrets
        w.sessions[0].selectedTab = nil
        defer {
            if w.demo != .normal { w.simulate(.normal) }
            w.selection = "tunnel"
            if let i = w.sessions.firstIndex(where: { $0.profile == profile }) {
                w.sessions[i].route = old
                w.sessions[i].selectedTab = oldTab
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
        try await checkSecretInlineUI(item, profile: profile)
        let rejected = try open(.edit, item)
        try await wait(rejected, .draft)
        let beforeRejected = rejected.version
        rejected.entries[0].choose(.update)
        rejected.entries[0].value = "not-committed"
        try w.simulateForCheck("secret-mutated")
        try await Task.sleep(for: .milliseconds(180))
        var rejectedPhases: [OpaqueEditor.Phase] = []
        let rejectedObserver = rejected.$phase.sink { rejectedPhases.append($0) }
        rejected.prepare()
        try await wait(rejected, .error)
        w.simulate(.normal)
        try await Task.sleep(for: .milliseconds(180))
        let afterRejected = try await ExplicitReveal.request(item, client: client, profile: profile)
        rejectedObserver.cancel()
        guard rejectedPhases == [.draft, .validating, .error],
            rejected.review == nil, rejected.entries.isEmpty, afterRejected.resourceVersion == beforeRejected
        else { throw Failure("rejected Secret dry run reached submission") }

        let canceled = try open(.edit, item)
        try await wait(canceled, .draft)
        canceled.entries[0].choose(.update)
        canceled.entries[0].value = "not-committed"
        canceled.prepare()
        canceled.requestClose()
        try await Task.sleep(for: .milliseconds(180))
        let afterCanceled = try await ExplicitReveal.request(item, client: client, profile: profile)
        guard canceled.phase == .invalid, canceled.dismissRequested, canceled.review == nil,
            canceled.entries.isEmpty, afterCanceled.resourceVersion == beforeRejected
        else { throw Failure("canceled Secret dry run reached submission") }
        print("PASS canceled and rejected Secret dry runs leave the resource version unchanged")

        let edit = try open(.edit, item)
        try await wait(edit, .draft)
        guard edit.entries.map(\.key) == ["first", "second"],
            edit.entries.allSatisfy({ $0.value.isEmpty && $0.operation == .keep })
        else { throw Failure("Secret keys only") }
        edit.entries[0].choose(.update)
        edit.entries[0].value = "next-synthetic"
        edit.entries[1].choose(.remove)
        edit.entries.append(OpaqueEntry(key: "third", empty: true))
        w.simulate(.unknown)
        try await Task.sleep(for: .milliseconds(180))
        var editPhases: [OpaqueEditor.Phase] = []
        let editObserver = edit.$phase.sink { editPhases.append($0) }
        edit.prepare()
        edit.prepare()
        edit.submit()
        try await wait(edit, .ambiguous)
        editObserver.cancel()
        guard editPhases == [.draft, .validating, .sending, .ambiguous], edit.confirmation.isEmpty,
            edit.review?.added == ["third"], edit.review?.updated == ["first"], edit.review?.removed == ["second"]
        else { throw Failure("Secret one-click save or dry-run receipt keys") }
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
        w.simulate(.unknown)
        try await Task.sleep(for: .milliseconds(180))
        interrupted.prepare()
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
        w.simulate(.unknown)
        try await Task.sleep(for: .milliseconds(180))
        denied.prepare()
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
        focused.entries[1].choose(.update)
        focused.entries[1].value = "unexpected-second-key"
        focused.prepare()
        guard focused.phase == .draft, focused.review == nil, !focused.info.isEmpty else {
            throw Failure("focused Secret escaped its target key")
        }
        focused.entries[1].choose(.keep)
        focused.loadCurrentValue()
        for _ in 0..<120 {
            if !focused.loadingCurrentValue { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        guard focused.entries.first?.value == "changed-synthetic", focused.entries.last?.value.isEmpty == true
        else { throw Failure("focused Secret editor loaded the wrong value") }
        let multiline = "first line\n第二行\n"
        focused.entries[0].value = multiline
        var focusedPhases: [OpaqueEditor.Phase] = []
        let focusedObserver = focused.$phase.sink { focusedPhases.append($0) }
        focused.prepare()
        try await wait(focused, .committed)
        focusedObserver.cancel()
        guard focusedPhases == [.draft, .validating, .sending, .committed], focused.entries.isEmpty,
            focused.review == nil, focused.confirmation.isEmpty, !focused.canSubmit
        else { throw Failure("focused Secret one-click save retained values or waited for confirmation") }
        let updated = try await ExplicitReveal.request(item, client: client, profile: profile)
        guard let updatedVersion = updated.resourceVersion, updatedVersion != version,
            updated.keys == ["first", "third"]
        else { throw Failure("focused Secret write identity") }
        let value = try await ExplicitReveal.request(
            item, target: SecretKeyTarget(key: "first", version: updatedVersion), client: client, profile: profile)
        guard value.values?.first?.value == multiline else { throw Failure("multiline Secret readback") }
        print("PASS focused Secret editing, explicit prefill, direct save and multiline readback")
        guard
            let detached = OpaqueEditor(
                store: w, action: .edit, scope: "default", item: item,
                focus: SecretKeyTarget(key: "first", version: updatedVersion))
        else { throw Failure("detached Secret target") }
        detached.begin()
        try await wait(detached, .draft)
        detached.entries[0].value = "detached-synthetic"
        w.simulate(.unknown)
        try await Task.sleep(for: .milliseconds(180))
        detached.prepare()
        try await wait(detached, .ambiguous)
        detached.detachInline()
        guard detached.phase == .manualCheck, detached.inlineDetached, detached.entries.isEmpty,
            detached.review == nil, !detached.canSubmit, w.secretWriter === detached, w.needsQuitConfirmation
        else { throw Failure("Secret pending outcome lost after leaving its row") }
        w.secretWriter = nil
        w.simulate(.normal)
        try await Task.sleep(for: .milliseconds(180))
        print("PASS detached inline Secret preserves a pending-result reminder without values or receipt")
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

    private func checkSecretInlineUI(_ item: ExtraMetadata, profile: Profile) async throws {
        guard AXIsProcessTrusted() else {
            print("SKIP native Secret key controls: Accessibility authorization unavailable")
            return
        }
        let w = workspace
        guard qaMode, profile.demo, w.current?.profile == profile, let client = w.rpc,
            let i = w.index, let panel = window, let content = panel.contentView
        else { throw Failure("Secret UI check requires the disposable Lab") }
        let before = try await ExplicitReveal.request(item, client: client, profile: profile)
        let previousScopes = w.sessions[i].resourceNamespaces
        let previousTab = w.sessions[i].selectedTab
        let previousPolicy = NSApp.activationPolicy()
        let previousOrigin = panel.frame.origin
        defer {
            w.sessions[i].setResourceNamespaces(previousScopes)
            w.sessions[i].selectedTab = previousTab
            panel.setFrameOrigin(previousOrigin)
            panel.orderBack(nil)
            NSApp.setActivationPolicy(previousPolicy)
        }
        func until(_ name: String, _ condition: () -> Bool) async throws {
            for _ in 0..<120 {
                content.layoutSubtreeIfNeeded()
                if condition() { return }
                try await Task.sleep(for: .milliseconds(50))
            }
            throw Failure("Secret inline UI timeout " + name)
        }
        let app = AXUIElementCreateApplication(getpid())
        func attr(_ name: String, _ element: AXUIElement) -> CFTypeRef? {
            var value: CFTypeRef?
            return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
        }
        func find(_ id: String, in element: AXUIElement, depth: Int = 0) -> AXUIElement? {
            guard depth < 24, attr(kAXRoleAttribute, element) as? String != kAXTableRole else { return nil }
            if attr(kAXIdentifierAttribute, element) as? String == id { return element }
            return (attr(kAXChildrenAttribute, element) as? [AXUIElement] ?? []).lazy.compactMap {
                find(id, in: $0, depth: depth + 1)
            }.first
        }
        func press(_ id: String) async throws {
            var control: AXUIElement?
            try await until("find enabled " + id) {
                guard let element = find(id, in: app), attr(kAXEnabledAttribute, element) as? Bool != false
                else { return false }
                control = element
                return true
            }
            guard let control else { throw Failure("Secret missing control " + id) }
            // Updating the row can invalidate its accessibility element during the press.
            // Each caller checks that the expected UI state was reached.
            _ = AXUIElementPerformAction(control, kAXPressAction as CFString)
        }
        func table(in view: NSView) -> NSTableView? {
            if let table = view as? NSTableView,
                table.tableColumns.map(\.title) == ["Name", "Namespace", "Storage", "Created"]
            {
                return table
            }
            return view.subviews.lazy.compactMap { table(in: $0) }.first
        }
        func textArea(in view: NSView) -> NSTextView? {
            if let text = view as? NSTextView, text.isEditable, !text.isFieldEditor,
                text.window === panel, !text.isHiddenOrHasHiddenAncestor
            {
                return text
            }
            return view.subviews.lazy.compactMap { textArea(in: $0) }.first
        }
        guard NSApp.setActivationPolicy(.regular) else { throw Failure("Secret Lab activation") }
        panel.center()
        panel.orderFrontRegardless()
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        try await until("Lab focus") { NSApp.isActive && panel.isKeyWindow }

        // A selected document takes precedence over the requested resource page.
        // Show the actual list and refresh after creating the disposable Secret.
        w.sessions[i].selectedTab = nil
        w.sessions[i].setResourceNamespaces([item.namespace])
        try await until("show the Secret resource page") {
            find("secrets.namespaces", in: app) != nil
        }
        NotificationCenter.default.post(name: Notification.Name("MacubernetesDirectoryRefresh"), object: nil)
        let scoped = try await ExtraListing.read(client, profile: profile, namespace: item.namespace, helm: false)
        guard let row = scoped.latest.firstIndex(where: { $0.uid == item.uid }) else {
            throw Failure("Secret UI fixture not found")
        }
        try await until("select Secret fixture") {
            guard let grid = table(in: content), grid.numberOfRows == scoped.latest.count else { return false }
            grid.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            return grid.selectedRow == row
        }
        try await press("secret.key.edit.first")
        try await until("blank inline editor") {
            panel.attachedSheet == nil && find("secret.key.loadCurrent", in: app) != nil
                && textArea(in: content)?.string.isEmpty == true
        }
        try snapshot("secret-inline-edit")
        try await press("secret.key.loadCurrent")
        try await until("explicit prefill") {
            textArea(in: content)?.string == "synthetic"
        }
        guard let input = textArea(in: content) else {
            throw Failure("Secret draft input")
        }
        let replacement = "changed in the Lab\n"
        input.insertText(replacement, replacementRange: NSRange(location: 0, length: input.string.utf16.count))
        try await until("native multiline input") { textArea(in: content)?.string == replacement }
        try await press("secret.key.save")
        try await until("one-click Secret save returns to the key list") {
            guard let pencil = find("secret.key.edit.first", in: app) else { return false }
            return panel.attachedSheet == nil && w.secretWriter == nil && textArea(in: content) == nil
                && attr(kAXEnabledAttribute, pencil) as? Bool != false
                && find("secret.key.saved", in: app) != nil
        }
        try snapshot("secret-inline-saved")
        let saved = try await ExplicitReveal.request(item, client: client, profile: profile)
        guard let version = saved.resourceVersion, version != before.resourceVersion, saved.keys == before.keys
        else { throw Failure("Secret UI save identity or unchanged key set") }
        let value = try await ExplicitReveal.request(
            item, target: SecretKeyTarget(key: "first", version: version), client: client, profile: profile)
        guard value.values?.first?.value == replacement else { throw Failure("Secret UI save readback") }
        try await press("secret.key.edit.first")
        try await until("blank editor after save") { textArea(in: content)?.string.isEmpty == true }
        try await press("secret.key.cancel")
        try await until("inline editor canceled") {
            guard let pencil = find("secret.key.edit.first", in: app) else { return false }
            return w.secretWriter == nil && attr(kAXEnabledAttribute, pencil) as? Bool != false
                && textArea(in: content) == nil
        }
        try await press("secret.key.edit.first")
        try await until("inline editor reopened") { textArea(in: content)?.string.isEmpty == true }
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: panel)
        try await until("inline input cleared on focus loss") { textArea(in: content) == nil }
        let after = try await ExplicitReveal.request(item, client: client, profile: profile)
        guard saved.resourceVersion == after.resourceVersion, saved.keys == after.keys else {
            throw Failure("Secret UI cancel or focus loss mutated fixture")
        }
        print("PASS Secret row pencil, explicit prefill, one-click save/readback, cancel and focus loss")
    }
}
