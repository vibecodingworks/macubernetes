import AppKit
import ApplicationServices

extension AppDelegate {
    private func checkConfigMapEditing() async throws {
        let w = workspace
        guard qaMode, w.selection == "tunnel", w.sessions.count == 2,
            w.sessions.allSatisfy({ $0.profile.demo && $0.isOnline }), let rpc = w.rpc,
            let item = w.sessions[0].catalog[.configmaps]?.items.first(where: { $0.name == "api-gateway-settings" })
        else { throw Failure("ConfigMap Lab fixture") }
        func until(_ step: String, _ condition: () -> Bool) async throws {
            for _ in 0..<120 {
                if condition() { return }
                try await Task.sleep(for: .milliseconds(65))
            }
            throw Failure("ConfigMap · " + step)
        }
        let route = w.sessions[0].route
        let selected = w.sessions[0].selectedTab
        w.sessions[0].route = .configmaps
        w.sessions[0].open(item)
        guard let tab = w.sessions[0].currentDocument, tab.uid == item.uid else { throw Failure("ConfigMap tab") }
        defer {
            w.simulate(.normal)
            w.selection = "tunnel"
            w.sessions[0].closeTab(tab.id)
            w.sessions[0].selectedTab = selected
            w.sessions[0].route = route
        }
        try await until("initial GET") { w.sessions[0].currentDocument?.canEditYAML == true }
        guard let values = w.sessions[0].currentDocument?.configMap,
            values.text["region"] == "local", values.protected.contains("lab-token"),
            values.binary.contains("sample.bin"), values.text["lab-token"] == nil
        else { throw Failure("ConfigMap data view exposed protected values or omitted text") }
        try snapshot("configmap-keys")
        if AXIsProcessTrusted(), let window, let content = window.contentView {
            let app = AXUIElementCreateApplication(getpid())
            let policy = NSApp.activationPolicy()
            let origin = window.frame.origin
            defer {
                window.setFrameOrigin(origin)
                window.orderBack(nil)
                NSApp.setActivationPolicy(policy)
            }
            guard NSApp.setActivationPolicy(.regular) else { throw Failure("ConfigMap Lab activation") }
            window.center()
            window.orderFrontRegardless()
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            try await until("focus the Lab window") { NSApp.isActive && window.isKeyWindow }

            func attribute(_ name: String, _ element: AXUIElement) -> CFTypeRef? {
                var value: CFTypeRef?
                return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
            }
            func find(_ id: String, _ element: AXUIElement, depth: Int = 0) -> AXUIElement? {
                let role = attribute(kAXRoleAttribute, element) as? String
                guard depth < 32, role != kAXTableRole else { return nil }
                if role == kAXButtonRole,
                    attribute(kAXIdentifierAttribute, element) as? String == id
                        || [kAXTitleAttribute, kAXDescriptionAttribute].contains(where: {
                            (attribute($0, element) as? String) == "编辑 region"
                        })
                {
                    return element
                }
                return (attribute(kAXChildrenAttribute, element) as? [AXUIElement] ?? []).lazy.compactMap {
                    find(id, $0, depth: depth + 1)
                }.first
            }
            func valueEditor(_ view: NSView) -> NSTextView? {
                if let text = view as? NSTextView, text.isEditable, !text.isFieldEditor,
                    text.window === window, !text.isHiddenOrHasHiddenAncestor, text.string == "local"
                {
                    return text
                }
                return view.subviews.lazy.compactMap(valueEditor).first
            }
            try await until("find the region row pencil") {
                content.layoutSubtreeIfNeeded()
                return find("configmap.editKey.key:region", app) != nil
            }
            guard let pencil = find("configmap.editKey.key:region", app) else {
                throw Failure("ConfigMap row pencil disappeared before editing")
            }
            // SwiftUI can replace the accessibility element during the action.
            // Verify the visible editor instead of the status of the old element.
            _ = AXUIElementPerformAction(pencil, kAXPressAction as CFString)
            try await until("render the region value in the original window") {
                content.layoutSubtreeIfNeeded()
                return valueEditor(content) != nil && window.attachedSheet == nil
            }
            guard let opened = w.inlineChange(sessionID: w.selection, documentID: tab.id),
                opened.editsConfigMapData, opened.phase == "draft", !opened.hasDraft, opened.window == nil,
                window.attachedSheet == nil
            else { throw Failure("ConfigMap row pencil did not open a local editor in its list") }
            try snapshot("configmap-inline-open", content)
            opened.closeNow()
            print("PASS ConfigMap row pencil opens the value beside the other keys")
        }
        let beta = w.sessions[1].profile
        let listing = try await CatalogResponse.fetch(
            rpc, profile: beta, resource: "configmaps", namespace: item.namespace)
        guard let betaItem = listing.snapshot?.items.first(where: { $0.name == item.name }),
            betaItem.uid != item.uid
        else { throw Failure("ConfigMap Beta fixture") }
        let betaRoute = w.sessions[1].route
        let betaSelected = w.sessions[1].selectedTab
        w.sessions[1].route = .configmaps
        w.sessions[1].open(betaItem)
        guard let betaTab = w.sessions[1].currentDocument, betaTab.uid == betaItem.uid
        else { throw Failure("ConfigMap Beta tab") }
        defer {
            w.sessions[1].closeTab(betaTab.id)
            w.sessions[1].selectedTab = betaSelected
            w.sessions[1].route = betaRoute
        }
        let betaDocument = try await betaTab.read(beta, via: rpc)
        w.sessions[1].received(betaDocument, for: betaTab)
        guard let betaEditor = w.changeWindow(w.sessions[1], betaTab, .apply)
        else { throw Failure("ConfigMap Beta edit command") }
        defer { betaEditor.closeNow() }
        try await until("Beta draft") { betaEditor.phase == "draft" }
        let betaYAML = betaEditor.yaml

        let protectedValues = [
            "synthetic-data-canary", "synthetic-annotation-canary", "c3ludGhldGljLWJpbmFyeS1jYW5hcnk=",
        ]
        func hasFullConfigMap(_ yaml: String) -> Bool {
            yaml.contains("data:") && yaml.contains("binaryData:") && yaml.contains("lab-token:")
                && yaml.contains("sample.bin:") && protectedValues.allSatisfy { yaml.contains($0) }
        }
        func readEditable(
            _ profile: Profile, _ document: ResourceDocument, fullDocument: Bool = true
        ) async throws -> ChangeReply {
            let payload = try await profile.scopedPayload([
                "resource": "configmaps", "namespace": document.namespace, "name": document.name,
                "uid": document.uid, "action": "apply", "fullDocument": fullDocument,
            ])
            let reply = try await rpc.call("editDocument", payload, timeout: 12)
            return try JSONDecoder().decode(ChangeReply.self, from: Data(reply.utf8))
        }
        let alpha = w.sessions[0].profile
        let betaBefore = try await readEditable(beta, betaTab)
        guard betaBefore.state == "loaded", betaYAML == betaBefore.before, betaYAML.contains("region: local"),
            hasFullConfigMap(betaDocument.text), hasFullConfigMap(betaYAML)
        else { throw Failure("ConfigMap Beta editor initial state") }
        for restore in [false, true] {
            w.selection = "tunnel"
            let from = restore ? "region: staging" : "region: local"
            let to = restore ? "region: local" : "region: staging"
            let panel = window!
            guard let m = w.changeWindow(w.sessions[0], tab, .apply), m.window == nil, m.inlineDocumentID == tab.id
            else { throw Failure("ConfigMap inline edit command") }
            defer { m.closeNow() }
            try await until("render native YAML draft") {
                guard m.phase == "draft", w.current?.currentDocument?.id == tab.id,
                    let editor = YAMLTextView.inWindow(panel), editor.isEditable, editor.change != nil
                else { return false }
                return editor.string.utf8.elementsEqual(m.yaml.utf8) && editor.string.contains(from)
            }
            guard let editor = YAMLTextView.inWindow(panel), editor.isEditable, editor.window === window,
                w.current?.currentDocument?.id == tab.id,
                m.yaml.contains(from), hasFullConfigMap(m.yaml)
            else { throw Failure("ConfigMap editor omitted full YAML fields") }
            let range = (editor.string as NSString).range(of: from)
            guard range.location != NSNotFound else { throw Failure("ConfigMap value missing in native editor") }
            editor.insertText(to, replacementRange: range)
            guard m.hasDraft, m.canPreview, m.yaml.contains(to) else { throw Failure("ConfigMap typing") }
            if !restore {
                try await Task.sleep(for: .milliseconds(240))
                try snapshot("configmap-edit", panel.contentView)
            }
            w.selection = "direct"
            prepareSave(in: panel)
            guard m.phase == "draft", betaEditor.phase == "draft" else {
                throw Failure("ConfigMap shortcut crossed editors")
            }
            w.selection = "tunnel"
            if !restore {
                let allowedDraft = m.yaml
                m.yaml = allowedDraft.replacingOccurrences(of: protectedValues[0], with: "synthetic-blocked-change")
                prepareSave(in: panel)
                try await until("reject a protected value change") { m.phase == "draft" && !m.info.isEmpty }
                guard m.hasDraft, m.canPreview, m.preview == nil, !m.canSubmit,
                    m.yaml.contains("synthetic-blocked-change")
                else { throw Failure("ConfigMap edit allowed modification of a protected field") }
                m.yaml = allowedDraft

                try w.simulateForCheck("write-invalid")
                try await Task.sleep(for: .milliseconds(180))
                prepareSave(in: panel)
                try await until("preserve draft after server validation failure") {
                    m.phase == "draft" && !m.info.isEmpty
                }
                guard m.hasDraft, m.canPreview, m.yaml.contains(to), betaEditor.yaml == betaYAML,
                    m.preview == nil, !m.canSubmit
                else { throw Failure("ConfigMap validation rejected or changed the wrong draft") }
                w.simulate(.normal)
                try await Task.sleep(for: .milliseconds(180))
            }
            let before = try await readEditable(alpha, tab)
            guard before.state == "loaded", before.before.contains(from), !m.canSubmit, m.preview == nil
            else { throw Failure("ConfigMap draft changed the server before saving") }
            prepareSave(in: panel)
            prepareSave(in: panel)
            try await until("commit YAML") { m.phase == "committed" }
            guard !m.previewVisible, !m.canSubmit,
                protectedValues.allSatisfy({
                    m.preview?.before.contains($0) != true && m.preview?.after.contains($0) != true
                        && !m.info.contains($0)
                })
            else { throw Failure("ConfigMap save required confirmation or exposed protected values") }
            if !restore {
                try await until("return to YAML") {
                    YAMLTextView.inWindow(panel)?.isEditable == true
                        && YAMLTextView.inWindow(panel)?.string.contains(to) == true
                }
                try snapshot("configmap-save", panel.contentView)
            }
            let after = try await readEditable(alpha, tab)
            guard after.state == "loaded", after.resourceVersion != before.resourceVersion,
                after.before.contains(to), !after.before.contains(from), hasFullConfigMap(after.before)
            else { throw Failure("ConfigMap save readback") }
            let betaAfter = try await readEditable(beta, betaTab)
            guard betaEditor.phase == "draft", betaEditor.yaml == betaYAML,
                betaAfter.resourceVersion == betaBefore.resourceVersion, betaAfter.before == betaBefore.before
            else { throw Failure("ConfigMap edit crossed instances or windows") }
            w.selection = "tunnel"
            try await until("refresh the saved YAML") {
                w.sessions[0].documents.first(where: { $0.id == tab.id })?.canEditYAML == true
            }
        }
        let text = "first line\n空行后保留换行\n\n"
        for value in [text, "local"] {
            guard
                let m = w.changeWindow(
                    w.sessions[0], tab, .apply, configMapData: true, configMapKey: "region"),
                m.window == nil, m.inlineDocumentID == tab.id
            else { throw Failure("ConfigMap inline key edit command") }
            defer { m.closeNow() }
            try await until("start a key draft") { m.phase == "draft" }
            guard let i = m.configMapDraft?.entries.firstIndex(where: { $0.key == "region" }),
                !m.hasDraft, m.configMapDraft?.entries[i].value == (value == text ? "local" : text)
            else { throw Failure("ConfigMap key draft initialization") }
            m.configMapDraft?.entries[i].value = value
            guard m.hasDraft, m.canPreview else { throw Failure("ConfigMap key draft not saveable") }
            if value == text {
                try await Task.sleep(for: .milliseconds(210))
                try snapshot("configmap-data-edit", window?.contentView)
            }
            let before = try await readEditable(alpha, tab, fullDocument: false)
            guard before.configMap?.text["region"] == (value == text ? "local" : text),
                !m.canSubmit, m.preview == nil
            else { throw Failure("ConfigMap key draft changed the server before saving") }
            prepareSave(in: window!)
            prepareSave(in: window!)
            try await until("commit the key draft") { m.phase == "committed" }
            guard !m.previewVisible, !m.canSubmit,
                protectedValues.allSatisfy({
                    m.preview?.before.contains($0) != true && m.preview?.after.contains($0) != true
                        && !m.info.contains($0)
                })
            else { throw Failure("ConfigMap key save required confirmation or exposed protected values") }
            try await until("read back the saved key") {
                w.sessions[0].currentDocument?.configMap?.text["region"] == value
            }
        }
        print(
            "PASS ConfigMap key-value and full YAML in the original tab, protected fields rejected on write, multiline readback and restore"
        )
    }

    func checkChanges() async throws {
        let w = workspace
        guard qaMode, w.sessions.count == 2, w.sessions.allSatisfy({ $0.profile.demo }),
            let client = w.rpc,
            let doc = w.sessions[0].documents.first(where: { $0.resource == "deployments" }),
            doc.name == "api-gateway", doc.namespace == "default"
        else { throw Failure("isolated mutation lab") }
        try await checkConfigMapEditing()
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
        guard reveal.error.isEmpty, reveal.keys?.isEmpty == false, reveal.values == nil else {
            throw Failure("synthetic Secret key list")
        }
        try await Task.sleep(for: .milliseconds(200))
        try snapshot("metadata")
        w.sessions[0].route = .pods
        print("PASS Helm release history, Secret metadata and key inventory")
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
        func refresh(_ index: Int, _ id: UUID) async throws {
            guard let source = w.sessions[index].documents.first(where: { $0.id == id }) else {
                throw Failure("change source tab missing")
            }
            let reply = try await source.read(w.sessions[index].profile, via: client)
            guard reply.error.isEmpty else { throw Failure("change source readback") }
            w.sessions[index].received(reply, for: source)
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
        // Hold a real pre-write GET until the commit has lost its response.
        guard let tabIndex = w.sessions[0].documents.firstIndex(where: { $0.id == doc.id }) else {
            throw Failure("missing Deployment before refresh")
        }
        w.sessions[0].documents[tabIndex].request()
        let earlier = w.sessions[0].documents[tabIndex]
        let delayed = try await earlier.read(p, via: client)
        guard delayed.error.isEmpty, !delayed.text.isEmpty else { throw Failure("pre-write GET") }
        w.simulate(.unknown)
        try await Task.sleep(for: .milliseconds(160))
        guard !w.needsQuitConfirmation else { throw Failure("draft blocked quit") }
        first.submit()
        first.submit()
        let generation = w.sessions[0].generation
        w.requestConnection("tunnel")
        guard let firstPanel = first.window, !first.windowShouldClose(firstPanel),
            w.sessions[0].generation == generation,
            w.connectionWarning("重新连接", affecting: { $0.id == "tunnel" })?.buttons.count == 1,
            applicationShouldTerminate(NSApp) == .terminateCancel
        else {
            throw Failure("quit during workload submission")
        }
        try await wait(first, "ambiguous")
        w.sessions[0].received(delayed, for: earlier)
        guard let frozen = w.sessions[0].documents.first(where: { $0.id == doc.id }),
            frozen.revision != earlier.revision, frozen.fromEarlierConnection, !frozen.requestPending,
            !frozen.canEditYAML, frozen.loaded == earlier.loaded, frozen.body == earlier.body
        else { throw Failure("late GET re-enabled a document with an uncertain write") }
        print("PASS pre-write GET discarded after lost response, YAML frozen pending explicit review")
        w.pause("tunnel")
        guard !first.canSubmit, w.needsQuitConfirmation, !first.windowShouldClose(firstPanel),
            w.sessions[0].generation == generation, first.preview != nil,
            w.connectionWarning("断开连接", affecting: { $0.id == "tunnel" })?.buttons.count == 2
        else {
            throw Failure("unsafe replay or quit")
        }
        try await Task.sleep(for: .milliseconds(180))
        try snapshot("unknown", first.window?.contentView)
        guard let height = first.window?.contentView?.bounds.height, height <= 640 else {
            throw Failure("unexpected resize")
        }
        w.simulate(.normal)
        first.check()
        try await wait(first, "verified")
        guard !w.needsQuitConfirmation else { throw Failure("workload verification blocked quit") }
        first.validate([])
        guard first.phase == "verified", first.preview == nil, first.initial.isEmpty, !first.awaitingResult,
            first.confirmation.isEmpty, !first.canSubmit, !w.needsQuitConfirmation
        else { throw Failure("lost outcome or retained contents after verification") }
        try await Task.sleep(for: .milliseconds(160))
        try snapshot("verified-disconnected", first.window?.contentView)
        print("PASS verified write retained its status after disconnection, diff and receipt purged")
        first.window?.close()
        let other = try await doc.read(w.sessions[1].profile, via: client)
        guard !other.error.isEmpty else { throw Failure("UID separation") }
        w.selection = "tunnel"
        try await refresh(0, doc.id)
        w.sessions[0].route = .deployments
        w.sessions[0].catalog[.deployments, default: CatalogListing()].search = "api-gateway"
        w.sessions[0].selectedTab = doc.id
        let apply = try open(.apply)
        try await wait(apply, "draft")
        guard apply.yaml.contains("replicas: 4") else { throw Failure("scale readback") }
        try await Task.sleep(for: .milliseconds(500))
        let editorWindow = window!
        guard apply.window == nil, apply.inlineDocumentID == doc.id,
            let editor = YAMLTextView.inWindow(editorWindow), editor.isEditable, editor.window === window
        else { throw Failure("workload inline YAML editor") }
        let deploymentCanary = "synthetic-deployment-env-canary"
        guard apply.yaml.contains("image:"), apply.yaml.contains("DEPLOYMENT_PRIVATE_FIXTURE"),
            apply.yaml.contains(deploymentCanary)
        else { throw Failure("Deployment full YAML omitted image or env") }
        try snapshot("yaml-edit", editorWindow.contentView)
        try snapshot("deployment-edit", editorWindow.contentView)
        let invalid = try await YAMLDiagnostic.check("kind: Pod\nkind: Service\n", via: client)
        let valid = try await YAMLDiagnostic.check(apply.yaml, via: client)
        guard invalid.line > 0, !invalid.message.isEmpty, valid.message.isEmpty else {
            throw Failure("local syntax feedback")
        }
        print("PASS local YAML lint and duplicate key feedback")
        editor.insertText("replicas: 2", replacementRange: (editor.string as NSString).range(of: "replicas: 4"))
        guard apply.hasDraft, apply.canPreview, w.current?.currentDocument?.id == doc.id else {
            throw Failure("Deployment edit lost the current tab")
        }
        let oldRevision = w.sessions[0].catalog[.deployments]?.revision
        prepareSave(in: editorWindow)
        prepareSave(in: editorWindow)
        try await wait(apply, "committed")
        guard !apply.previewVisible, !apply.canSubmit, !apply.info.contains(deploymentCanary),
            apply.preview?.before.contains(deploymentCanary) != true,
            apply.preview?.after.contains(deploymentCanary) != true,
            let unchangedEditor = YAMLTextView.inWindow(editorWindow), unchangedEditor === editor
        else { throw Failure("Deployment save opened confirmation or replaced the editor") }
        try await Task.sleep(for: .milliseconds(200))
        try snapshot("deployment-save", editorWindow.contentView)
        apply.closeNow()
        // The resource list reloads when navigated to, while the saved YAML tab stays open.
        w.sessions[0].selectedTab = nil
        for _ in 0..<40 {
            if let listing = w.sessions[0].catalog[.deployments], listing.revision != oldRevision,
                listing.search == "api-gateway", listing.filtered.count == 1
            {
                break
            }
            try await Task.sleep(for: .milliseconds(80))
        }
        guard let listing = w.sessions[0].catalog[.deployments], listing.revision != oldRevision,
            listing.search == "api-gateway",
            listing.filtered.count == 1
        else { throw Failure("catalog reload preserving filter") }
        w.sessions[0].catalog[.deployments]?.search = ""
        w.sessions[0].route = .pods
        try await refresh(0, doc.id)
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

        // The Go session can reconnect without a new Swift subscription generation.
        // An interrupted receipt must keep its warning without touching a replacement tab.
        let interrupted = try open(.restart)
        interrupted.prepare()
        try await wait(interrupted, "preview")
        interrupted.confirmation = interrupted.target
        w.simulate(.unknown)
        try await Task.sleep(for: .milliseconds(180))
        interrupted.submit()
        try await wait(interrupted, "ambiguous")
        w.simulate(.normal)
        let revision = w.sessions[0].catalog[.deployments]?.revision
        var reconnected = w.sessions[0]
        reconnected.state = "retrying"
        reconnected.state = "online"
        interrupted.check()
        interrupted.validate([reconnected])
        await Task.yield()
        guard let panel = interrupted.window, interrupted.phase == "invalid", interrupted.preview == nil,
            interrupted.awaitingResult, !interrupted.windowShouldClose(panel),
            applicationShouldTerminate(NSApp) == .terminateCancel,
            w.sessions[0].catalog[.deployments]?.revision == revision
        else { throw Failure("pending outcome lost on reconnect") }
        try await Task.sleep(for: .milliseconds(160))
        try snapshot("manual-check", panel.contentView)
        panel.close()
        try await refresh(0, doc.id)
        print("PASS workload close and quit guards survive connection replacement and receipt removal")

        // Both editors target default/api-gateway. Only Alpha loses GET access.
        let beta = try await CatalogResponse.fetch(
            client, profile: w.sessions[1].profile, resource: doc.resource, namespace: doc.namespace)
        guard let item = beta.snapshot?.items.first(where: { $0.name == doc.name }) else {
            throw Failure("missing Beta Deployment")
        }
        let tab = ResourceDocument(
            resource: doc.resource, namespace: item.namespace, name: item.name, uid: item.uid, isLog: false)
        w.sessions[1].documents.append(tab)
        defer { w.sessions[1].closeTab(tab.id) }
        try await refresh(1, tab.id)
        guard w.changeWindow(w.sessions[1], doc, .apply) == nil,
            let betaDoc = w.sessions[1].documents.first(where: { $0.id == tab.id }),
            let healthy = w.changeWindow(w.sessions[1], betaDoc, .apply)
        else { throw Failure("cross-instance editor routing") }
        w.alertText = nil
        defer { healthy.closeNow() }
        try await wait(healthy, "draft")
        let alpha = try open(.apply)
        defer {
            alpha.closeNow()
            w.simulate(.normal)
            w.selection = "tunnel"
        }
        try await wait(alpha, "draft")
        alpha.yaml = alpha.yaml.replacingOccurrences(of: "replicas: 2", with: "replicas: 3")
        guard alpha.canPreview else { throw Failure("missing scoped YAML draft") }
        w.selection = "direct"
        try w.simulateForCheck("write-forbidden")
        try await Task.sleep(for: .milliseconds(180))
        alpha.prepare()
        try await wait(alpha, "draft")
        guard alpha.hasDraft, alpha.canPreview, alpha.info.contains("403") else {
            throw Failure("PATCH denial cleared readable YAML")
        }
        try w.simulateForCheck("document-forbidden")
        try await Task.sleep(for: .milliseconds(180))
        alpha.prepare()
        try await wait(alpha, "invalid")
        guard !alpha.canPreview, !alpha.hasDraft, alpha.yaml.isEmpty, alpha.initial.isEmpty,
            alpha.preview == nil, !w.needsQuitConfirmation, w.sessions[0].isOnline,
            w.sessions[0].documents.contains(where: { $0.id == doc.id && $0.stage == "rbac" && $0.body.isEmpty }),
            w.sessions[0].documents.contains(where: { $0.isLog && !$0.body.isEmpty }),
            healthy.phase == "draft", !healthy.yaml.isEmpty, healthy.profile.id == "direct"
        else { throw Failure("scoped YAML read revocation") }
        try await Task.sleep(for: .milliseconds(160))
        w.selection = "tunnel"
        w.sessions[0].selectedTab = doc.id
        try await Task.sleep(for: .milliseconds(160))
        try snapshot("access-revoked", window.contentView)
        print(
            "PASS simultaneous Alpha/Beta editors, stale tab rejection, PATCH vs GET denial and scoped YAML purge")
    }
}
