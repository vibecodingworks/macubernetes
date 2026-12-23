import AppKit

extension AppDelegate {
    /// Only traverse the isolated Lab window used by --self-check.
    func consoleOutput() -> NSTextView? {
        guard qaMode else { return nil }
        func find(_ root: NSView?) -> NSTextView? {
            guard let root else { return nil }
            if root.identifier?.rawValue == "containerOutput" { return root as? NSTextView }
            for child in root.subviews { if let result = find(child) { return result } }
            return nil
        }
        return find(window.contentView)
    }

    func checkConsole(_ index: Int) async throws {
        let store = workspace
        guard qaMode, store.sessions.first?.profile.demo == true, store.sessions[0].documents[index].follows else {
            throw Failure("isolated log console")
        }
        try await Task.detached {
            try checkLogDecoder()
            try checkConsoleBudget()
        }.value
        func wait(_ name: String, _ predicate: (NSTextView) -> Bool) async throws -> NSTextView {
            for _ in 0..<140 {
                if let t = consoleOutput(), predicate(t) { return t }
                try await Task.sleep(for: .milliseconds(50))
            }
            throw Failure("console " + name)
        }
        let view = try await wait("live log with ANSI") { t in
            t.string.contains("GET /healthz") && t.string.contains("ERROR")
        }
        guard let content = view.textStorage,
            !view.string.contains("\u{1b}"), !view.string.contains("synthetic-log-canary"), !view.isEditable
        else { throw Failure("console escapes or redaction") }
        func color(_ value: String) -> NSColor? {
            let at = (content.string as NSString).range(of: value).location
            guard at != NSNotFound else { return nil }
            return (content.attribute(.foregroundColor, at: at, effectiveRange: nil) as? NSColor)?.usingColorSpace(
                .sRGB)
        }
        guard let red = color("ERROR"), let green = color("INFO"), let rgb = color("201  32ms  req=835c92"),
            red.redComponent > red.greenComponent, green.greenComponent > green.redComponent,
            abs(rgb.greenComponent - 162.0 / 255.0) < 0.01
        else { throw Failure("ANSI colors in NSTextStorage") }
        if ProcessInfo.processInfo.environment["KH_TEST_IMAGES"] != nil {
            try snapshot("logs")
        }
        let initial = store.sessions[0].documents[index].displayed
        let original = view.string
        let selection = (view.string as NSString).range(of: "ERROR")
        view.setSelectedRange(selection)
        _ = try await wait("new output while selecting") { _ in
            store.sessions[0].documents[index].displayed != initial
        }
        try await Task.sleep(for: .milliseconds(160))
        guard view.selectedRange() == selection, view.string == original else {
            throw Failure("selection moved during live log")
        }
        store.sessions[0].documents[index].logLevel = .warn
        store.sessions[0].documents[index].logQuery = "UPSTREAM"
        let filtered = try await wait("filter") { t in
            t.string.contains("Slow upstream") && !t.string.contains("ERROR") && !t.string.contains("INFO")
        }
        let target = (filtered.string as NSString).range(of: "upstream")
        guard target.location != NSNotFound,
            filtered.textStorage?.attribute(.backgroundColor, at: target.location, effectiveRange: nil) != nil
        else {
            throw Failure("log match highlighting")
        }
        try snapshot("logs-filter")
        store.sessions[0].documents[index].logLevel = nil
        store.sessions[0].documents[index].logQuery = ""
        _ = try await wait("remove filter") { $0.string.contains("ERROR") }
        store.sessions[0].documents[index].automatic = false
        let held = store.sessions[0].documents[index].displayed
        try await Task.sleep(for: .milliseconds(1520))
        guard store.sessions[0].documents[index].displayed == held else { throw Failure("log pause") }
        store.sessions[0].documents[index].automatic = true
        store.sessions[0].documents[index].request()
        _ = try await wait("resume") { _ in
            let d = store.sessions[0].documents[index]
            return !d.requestPending && d.displayed != held && d.error.isEmpty
        }
        guard let followView = consoleOutput() else { throw Failure("missing native live console") }
        let stable = store.sessions[0].documents[index]
        let generation = store.sessions[0].connectionEpoch
        try store.simulateForCheck("logs-transient")
        defer { try? store.simulateForCheck("normal") }
        _ = try await wait("log endpoint failed while Pod watch stayed online") { t in
            let current = store.sessions[0].documents[index]
            return t === followView && !current.error.isEmpty && current.follows && !current.body.isEmpty
                && store.sessions[0].isOnline && store.sessions[0].connectionEpoch == generation
        }
        let oldFrame = followView.string
        try store.simulateForCheck("normal")
        _ = try await wait("automatic recovery and next live line without a manual refresh") { t in
            let current = store.sessions[0].documents[index]
            return t === followView && t.string != oldFrame && t.string.contains("GET /healthz 200 OK")
                && current.error.isEmpty && current.follows && current.displayed != stable.displayed
                && current.id == stable.id && current.uid == stable.uid && current.revision == stable.revision
                && store.sessions[0].isOnline && store.sessions[0].connectionEpoch == generation
        }
        print("PASS Pod log stream auto-reconnect without refresh or Pod watch reconnect")
        print(
            "PASS native console ANSI and RGB, live follow, selection stability, severity and text filters, pause and resume"
        )
    }
}
