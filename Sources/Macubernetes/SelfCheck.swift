import AppKit
import Darwin

extension AppDelegate {
    private func checkTitlebar() throws {
        guard let panel = window as? WorkspaceWindow else { throw Failure("workspace window") }
        panel.contentView?.layoutSubtreeIfNeeded()
        // Hit-test the Lab window without sending clicks to controls or moving the window onscreen.
        func matches(_ x: CGFloat, _ top: CGFloat = 24, clicks: Int = 2) -> Bool {
            let point = NSPoint(x: x, y: panel.frame.height - top)
            let event = NSEvent.mouseEvent(
                with: .leftMouseDown, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                context: nil, eventNumber: 1, clickCount: clicks, pressure: 1)
            return event.map(panel.isTitlebarDoubleClick) ?? false
        }
        let nav = workspace.layout.navWidth
        let gap = panel.frame.width - 200
        guard matches(120), matches(gap), matches(gap, 42), !matches(gap, clicks: 1),
            !matches(nav - 27), !matches(nav + 33), !matches(gap, 72)
        else { throw Failure("titlebar double-click hit testing") }
        print("PASS titlebar double-click areas exclude controls, single clicks and content")
    }

    // Render this application's own view only. No screen capture permission or user data.
    func snapshot(_ name: String, _ source: NSView? = nil, terminalBackground: NSColor? = nil) throws {
        guard let folder = ProcessInfo.processInfo.environment["KH_TEST_IMAGES"],
            let view = source ?? window.contentView
        else { return }
        view.layoutSubtreeIfNeeded()
        view.displayIfNeeded()
        let bitmap: NSBitmapImageRep
        if let terminalBackground {
            // SwiftTerm paints its background on a CALayer, which cacheDisplay omits.
            // Capture the glyphs at 2x and draw the terminal's own color behind them.
            let size = view.bounds.size
            guard
                let pixels = NSBitmapImageRep(
                    bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2), pixelsHigh: Int(size.height * 2),
                    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
                )
            else { throw Failure("terminal bitmap") }
            pixels.size = size
            view.cacheDisplay(in: view.bounds, to: pixels)
            guard let context = NSGraphicsContext(bitmapImageRep: pixels)?.cgContext else {
                throw Failure("terminal graphics context")
            }
            context.setBlendMode(.destinationOver)
            context.setFillColor(terminalBackground.cgColor)
            context.fill(context.boundingBoxOfClipPath)
            bitmap = pixels
        } else {
            guard let pixels = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
                throw Failure("bitmap")
            }
            view.cacheDisplay(in: view.bounds, to: pixels)
            bitmap = pixels
        }
        guard let data = bitmap.representation(using: .png, properties: [:]) else { throw Failure("PNG encoding") }
        try data.write(to: URL(fileURLWithPath: folder).appendingPathComponent(name + ".png"))
    }
    func runQA() async {
        let w = workspace
        func until(_ name: String, _ seconds: Double = 16, _ condition: () -> Bool) async throws {
            let t = Date()
            while !condition() {
                if Date().timeIntervalSince(t) > seconds {
                    throw Failure("timeout " + name + " " + w.status + " " + w.labStatus)
                }
                try await Task.sleep(for: .milliseconds(80))
            }
            print("PASS", name, Int(Date().timeIntervalSince(t) * 1000), "ms")
        }
        do {
            try await until("dual cluster") {
                w.sessions.count == 2 && w.sessions.allSatisfy { $0.isOnline && !$0.pods.isEmpty }
            }
            var resume = w.sessions[1]
            resume.state = "retrying"
            resume.retryDate = Date().addingTimeInterval(30)
            guard !ResumeObserver.eligible(resume) else { throw Failure("retry lab on path change") }
            resume.profile.demo = false
            guard ResumeObserver.eligible(resume) else { throw Failure("retry after wake") }
            for status in ["paused", "blocked", "online", "connecting", "engine"] {
                resume.state = status
                guard !ResumeObserver.eligible(resume) else { throw Failure("invalid wake retry") }
            }
            print("PASS wake retry eligibility")
            var sample = w.sessions[1]
            sample.route = .events
            sample.showDock = true
            sample.profile.file = "should-never-be-stored"
            var layout = WorkspaceLayout()
            guard layout.storageExpanded && Route.storage.prefix(2).elementsEqual([.configmaps, .secrets]) else {
                throw Failure("config/secrets navigation")
            }
            layout.storageExpanded = false
            layout.navWidth = 1200
            let encoded = try layout.encoded([sample], selection: sample.id)
            let restored = WorkspaceLayout.decode(encoded)
            let pane = restored.restoring(w.sessions[1])
            guard !restored.storageExpanded, restored.last == sample.id, restored.navWidth == 285, pane.showDock,
                pane.route == .events,
                !String(decoding: encoded, as: UTF8.self).contains(sample.profile.file),
                w.orderedInstances == ["tunnel", "direct"]
            else { throw Failure("workspace layout") }
            print("PASS layout isolation and instance order")
            try await Task.sleep(for: .milliseconds(700))
            window.appearance = NSAppearance(named: .aqua)
            try await Task.sleep(for: .milliseconds(400))
            try snapshot("online")
            try checkTitlebar()
            guard let item = NSApp.mainMenu?.items.first?.submenu?.items.first(where: { $0.keyEquivalent == "," }),
                item.keyEquivalentModifierMask == .command, let action = item.action,
                NSApp.sendAction(action, to: item.target, from: item), preferences.window.isVisible
            else {
                throw Failure("settings shortcut")
            }
            let prefs = preferences.window
            openPreferences()
            guard prefs === preferences.window else { throw Failure("duplicate settings window") }
            try await preferences.checkTabs { try snapshot($0, $1) }
            prefs.close()
            print("PASS native Settings menu, command-comma, one window and four toolbar pages")
            try await checkGrid()
            try await checkPodMenu()
            let ids = w.sessions.map(\.id)
            guard ids.count == 2, w.folders.folders.isEmpty else { throw Failure("flat default") }
            let group = try w.folders.create("Test")
            for id in ids { w.folders.move(id, to: group) }
            try w.folders.rename(group, to: "Development")
            try await Task.sleep(for: .milliseconds(250))
            try snapshot("folder")
            guard ids.allSatisfy({ w.folders.folderID(for: $0) == group }) else {
                throw Failure("folder move")
            }
            w.folders.remove(group)
            guard ids == w.sessions.map(\.id), ids.allSatisfy({ w.folders.folderID(for: $0) == nil }),
                w.sessions.allSatisfy({ $0.isOnline })
            else { throw Failure("folder removal") }
            print("PASS flat list, custom folder with both instances, rename and ungroup")
            window.appearance = NSAppearance(named: .darkAqua)
            try await Task.sleep(for: .milliseconds(450))
            try snapshot("dark")
            w.sessions[0].showInspector = false
            w.sessions[0].showDock = true
            try await Task.sleep(for: .milliseconds(250))
            try snapshot("console")
            w.sessions[0].showInspector = true
            w.sessions[0].showDock = false
            window.appearance = NSAppearance(named: .aqua)
            w.sessions[0].route = .nodes
            try await until("independent nodes") { w.current?.directory[.nodes]?.items.count == 5 }
            try await Task.sleep(for: .milliseconds(200))
            try snapshot("nodes")
            try await checkNodeShell()
            try await checkNodeTerminal()
            w.sessions[0].route = .groups
            try await until("independent namespaces") {
                w.current?.directory[.groups]?.items.contains(where: { $0.name == "sandbox" }) == true
            }
            w.sessions[0].route = .pods
            try await checkPodNamespaceSelection()
            try await checkPodUsage()
            try await checkReading()
            try await checkYAMLFolding()
            try await checkCatalogNamespaces()
            try await checkCustomResources()
            try await checkUnifiedYAMLEditing()
            try await checkPodEditing()
            try await checkChanges()
            try await checkSecretReveal()
            try await checkOpaque()
            try await checkInstanceTerminal()
            let tunnel = w.sessions[0].profile
            guard let client = w.rpc else { throw Failure("rpc") }
            let contexts = try await client.call("inspect", tunnel.payload, timeout: 5)
            let list = try JSONDecoder().decode([ClusterInfo].self, from: Data(contexts.utf8))
            guard list.count == 2 else { throw Failure("expected two contexts") }
            let result = try await client.call("test", tunnel.payload, timeout: 26)
            let verdict = try JSONDecoder().decode(Event.self, from: Data(result.utf8))
            guard verdict.state == "online" else { throw Failure("test connection") }
            try checkContextSelection()
            print("PASS inspect + independent test", verdict.version)
            var imported = tunnel
            imported.id = UUID().uuidString
            imported.demo = false
            imported.name = "Isolated"
            imported.namespace = "default"
            guard let sandbox = SelfCheckPaths.sandbox else { throw Failure("disposable HOME") }
            let localFile = sandbox.appendingPathComponent(".kube/config")
            let bytes = try Data(contentsOf: URL(fileURLWithPath: tunnel.file))
            try bytes.write(to: localFile)
            let localText = String(decoding: bytes, as: UTF8.self)
            let detected = try await client.call("discover", "{}", timeout: 6)
            let files = try JSONDecoder().decode([DiscoveredFile].self, from: Data(detected.utf8))
            guard files.count == 1, files.first?.contexts == 2, files.first?.file == localFile.path else {
                throw Failure("discovery or HOME isolation")
            }
            print("PASS read-only discovery")
            imported.file = "managed://draft"
            try await w.saveDraft(imported, contents: localText)
            guard let active = w.current?.profile, let id = active.managedID,
                try await ConfigVault.shared.read(id) == localText,
                !active.payload.contains("synthetic-lab-token")
            else { throw Failure("vault or profile isolation") }
            try await until("profile import and single namespace") {
                w.current?.id == imported.id && w.current?.isOnline == true
                    && w.current?.pods.allSatisfy { $0.namespace == "default" } == true
                    && w.current?.pods.isEmpty == false
            }
            guard let scopedIndex = w.index else { throw Failure("managed CRD pin instance") }
            w.sessions[scopedIndex].route = .customresourcedefinitions
            let widgetName = "widgets.lab.example.invalid"
            try await until("namespace-limited CRD discovery") {
                w.current?.catalog[.customresourcedefinitions]?.items.contains(where: { $0.name == widgetName })
                    == true
            }
            guard let session = w.current,
                let widget = session.catalog[.customresourcedefinitions]?.items.first(where: {
                    $0.name == widgetName
                }),
                let definition = session.currentCustomDefinition(name: widget.name, uid: widget.uid)
            else { throw Failure("managed CRD definition") }
            w.toggleCustomResourcePin(definition)
            w.openCustomResourcePin(widgetName, in: imported.id)
            try await until("namespace-limited pinned CRD list") {
                w.current?.customResources?.items.map(\.namespace) == ["default"]
            }
            w.sessions[scopedIndex].route = .pods
            print("PASS pinned CRD follows the saved connection namespace")
            let nsReply = try await client.call(
                "namespaces", try await active.runtimePayload(), timeout: 12)
            guard nsReply.contains("sandbox") else { throw Failure("managed namespace read") }
            guard let pod = w.current?.pods.first else { throw Failure("managed Pod") }
            let managedDoc = ResourceDocument(
                resource: "pods", namespace: pod.namespace, name: pod.name, uid: pod.uid, isLog: false)
            let reply = try await managedDoc.read(active, via: client)
            guard reply.error.isEmpty, reply.text.contains("kind: Pod"), !reply.text.contains("synthetic-lab-token")
            else { throw Failure("managed document read") }
            print("PASS nested request using the independent encrypted profile")
            let unsafe = localText.replacingOccurrences(of: "https://", with: "http://")
            guard unsafe != localText else { throw Failure("missing HTTPS fixture") }
            do {
                try await w.saveDraft(active, contents: unsafe)
                throw Failure("unsafe profile replaced active vault")
            } catch let problem as Failure where problem.localizedDescription.contains("HTTPS") {}
            let unnamedAccount = """
                apiVersion: v1
                kind: Config
                current-context: tunnel-lab
                clusters:
                - name: lab
                  cluster: {server: https://api.macubernetes.invalid:6443}
                users:
                - name: ""
                  user: {token: synthetic-lab-token}
                - name: lab-user
                  user: {token: synthetic-lab-token}
                contexts:
                - name: tunnel-lab
                  context: {cluster: lab}
                - name: direct-lab
                  context: {cluster: lab, user: lab-user}
                """
            do {
                try await w.saveDraft(active, contents: unnamedAccount)
                throw Failure("unnamed account replaced active vault")
            } catch let problem as Failure where problem.localizedDescription.contains("空名称用户") {}
            var wrongOptions = active
            wrongOptions.target = "invalid:65536"
            guard (try? await w.saveDraft(wrongOptions, contents: localText)) == nil,
                w.current?.profile == active, w.current?.isOnline == true,
                try await ConfigVault.shared.read(id) == localText
            else { throw Failure("invalid options replaced active connection") }
            print("PASS offline validation preserved the active vault after insecure API and invalid SSH edits")
            print("PASS ambiguous unnamed user rejected before saving, original encrypted profile still online")
            var modified = active
            modified.name = "Private copy"
            let changed = localText + "\n"
            try await w.saveDraft(modified, contents: changed)
            try await until("managed config update") {
                w.current?.id == modified.id && w.current?.isOnline == true
            }
            guard let replacement = w.current?.profile, let newID = replacement.managedID, newID != id,
                try await ConfigVault.shared.read(newID) == changed
            else { throw Failure("vault update") }
            await w.remove(replacement)
            try await Task.sleep(for: .milliseconds(180))
            guard (try? await ConfigVault.shared.read(id)) == nil,
                (try? await ConfigVault.shared.read(newID)) == nil, try Data(contentsOf: localFile) == bytes,
                !w.isCustomResourcePinned(widgetName, in: imported.id)
            else { throw Failure("managed delete or config changed") }
            print("PASS independent encrypted copy, edit, deletion and original config preserved")
            try await checkCredentialRotation(sandbox, imported, bytes)
            w.selection = "tunnel"
            w.editing = Profile()
            try await Task.sleep(for: .milliseconds(550))
            guard let sheet = window.attachedSheet?.contentView else { throw Failure("add sheet") }
            try snapshot("add", sheet)
            func editor(_ root: NSView) -> NSTextView? {
                if root.identifier?.rawValue == "kubeconfig.input" { return root as? NSTextView }
                for child in root.subviews { if let t = editor(child) { return t } }
                return nil
            }
            guard let t = editor(sheet) else { throw Failure("kubeconfig input") }
            var parsed: Profile?
            var rejected = false
            w.inspectObserver = { profile, names in
                if names.count == 2 { parsed = profile }
                if names.isEmpty { rejected = true }
            }
            // Partial editing keeps the field open. A rejected whole-file paste must revoke
            // the previous inspection and leave the field available for a valid replacement.
            t.insertText("#", replacementRange: NSRange(location: 0, length: 0))
            t.insertText("\n" + localText, replacementRange: NSRange(location: 1, length: 0))
            try await until("inline config inspection") { parsed != nil }
            let range = NSRange(location: 0, length: (t.string as NSString).length)
            let oversized = String(repeating: "x", count: Profile.kubeconfigLimit + 1)
            guard !t.shouldChangeText(in: range, replacementString: oversized), rejected,
                (t.string as NSString).length == range.length
            else { throw Failure("oversized replacement reused the previous kubeconfig") }
            rejected = false
            let append = NSRange(location: range.length, length: 0)
            let full = String(oversized.dropLast())
            guard !t.shouldChangeText(in: append, replacementString: full), rejected,
                t.shouldChangeText(in: range, replacementString: full)
            else { throw Failure("kubeconfig size limit must include existing content") }
            parsed = nil
            t.insertText(localText, replacementRange: range)
            try await until("paste and automatic context selection") {
                parsed?.context == list.first?.name && parsed?.baseDir == nil && parsed?.managedID == "draft"
            }
            try await Task.sleep(for: .milliseconds(400))
            guard editor(sheet) == nil else { throw Failure("full paste should collapse the source") }
            try snapshot("add-imported", sheet)
            w.editing = nil
            try await Task.sleep(for: .milliseconds(450))
            parsed = nil
            var legacy = imported
            legacy.file = localFile.path
            legacy.context = "direct-lab"
            legacy.namespace = "platform"
            w.editing = legacy
            try await until("local file import preserves existing context and relative paths") {
                parsed?.context == legacy.context && parsed?.namespace == legacy.namespace
                    && parsed?.baseDir == localFile.deletingLastPathComponent().path && parsed?.managedID == "draft"
            }
            w.editing = nil
            try await Task.sleep(for: .milliseconds(400))
            parsed = nil
            legacy.context = "missing"
            w.editing = legacy
            try await until("missing context requires explicit selection") { parsed?.context == "missing" }
            try await Task.sleep(for: .milliseconds(350))
            if let sheet = window.attachedSheet?.contentView { try snapshot("missing-context", sheet) }
            w.editing = nil
            try await Task.sleep(for: .milliseconds(400))
            parsed = nil
            let ambiguousFile = sandbox.appendingPathComponent("unnamed-user.yaml")
            try Data(unnamedAccount.utf8).write(to: ambiguousFile)
            w.editing = Profile(file: ambiguousFile.path)
            try await until("unnamed account in imported configuration") { parsed?.context == "tunnel-lab" }
            try await Task.sleep(for: .milliseconds(350))
            guard let warning = window.attachedSheet?.contentView else { throw Failure("identity warning") }
            try snapshot("unnamed-user", warning)
            w.inspectObserver = nil
            w.editing = nil
            guard try Data(contentsOf: localFile) == bytes, w.sessions.count == 2 else {
                throw Failure("cancelled import changed a connection")
            }
            try await checkConnectionStore(sandbox, imported, localText)
            print("PASS local import, paste, cancellation and atomic metadata replacement")
            try await Task.sleep(for: .milliseconds(450))
            w.editing = tunnel
            try await Task.sleep(for: .milliseconds(750))
            if let sheet = window.attachedSheet?.contentView { try snapshot("settings", sheet) }
            w.editing = nil
            try await Task.sleep(for: .milliseconds(350))
            guard let shell = w.openTerminal(w.sessions[0]), let secondShell = w.openTerminal(w.sessions[1]) else {
                throw Failure("terminals before stall")
            }
            try await until("two instance terminals before stall") {
                shell.phase == .running && secondShell.phase == .running
            }
            let streams = try await checkStreams()
            let beforeStall = w.sessions[0]
            let stalledAt = ProcessInfo.processInfo.systemUptime
            w.simulate(.blackhole)
            try await until("stale within 15s", 15) { w.sessions[0].stale && w.sessions[0].offline }
            try await Task.sleep(for: .milliseconds(150))
            try snapshot("offline")
            guard streams.0.phase == .ended, streams.1.phase == .ended, streams.2.phase == .running else {
                throw Failure("offline shell or forwarding not isolated")
            }
            guard shell.phase == .ended, secondShell.phase == .running else {
                throw Failure("instance shell not scoped to connection")
            }
            secondShell.shell.sendInput("print -r -- MACU''ALIVE\r")
            try await until("unaffected instance terminal during stall") {
                secondShell.shell.screenContains("MACUALIVE")
            }
            shell.window?.close()
            secondShell.window?.close()
            try await checkForward(streams.2)
            for stream in [streams.0, streams.1, streams.2] { stream.close() }
            guard w.streams.isEmpty else { throw Failure("terminal and port forwarding cleanup") }
            print("PASS isolated terminal and forwarding cancellation on API stall")
            guard let tab = w.sessions[0].documents.first(where: { $0.isLog }) else {
                throw Failure("missing frozen tab")
            }
            w.sessions[0].selectedTab = tab.id
            try await Task.sleep(for: .milliseconds(160))
            guard w.current?.currentDocument?.body.contains("previous") == true else {
                throw Failure("offline logs")
            }
            try snapshot("frozen")
            w.sessions[0].selectedTab = nil
            print("PASS offline log revisit")
            w.sessions[0].search = "api-gateway"
            guard
                !w.sessions[0].filtered.isEmpty && w.sessions[0].filtered.count < w.sessions[0].pods.count
            else {
                throw Failure("offline filtering")
            }
            w.sessions[0].search = ""
            print("PASS offline filtering")
            let directStamp = w.sessions[1].updated
            try await until("other live while API hangs", 8) {
                w.sessions[1].isOnline && w.sessions[1].updated != directStamp
            }
            var timings = [Double]()
            for _ in 0..<30 {
                w.selection = "tunnel"
                try await Task.sleep(for: .milliseconds(22))
                let start = ProcessInfo.processInfo.systemUptime
                w.selection = "direct"
                window.contentView?.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                await Task.yield()
                timings.append((ProcessInfo.processInfo.systemUptime - start) * 1000)
                try await Task.sleep(for: .milliseconds(24))
                guard w.current?.profile.id == "direct", w.current?.isOnline == true else {
                    throw Failure("switch")
                }
            }
            print(
                "PASS 30 warm selections + layout, not physical frame time, p95", Int(timings.sorted()[28]),
                "ms")
            if ProcessInfo.processInfo.environment["KH_QA_FRAMES"] == "1" {
                try await checkLabFrames()
            }
            if ProcessInfo.processInfo.environment["KH_QA_LONG_STALL"] == "1" {
                let previous = w.sessions[1].updated
                w.selection = "tunnel"
                w.editing = tunnel
                try await Task.sleep(for: .milliseconds(600))
                guard window.attachedSheet != nil else { throw Failure("offline settings") }
                let closedAt = ProcessInfo.processInfo.systemUptime
                w.editing = nil
                // Measure dispatch to the main actor independently of timer coalescing.
                // Include the first sample during sheet dismissal in overall percentiles.
                let probe = Task.detached(priority: .userInitiated) { () -> [(Double, Double)] in
                    var samples = [(Double, Double)]()
                    while !Task.isCancelled && ProcessInfo.processInfo.systemUptime - stalledAt < 60 {
                        let start = ProcessInfo.processInfo.systemUptime
                        let end = await MainActor.run { ProcessInfo.processInfo.systemUptime }
                        samples.append((start - closedAt, (end - start) * 1000))
                        try? await Task.sleep(for: .milliseconds(100), tolerance: .milliseconds(2))
                    }
                    return samples
                }
                defer { probe.cancel() }
                var gaps: [Double] = []
                while ProcessInfo.processInfo.systemUptime - stalledAt < 60 {
                    let now = ProcessInfo.processInfo.systemUptime
                    try await Task.sleep(for: .milliseconds(100), tolerance: .milliseconds(3))
                    gaps.append(ProcessInfo.processInfo.systemUptime - now)
                    guard w.sessions[0].stale, w.sessions[1].isOnline else {
                        throw Failure("long stall isolation")
                    }
                }
                guard w.sessions[1].updated != previous else { throw Failure("healthy watch silent") }
                let samples = await probe.value
                let delays = samples.map { $0.1 }.sorted()
                guard delays.count >= 30, let peak = samples.max(by: { $0.1 < $1.1 }) else {
                    throw Failure("insufficient main actor samples")
                }
                print(
                    "SAMPLE main actor latency ms count", delays.count,
                    "p95", delays[(delays.count * 95 - 1) / 100],
                    "p99", delays[(delays.count * 99 - 1) / 100],
                    "max", peak.1, "at seconds after closing settings", peak.0,
                    "max after first second", samples.filter { $0.0 >= 1 }.map { $0.1 }.max() ?? 0)
                print(
                    "PASS settings and 60s API stall, max 100ms task wake delay ms",
                    Int(max(0, (gaps.max() ?? 0) - 0.1) * 1000))
            }
            w.simulate(.normal)
            try await until("API automatic recovery", 42) { w.sessions[0].isOnline }
            w.selection = "tunnel"
            guard w.sessions[0].generation == beforeStall.generation,
                w.sessions[0].connectionEpoch != beforeStall.connectionEpoch,
                w.openTerminal(beforeStall) == nil,
                let stalledPod = streams.0.pod, w.openStream(beforeStall, stalledPod, .terminal) == nil,
                w.streams.isEmpty, w.terminals.isEmpty
            else { throw Failure("terminal reopened from old connection") }
            w.alertText = nil
            print("PASS stale terminal actions rejected after automatic reconnect")
            guard let logIndex = w.sessions[0].documents.firstIndex(where: { $0.id == tab.id }),
                !w.sessions[0].documents[logIndex].follows
            else { throw Failure("previous logs restarted after recovery") }
            w.sessions[0].documents[logIndex].previous = false
            w.sessions[0].documents[logIndex].automatic = true
            w.sessions[0].documents[logIndex].request(clear: true)
            w.sessions[0].selectedTab = tab.id
            try await until("current logs before SSH loss") {
                self.consoleOutput()?.string.contains("/proxy current") == true
            }
            guard let output = consoleOutput(), let stamp = w.current?.currentDocument?.displayed else {
                throw Failure("missing native console")
            }
            let heldText = output.string
            let selection = (heldText as NSString).range(of: "/proxy current")
            output.setSelectedRange(selection)
            output.scrollRangeToVisible(selection)
            try await until("new output behind held selection") {
                w.current?.currentDocument?.displayed != stamp
            }
            func checkSelection() throws {
                guard self.consoleOutput() === output, output.string == heldText,
                    output.selectedRange() == selection
                else { throw Failure("lost selected log text across SSH outage") }
            }
            try checkSelection()
            w.simulate(.down)
            try await until("SSH outage", 15) { w.sessions[0].stale && w.sessions[0].offline }
            try await Task.sleep(for: .milliseconds(180))
            try checkSelection()
            try snapshot("selected-offline")
            let frozen = w.current?.currentDocument?.loaded
            guard frozen != nil, w.current?.currentDocument?.follows == true else {
                throw Failure("lost follow intent during SSH outage")
            }
            for _ in 0..<3 { w.connect("tunnel") }
            try await Task.sleep(for: .milliseconds(550))
            w.simulate(.normal)
            try await until("SSH recovery", 38) { w.sessions[0].isOnline }
            try await until("live logs resumed on original Pod UID after SSH loss") {
                guard let current = w.current?.currentDocument else { return false }
                return current.uid == tab.uid && current.loaded != frozen && current.follows
                    && current.error.isEmpty && !current.fromEarlierConnection
                    && current.body.contains("/proxy current")
            }
            try await Task.sleep(for: .milliseconds(180))
            try checkSelection()
            try snapshot("selected-recovered")
            print("PASS native log view, text and selection retained through SSH failure and recovery")
            w.sessions[0].selectedTab = nil
            w.pause("tunnel")
            guard w.sessions[0].stale, !w.sessions[0].active else { throw Failure("manual pause") }
            w.connect("tunnel")
            try await until("manual reconnect") { w.sessions[0].isOnline }
            try await checkDocumentRevocation()
            try await checkStreamPermissions()
            try await checkSecretPostflightAuth()
            for sig in [SIGKILL, SIGSTOP] {
                guard let old = w.pid, old > 1 else { throw Failure("no pid") }
                guard kill(old, sig) == 0 else { throw Failure("child signal") }
                try await until("engine recovery signal \(sig)", 22) {
                    w.pid != nil && w.pid != old && w.sessions.allSatisfy { $0.isOnline }
                }
            }
            try await endurance()
            print(
                "PASS Macubernetes",
                Bundle.main.infoDictionary?["CFBundleShortVersionString"] ?? "development")
            w.shutdown()
            if let dir = SelfCheckPaths.sandbox { try? FileManager.default.removeItem(at: dir) }
            try? await Task.sleep(for: .milliseconds(900))
            exit(0)
        } catch {
            print("FAIL", error.localizedDescription)
            w.shutdown()
            if let dir = SelfCheckPaths.sandbox { try? FileManager.default.removeItem(at: dir) }
            try? await Task.sleep(for: .milliseconds(900))
            exit(1)
        }
    }
}
