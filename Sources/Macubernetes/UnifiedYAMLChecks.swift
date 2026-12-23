import AppKit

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
        guard let deployment = w.sessions[ai].catalog[.deployments]?.items.first(where: {
            $0.namespace == "default" && $0.name == "api-gateway"
        }) else { throw Failure("unified YAML fixture changed") }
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
        try await wait("default editor has folding gutters") { first.page?.source.lines.contains { $0.foldEnd != nil } == true }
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
        try await wait("first keystroke creates a draft") { model()?.hasDraft == true && model()?.canPreview == true }
        guard let draft = model(), let documentRevision = w.current?.currentDocument?.revision,
            rendered() === first, first.selectedRange().location == insertion.location + (marker as NSString).length,
            first.string == draft.yaml, draft.yaml.contains(protectedValue), draft.yaml.contains(marker),
            draft.version == alphaBefore.resourceVersion, draft.window == nil, isCurrentTab(),
            visibleWindows() == initialWindows, w.sessions[ai].documents.map(\.id) == tabOrder,
            w.needsQuitConfirmation
        else { throw Failure("first keystroke replaced the editor, cursor, or source version") }
        let text = draft.yaml
        try snapshot("yaml-direct-edit")
        try await wait("fold remains after typing in the same editor") { !first.folds.isEmpty }
        try snapshot("yaml-direct-folded")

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
        try await wait("return restores the unsaved draft") { rendered()?.isEditable == true && rendered()?.string == text }
        guard let editor = rendered(), isCurrentTab(), model() === draft, draft.hasDraft else {
            throw Failure("navigation lost the original document or draft")
        }

        func previewOnly() async throws {
            prepareSave(in: panel)
            try await wait("server preview") { draft.phase == "preview" && draft.previewVisible }
            let unchanged = try await readBack(alpha, uid: tab.uid)
            guard draft.preview?.after.contains("workbench-qa: unified") == true,
                draft.preview?.before.contains(protectedValue) == false,
                draft.preview?.after.contains(protectedValue) == false,
                unchanged.resourceVersion == alphaBefore.resourceVersion, !unchanged.before.contains(marker),
                unchanged.before.contains(protectedValue), draft.confirmation.isEmpty, !draft.canSubmit,
                rendered() === editor, isCurrentTab(), visibleWindows() == initialWindows
            else { throw Failure("YAML save skipped preview or replaced the native editor") }
        }
        try await previewOnly()
        try snapshot("yaml-direct-preview")
        draft.submit()
        guard draft.phase == "preview", !draft.canSubmit else {
            throw Failure("YAML submitted without the target confirmation")
        }
        draft.revise()
        try await wait("return from preview to same editor") { rendered() === editor && editor.isEditable }
        guard draft.yaml == text, editor.string == text, draft.hasDraft, draft.canPreview else {
            throw Failure("returning from preview lost the YAML draft")
        }

        try await previewOnly()
        draft.confirmation = draft.target
        guard draft.canSubmit else { throw Failure("explicit YAML confirmation was not accepted") }
        draft.submit()
        try await wait("confirmed Lab write") { draft.phase == "committed" }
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
        try await wait("second edit after successful commit") { model()?.hasDraft == true && model()?.canPreview == true }
        guard let restoration = model() else { throw Failure("missing YAML restoration") }
        prepareSave(in: panel)
        try await wait("fixture restoration preview") { restoration.phase == "preview" && restoration.previewVisible }
        guard !restoration.canSubmit, restoration.preview?.after.contains(marker) == false else {
            throw Failure("restoring the fixture skipped confirmation")
        }
        restoration.confirmation = restoration.target
        restoration.submit()
        try await wait("fixture restoration commit") { restoration.phase == "committed" }
        let restored = try await readBack(alpha, uid: tab.uid)
        guard !restored.before.contains(marker), restored.before.contains(protectedValue), !w.needsQuitConfirmation
        else { throw Failure("unified YAML fixture was not restored") }
        print("PASS one native YAML editor, direct typing, guarded refresh and close, scoped dry run and explicit commit")
    }
}
