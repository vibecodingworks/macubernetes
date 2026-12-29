import AppKit
import ApplicationServices

extension AppDelegate {
    /// Exercises the native editor with the simulated API on both sides.
    /// The fixture label is removed again before the remaining checks run.
    func checkUnifiedYAMLEditing() async throws {
        let w = workspace
        guard qaMode, !connectionCommand, w.sessions.count == 2,
            w.sessions.allSatisfy({ $0.profile.demo && $0.isOnline }),
            let ai = w.sessions.firstIndex(where: { $0.id == "tunnel" }),
            let bi = w.sessions.firstIndex(where: { $0.id == "direct" }),
            let rpc = w.rpc, let panel = window
        else { throw Failure("unified YAML requires two isolated Lab instances") }
        guard let menu = NSApp.mainMenu?.items.first(where: { $0.submenu?.title == "集群" })?.submenu,
            let action = menu.items.first(where: { $0.action == #selector(saveYAML) }),
            action.keyEquivalent == "s", action.keyEquivalentModifierMask == .command
        else { throw Failure("unified YAML save shortcut is not registered") }

        let alpha = w.sessions[ai].profile
        let beta = w.sessions[bi].profile
        let priorSelection = w.selection
        let priorRoute = w.sessions[ai].route
        let priorTab = w.sessions[ai].selectedTab
        let priorIDs = Set(w.sessions[ai].documents.map(\.id))
        var tabID: UUID?
        defer {
            w.simulate(.normal)
            if let tabID {
                w.inlineChange(sessionID: alpha.id, documentID: tabID)?.closeNow()
                if !priorIDs.contains(tabID) { w.sessions[ai].closeTab(tabID) }
            }
            w.sessions[ai].route = priorRoute
            w.sessions[ai].selectedTab = priorTab
            w.selection = priorSelection
        }

        func wait(_ step: String, _ done: () -> Bool) async throws {
            for _ in 0..<160 {
                if done() { return }
                try await Task.sleep(for: .milliseconds(50))
            }
            throw Failure("unified YAML · " + step)
        }

        w.selection = alpha.id
        w.sessions[ai].route = .deployments
        try await wait("Deployment fixture list") {
            w.sessions[ai].catalog[.deployments]?.items.contains {
                $0.namespace == "default" && $0.name == "api-gateway"
            } == true
        }
        guard
            let deployment = w.sessions[ai].catalog[.deployments]?.items.first(where: {
                $0.namespace == "default" && $0.name == "api-gateway"
            })
        else { throw Failure("unified YAML fixture changed") }
        w.sessions[ai].open(deployment)
        guard let tab = w.sessions[ai].currentDocument, tab.uid == deployment.uid else {
            throw Failure("unified YAML Deployment opened wrong tab")
        }
        tabID = tab.id

        func model() -> ChangeWindow? { w.inlineChange(sessionID: alpha.id, documentID: tab.id) }
        func rendered() -> YAMLTextView? { YAMLTextView.inWindow(panel) }
        func readBack(_ profile: Profile, uid: String) async throws -> ChangeReply {
            // editDocument is a GET-only RPC. Its version lets this check detect
            // an accidental submit even if the fetched text later looks familiar.
            let payload = try await profile.scopedPayload([
                "resource": tab.resource, "namespace": tab.namespace, "name": tab.name,
                "uid": uid, "action": "apply", "fullDocument": true,
            ])
            let response = try await rpc.call("editDocument", payload, timeout: 12)
            let result = try JSONDecoder().decode(ChangeReply.self, from: Data(response.utf8))
            guard result.state == "loaded", !result.resourceVersion.isEmpty else {
                throw Failure("unified YAML readback failed")
            }
            return result
        }
        func isCurrentTab() -> Bool { w.current?.currentDocument?.id == tab.id }
        func visibleWindows() -> Set<Int> { Set(NSApp.windows.filter(\.isVisible).map(\.windowNumber)) }

        let betaListing = try await CatalogResponse.fetch(
            rpc, profile: beta, resource: tab.resource, namespace: tab.namespace)
        guard let betaUID = betaListing.snapshot?.items.first(where: { $0.name == tab.name })?.uid,
            betaUID != tab.uid
        else { throw Failure("unified YAML Beta counterpart") }
        let alphaBefore = try await readBack(alpha, uid: tab.uid)
        let betaBefore = try await readBack(beta, uid: betaUID)
        let field = "  labels:\n    app: api-gateway"
        let marker = "\n    workbench-qa: unified"
        let protectedValue = "synthetic-deployment-env-canary"
        try await wait("editable native view on open") {
            isCurrentTab() && rendered()?.isEditable == true
                && rendered()?.string.contains(protectedValue) == true
        }
        guard let first = rendered(), first.window === panel, model() == nil,
            first.string.contains(field), !first.string.contains(marker),
            first.string.contains("kind: Deployment"), first.string.contains("image:"),
            first.string.contains("DEPLOYMENT_PRIVATE_FIXTURE"), !w.needsQuitConfirmation
        else { throw Failure("unified YAML did not open one native editable full manifest") }
        let initialWindows = visibleWindows()
        let tabOrder = w.sessions[ai].documents.map(\.id)
        prepareSave(in: panel)
        guard model() == nil, first.isEditable, !w.needsQuitConfirmation else {
            throw Failure("untouched YAML created a save transaction")
        }
        let unchangedOnSave = try await readBack(alpha, uid: tab.uid)
        guard unchangedOnSave.resourceVersion == alphaBefore.resourceVersion else {
            throw Failure("untouched YAML save mutated the resource")
        }
        try snapshot("yaml-direct-open")
        try await wait("default editor has folding gutters") {
            first.page?.source.lines.contains { $0.foldEnd != nil } == true
        }
        guard let block = first.page?.source.lines.firstIndex(where: { $0.key == "spec" && $0.foldEnd != nil })
        else { throw Failure("unified YAML has no collapsible spec") }
        first.fold(block)
        guard first.folds.contains(block), first.string == alphaBefore.before, model() == nil else {
            throw Failure("view-only folding changed the source or created a draft")
        }

        // Type into the original NSTextView without invoking an edit command.
        let labels = (first.string as NSString).range(of: field)
        guard labels.location != NSNotFound else { throw Failure("unified YAML fixture labels not found") }
        let insertion = NSRange(location: NSMaxRange(labels), length: 0)
        first.setSelectedRange(insertion)
        first.insertText(marker, replacementRange: first.selectedRange())
        try await wait("first keystroke creates a draft") {
            model()?.hasDraft == true && model()?.canPreview == true
        }
        guard let draft = model(), let documentRevision = w.current?.currentDocument?.revision,
            rendered() === first,
            first.selectedRange().location == insertion.location + (marker as NSString).length,
            first.string == draft.yaml, draft.yaml.contains(protectedValue), draft.yaml.contains(marker),
            draft.version == alphaBefore.resourceVersion, draft.window == nil, isCurrentTab(),
            visibleWindows() == initialWindows, w.sessions[ai].documents.map(\.id) == tabOrder,
            w.needsQuitConfirmation
        else { throw Failure("first keystroke replaced the editor, cursor, or source version") }
        let text = draft.yaml
        try snapshot("yaml-direct-edit")
        try await wait("fold remains after typing in the same editor") { !first.folds.isEmpty }
        try snapshot("yaml-direct-folded")

        let selected = first.selectedRange()
        let folds = first.folds
        let originalTheme = ThemeStore.shared.active
        guard let ocean = ThemeStore.shared.builtins.first(where: { $0.id == "ocean" }) else {
            throw Failure("missing bundled theme")
        }
        ThemeStore.shared.choose(ocean)
        try await wait("recolor the existing draft") { first.palette.theme == ocean }
        guard rendered() === first, first.selectedRange() == selected, first.folds == folds,
            first.string == text, draft.yaml == text, draft.hasDraft
        else { throw Failure("theme switch changed the active editor or draft") }
        try snapshot("yaml-themed-draft")
        ThemeStore.shared.choose(originalTheme)
        try await wait("restore original theme") { first.palette.theme == originalTheme }
        print("PASS workspace theme switch preserves the open YAML draft, selection and folding")

        w.requestDocumentRefresh(sessionID: alpha.id, documentID: tab.id)
        guard !w.closeDocumentTabs(sessionID: alpha.id, ids: [tab.id]),
            rendered() === first, draft.yaml == text, draft.hasDraft, draft.canPreview,
            w.sessions[ai].currentDocument?.revision == documentRevision
        else { throw Failure("refresh or closing silently discarded the YAML draft") }
        w.selection = beta.id
        prepareSave(in: panel)
        guard draft.phase == "draft", draft.yaml == text, w.current?.currentDocument?.id != tab.id else {
            throw Failure("Beta shortcut touched the Alpha YAML draft")
        }
        w.selection = alpha.id
        try await wait("return restores the unsaved draft") {
            rendered()?.isEditable == true && rendered()?.string == text
        }
        guard let editor = rendered(), isCurrentTab(), model() === draft, draft.hasDraft else {
            throw Failure("navigation lost the original document or draft")
        }

        let policy = NSApp.activationPolicy()
        let origin = panel.frame.origin
        defer {
            panel.setFrameOrigin(origin)
            panel.orderBack(nil)
            NSApp.setActivationPolicy(policy)
        }
        guard NSApp.setActivationPolicy(.regular) else { throw Failure("YAML save Lab activation") }
        panel.center()
        panel.orderFrontRegardless()
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        try await wait("focus the original Lab window") { NSApp.isActive && panel.isKeyWindow }

        func saveShortcut() throws {
            // Use a local AppKit event and the real menu item. Do not send a
            // global shortcut that could touch the user's installed app.
            guard panel.isKeyWindow, NSApp.isActive, panel.attachedSheet == nil,
                let event = NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: .command,
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                    context: nil, characters: "s", charactersIgnoringModifiers: "s",
                    isARepeat: false, keyCode: 1)
            else { throw Failure("cannot create Lab save shortcut") }
            NSApp.sendEvent(event)
        }

        // Both the menu shortcut and the toolbar button must save without
        // showing the old preview or waiting for any user acknowledgement.
        func pressSaveButton() async throws {
            guard AXIsProcessTrusted(), let content = panel.contentView else {
                // Keep the isolated self-check runnable on Macs without AX
                // permission; the shortcut above is still exercised there.
                prepareSave(in: panel)
                print("SKIP YAML toolbar AX action (accessibility permission unavailable)")
                return
            }
            let app = AXUIElementCreateApplication(getpid())
            func attr(_ name: String, of item: AXUIElement) -> CFTypeRef? {
                var value: CFTypeRef?
                return AXUIElementCopyAttributeValue(item, name as CFString, &value) == .success ? value : nil
            }
            func find(_ item: AXUIElement, depth: Int = 0) -> AXUIElement? {
                let role = attr(kAXRoleAttribute, of: item) as? String
                guard depth < 32, role != kAXTableRole else { return nil }
                if role == kAXButtonRole,
                    attr(kAXIdentifierAttribute, of: item) as? String == "document.yaml.save"
                        || (attr(kAXTitleAttribute, of: item) as? String) == "保存"
                {
                    return item
                }
                return (attr(kAXChildrenAttribute, of: item) as? [AXUIElement] ?? []).lazy.compactMap {
                    find($0, depth: depth + 1)
                }.first
            }
            try await wait("enabled original toolbar save button") {
                content.layoutSubtreeIfNeeded()
                guard let button = find(app) else { return false }
                return (attr(kAXEnabledAttribute, of: button) as? Bool) == true
            }
            guard let button = find(app) else { throw Failure("YAML save button disappeared") }
            _ = AXUIElementPerformAction(button, kAXPressAction as CFString)
        }

        let before = try await readBack(alpha, uid: tab.uid)
        guard before.resourceVersion == alphaBefore.resourceVersion, !before.before.contains(marker),
            !draft.canSubmit, draft.preview == nil
        else { throw Failure("unsaved YAML changed the server") }
        // The readback above yields to the desktop. Recheck focus immediately before
        // dispatching the two local key events, without queueing them behind unrelated events.
        if !panel.isKeyWindow || !NSApp.isActive {
            NSApp.activate(ignoringOtherApps: true)
            panel.makeKeyAndOrderFront(nil)
            try await wait("refocus Lab before save") { NSApp.isActive && panel.isKeyWindow }
        }
        try saveShortcut()
        try saveShortcut()
        try await wait("single shortcut commits") { draft.phase == "committed" }
        guard !draft.previewVisible, !draft.canSubmit,
            draft.preview?.before.contains(protectedValue) != true,
            draft.preview?.after.contains(protectedValue) != true,
            !draft.info.contains(protectedValue), rendered() === editor, isCurrentTab(),
            visibleWindows() == initialWindows, panel.attachedSheet == nil
        else { throw Failure("YAML shortcut consulted confirmation UI or replaced the editor") }
        try snapshot("yaml-direct-save")
        let alphaAfter = try await readBack(alpha, uid: tab.uid)
        let betaAfter = try await readBack(beta, uid: betaUID)
        guard alphaAfter.resourceVersion != alphaBefore.resourceVersion, alphaAfter.before.contains(marker),
            alphaAfter.before.contains(protectedValue), betaAfter.resourceVersion == betaBefore.resourceVersion,
            betaAfter.before == betaBefore.before, isCurrentTab()
        else { throw Failure("YAML commit did not read back the scoped change and preserved fields") }

        try await wait("editable original tab after commit") {
            rendered()?.isEditable == true && rendered()?.string.contains(marker) == true
        }
        guard let active = rendered(), active === editor else {
            throw Failure("committing YAML replaced the native editor")
        }
        let removal = (active.string as NSString).range(of: marker)
        guard removal.location != NSNotFound else { throw Failure("unified YAML fixture label was not rendered") }
        active.insertText("", replacementRange: removal)
        try await wait("second edit after successful commit") {
            model()?.hasDraft == true && model()?.canPreview == true
        }
        guard let restoration = model() else { throw Failure("missing YAML restoration") }
        try await pressSaveButton()
        try await wait("fixture restoration commit from button") { restoration.phase == "committed" }
        guard !restoration.previewVisible, !restoration.canSubmit, rendered() === editor, isCurrentTab(),
            panel.attachedSheet == nil
        else { throw Failure("YAML button required confirmation or replaced the editor") }
        let restored = try await readBack(alpha, uid: tab.uid)
        guard !restored.before.contains(marker), restored.before.contains(protectedValue), !w.needsQuitConfirmation
        else { throw Failure("unified YAML fixture was not restored") }
        try await wait("restored native YAML") {
            rendered() === editor && editor.isEditable && !editor.string.contains(marker)
        }

        // A failed commit must preserve the same source draft but retire the
        // receipt and prevent a repeated save with a stale resource version.
        let restoredLabels = (editor.string as NSString).range(of: field)
        guard restoredLabels.location != NSNotFound else { throw Failure("restored YAML fixture labels") }
        editor.insertText(marker, replacementRange: NSRange(location: NSMaxRange(restoredLabels), length: 0))
        try await wait("conflict draft") { model()?.canPreview == true }
        guard let conflict = model() else { throw Failure("missing conflict draft") }
        try w.simulateForCheck("write-conflict")
        try await Task.sleep(for: .milliseconds(180))
        try saveShortcut()
        try await wait("conflict retained") { conflict.phase == "draft" && conflict.outdated }
        guard conflict.hasDraft, conflict.yaml.contains(marker), !conflict.canPreview, !conflict.canSubmit,
            conflict.preview == nil, !conflict.previewVisible, rendered() === editor, isCurrentTab()
        else { throw Failure("failed save discarded a local draft or allowed replay") }
        try saveShortcut()
        try await Task.sleep(for: .milliseconds(180))
        let rejected = try await readBack(alpha, uid: tab.uid)
        guard rejected.resourceVersion == restored.resourceVersion, !rejected.before.contains(marker) else {
            throw Failure("conflicted save or retry mutated the server")
        }
        conflict.closeNow()
        print(
            "PASS one native YAML editor, direct typing, native command-S and save button, one-step commit, scope and conflict protection"
        )
    }
}
