import AppKit

extension AppDelegate {
    private func checkPodReadRevocation() async throws {
        let w = workspace
        guard qaMode, w.selection == "tunnel", w.sessions.count == 2,
            w.sessions.allSatisfy({ $0.profile.demo && $0.isOnline }), let client = w.rpc,
            let log = w.sessions[0].documents.first(where: { $0.isLog && !$0.body.isEmpty }),
            let yaml = w.sessions[0].documents.firstIndex(where: { !$0.isLog && $0.uid == log.uid }),
            let other = w.sessions[0].pods.first(where: { $0.namespace != log.namespace }),
            let beta = w.sessions[1].pods.first(where: { $0.namespace == log.namespace })
        else { throw Failure("missing Lab log fixtures for Pod GET denial") }

        func cache(_ pod: Pod, in i: Int) async throws -> ResourceDocument {
            let tab = ResourceDocument(
                resource: "pods", namespace: pod.namespace, name: pod.name, uid: pod.uid,
                isLog: true, container: pod.containers?.first ?? "")
            let reply = try await tab.read(w.sessions[i].profile, via: client)
            guard reply.error.isEmpty, !reply.text.isEmpty else { throw Failure("missing cached log") }
            w.sessions[i].documents.append(tab)
            w.sessions[i].received(reply, for: tab)
            guard let cached = w.sessions[i].documents.last, cached.id == tab.id, cached.body == reply.text
            else { throw Failure("failed to cache log") }
            return cached
        }
        let otherLog = try await cache(other, in: 0)
        defer { w.sessions[0].closeTab(otherLog.id) }
        let betaLog = try await cache(beta, in: 1)
        defer { w.sessions[1].closeTab(betaLog.id) }
        // Keep the logs in the background. Only the YAML tab should issue a GET.
        w.sessions[0].podLogDock = nil
        try w.simulateForCheck("document-forbidden")
        defer { w.simulate(.normal) }
        try await Task.sleep(for: .milliseconds(180))
        w.sessions[0].documents[yaml].request()
        w.sessions[0].selectedTab = w.sessions[0].documents[yaml].id
        for _ in 0..<150 {
            if w.sessions[0].currentDocument?.stage == "rbac" { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        w.sessions[0].received(DocumentReply(text: "late", stage: "", error: "", truncated: false), for: log)
        guard w.sessions.allSatisfy({ $0.isOnline && !$0.pods.isEmpty }),
            w.sessions[0].currentDocument?.stage == "rbac", w.sessions[0].currentDocument?.body.isEmpty == true,
            let denied = w.sessions[0].documents.first(where: { $0.id == log.id }),
            denied.stage == "rbac", denied.body.isEmpty, denied.loaded == nil, denied.displayed == nil,
            denied.revision != log.revision, !denied.automatic, !denied.requestPending,
            w.sessions[0].documents.contains(where: { $0.id == otherLog.id && $0.body == otherLog.body }),
            w.sessions[1].documents.contains(where: { $0.id == betaLog.id && $0.body == betaLog.body })
        else { throw Failure("Pod GET denial retained logs or affected an unrelated scope") }
        print("PASS YAML GET 403 clears logs, rejects late frames and preserves other namespace and Beta")
    }

    func checkDocumentRevocation() async throws {
        try await checkPodReadRevocation()
        let w = workspace
        guard qaMode, w.selection == "tunnel", let before = w.current, before.isOnline,
            let i = before.documents.firstIndex(where: { !$0.isLog && $0.resource == "pods" }),
            let client = w.rpc
        else { throw Failure("missing Lab document for 401 test") }
        let beta = w.sessions[1].connectionEpoch
        let doc = before.documents[i]
        try w.simulateForCheck("document-unauthorized")
        try await Task.sleep(for: .milliseconds(180))
        w.sessions[0].documents[i].request()
        w.sessions[0].selectedTab = doc.id
        for _ in 0..<150 {
            if w.sessions[0].state == "blocked" { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let denied = w.sessions[0]
        guard denied.stage == "auth", !denied.active, denied.generation != before.generation,
            denied.accessEpoch != before.accessEpoch, denied.state == "blocked",
            denied.documents.isEmpty, denied.pods.isEmpty, denied.directory.isEmpty, denied.catalog.isEmpty,
            w.sessions[1].connectionEpoch == beta, w.sessions[1].isOnline
        else { throw Failure("single GET denial failed to invalidate only Alpha") }
        try await Task.sleep(for: .milliseconds(200))
        try snapshot("auth-expired")
        w.simulate(.normal)
        // Wait for a real Beta Watch update after Alpha's single-resource failure.
        // No event from the previous Alpha subscription may repopulate its snapshot.
        let updated = w.sessions[1].updated
        for _ in 0..<170 {
            if updated != w.sessions[1].updated { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        guard w.sessions[1].updated != updated, w.sessions[1].connectionEpoch == beta,
            w.sessions[0].state == "blocked", w.sessions[0].pods.isEmpty, w.sessions[0].documents.isEmpty
        else { throw Failure("late watch after 401 or healthy subscription lost") }
        w.connect("tunnel")
        for _ in 0..<240 {
            if w.sessions[0].isOnline { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        guard w.sessions[0].isOnline, w.sessions[0].pods.count == before.pods.count,
            w.sessions[0].documents.isEmpty, w.sessions[0].accessEpoch == denied.accessEpoch,
            try await doc.read(w.sessions[0].profile, via: client).text.contains("kind: Pod")
        else { throw Failure("explicit reauthentication") }
        print("PASS single document 401, snapshot purge, late Watch isolation, Beta update and explicit reconnect")
    }

    private func findPodTable(_ view: NSView) -> NSTableView? {
        if let table = view as? NSTableView, table.tableColumns.first?.title == "Name" { return table }
        for child in view.subviews {
            if let table = findPodTable(child) { return table }
        }
        return nil
    }
    func checkGrid() async throws {
        let w = workspace
        guard let table = findPodTable(window.contentView!), let initial = w.current?.selected else {
            throw Failure("Pod table missing")
        }
        func verify() throws {
            window.contentView?.layoutSubtreeIfNeeded()
            guard let s = w.current, let id = s.selected, let idx = s.snapshot.index[id],
                table.numberOfRows == s.pods.count, table.selectedRow >= 0,
                let cell = table.view(atColumn: 0, row: table.selectedRow, makeIfNecessary: true)
                    as? NSTableCellView,
                cell.textField?.stringValue == s.pods[idx].name
            else { throw Failure("stale row or selected UID") }
        }
        func verifyFirstRow() throws {
            guard let scroll = table.enclosingScrollView, let header = table.headerView,
                table.numberOfRows > 0
            else { throw Failure("missing Pod table header") }
            let row = table.convert(table.rect(ofRow: 0), to: scroll)
            let columnTitles = header.convert(header.bounds, to: scroll)
            guard row.intersection(columnTitles).height <= 0.5,
                abs(row.minY - columnTitles.maxY) <= 1
            else { throw Failure("Pod row hidden behind column headers") }
        }
        try verify()
        try verifyFirstRow()
        for ascending in [false, true] {
            table.sortDescriptors = [NSSortDescriptor(key: "Restarts", ascending: ascending)]
            try verify()
        }
        table.sortDescriptors = []
        w.selection = "direct"
        try await Task.sleep(for: .milliseconds(200))
        try verify()
        try verifyFirstRow()
        if table.numberOfRows >= 1000 {
            table.scrollRowToVisible(500)
            let offset = table.visibleRect.minY
            guard offset > 1000 else { throw Failure("scroll fixture did not move") }
            w.selection = "tunnel"
            try await Task.sleep(for: .milliseconds(180))
            try verifyFirstRow()
            w.selection = "direct"
            try await Task.sleep(for: .milliseconds(180))
            guard abs(table.visibleRect.minY - offset) <= 1 else { throw Failure("lost Beta scroll position") }
            w.sessions[1].search = "api-gateway"
            try await Task.sleep(for: .milliseconds(180))
            try verifyFirstRow()
            w.sessions[1].search = ""
            try await Task.sleep(for: .milliseconds(180))
            try verifyFirstRow()
            print("PASS independent deep scroll restoration, filter and clear preserve the full first Pod row")
        }
        w.selection = "tunnel"
        try await Task.sleep(for: .milliseconds(200))
        try verify()
        try verifyFirstRow()
        try snapshot("grid-restored")
        guard w.current?.selected == initial, var sample = w.current?.pods.first else { throw Failure("selection") }
        let before = PodSnapshot([sample], previous: nil)
        sample.uid += "-replacement"
        let after = PodSnapshot([sample], previous: before)
        guard after.changes.count == 2, after.index[initial] == nil,
            after.filter(namespace: sample.namespace, node: sample.node, query: sample.name.uppercased()).count == 1
        else { throw Failure("replacement or search") }
        print("PASS Pod table selection, sort order, switch and same-name replacement")
    }

    private func checkOverview() async throws {
        let w = workspace
        guard w.selection == "tunnel", let live = w.current?.snapshot, let sample = live.rows.first else {
            throw Failure("missing Lab snapshot for Overview")
        }
        func pod(_ name: String, _ namespace: String, _ node: String, _ phase: String) -> Pod {
            var p = sample
            p.uid = name
            p.name = name
            p.namespace = namespace
            p.node = node
            p.phase = phase
            return p
        }
        let stable = pod("api", "a", "n1", "Running")
        let before = PodSnapshot(
            [
                pod("db", "b", "", "Pending"), stable, pod("job", "a", "n1", "Succeeded"),
                pod("proxy", "c", "n2", "Running"), pod("init", "b", "n1", "Completed"),
            ], previous: nil)
        let after = PodSnapshot([stable, pod("db", "b", "n1", "Running")], previous: before)
        guard before.namespaces == ["a", "b", "c"], before.byNamespace == ["a": 2, "b": 2, "c": 1],
            before.byNode == ["n1": 3, "n2": 1], before.runningCount == 2,
            before.runningByNamespace == ["a": 1, "c": 1],
            after.namespaces == ["a", "b"], after.byNamespace == ["a": 1, "b": 1],
            after.byNode == ["n1": 2], after.runningCount == 2, after.runningByNamespace == ["a": 1, "b": 1],
            live.byNamespace.values.reduce(0, +) == live.rows.count,
            live.runningByNamespace.values.reduce(0, +) == live.runningCount
        else { throw Failure("Overview counts after phase, node or namespace changes") }
        w.sessions[0].route = .summary
        try await Task.sleep(for: .milliseconds(230))
        try snapshot("overview")
        print("PASS Overview totals, running by namespace, unscheduled Pod and watch replacement", live.rows.count)
    }

    func checkReading() async throws {
        let w = workspace
        try await checkOverview()
        func wait(_ name: String, _ condition: () -> Bool) async throws {
            let start = Date()
            while !condition() {
                if Date().timeIntervalSince(start) > 14 {
                    let stage =
                        w.current?.currentDocument?.stage ?? w.current?.catalog[w.current!.route]?.stage ?? ""
                    throw Failure("timeout \(name) \(stage)")
                }
                try await Task.sleep(for: .milliseconds(75))
            }
        }
        for route in Route.allCases.filter(\.isCatalog) {
            w.sessions[0].route = route
            try await wait(route.rawValue) { w.current?.catalog[route]?.items.isEmpty == false }
            if route == .podmetrics {
                try await Task.sleep(for: .milliseconds(180))
                try snapshot("metrics")
            }
            if route == .deployments {
                try await Task.sleep(for: .milliseconds(230))
                try snapshot("deployments")
                guard let first = w.sessions[0].catalog[route]?.items.first else { throw Failure("no deployment") }
                w.sessions[0].open(first)
                try await wait("Deployment YAML") {
                    w.current?.currentDocument?.body.contains("kind: Deployment") == true
                }
                try await Task.sleep(for: .milliseconds(230))
                try checkYAMLLexer()
                try snapshot("yaml")
                guard let reader = YAMLTextView.inWindow(window), let page = reader.page,
                    let row = page.source.lines.firstIndex(where: { $0.foldEnd != nil && $0.key == "metadata" })
                else { throw Failure("YAML reader") }
                print("SAMPLE editor frame", reader.frame, reader.visibleRect, reader.gutter?.frame ?? .zero)
                let intact = reader.string
                reader.fold(row)
                guard reader.string != intact && reader.raw == intact && w.current?.currentDocument?.body == intact
                else { throw Failure("fold edited YAML") }
                reader.expand()
                guard reader.string == intact else { throw Failure("expand") }
                reader.jump(5)
                guard reader.selectedRow == 4 else { throw Failure("YAML jump") }
                print("PASS YAML line navigation, folding, integrity and syntax")

            }
        }
        print("PASS 19 resource types and Deployment YAML")
        w.sessions[0].route = .pods
        guard let pod = w.current?.pods.first(where: { $0.name.hasPrefix("api-gateway-") }) else {
            throw Failure("sample Pod missing")
        }
        w.sessions[0].open(pod, logs: false)
        try await wait("Pod YAML") { w.current?.currentDocument?.body.contains("kind: Pod") == true }
        w.sessions[0].toggleBottomPane()
        try await wait("docked output") { w.current?.dockedLog?.body.contains("/api-gateway current") == true }
        guard w.current?.currentDocument?.isLog == false, let dock = w.current?.dockedLog, dock.uid == pod.uid
        else { throw Failure("cross-Pod dock") }
        try await Task.sleep(for: .milliseconds(350))
        if let podYAML = YAMLTextView.inWindow(window) {
            podYAML.jump(7)
        }
        try await Task.sleep(for: .milliseconds(120))
        try snapshot("pod-workspace")
        window.appearance = NSAppearance(named: .darkAqua)
        try await Task.sleep(for: .milliseconds(330))
        try snapshot("pod-workspace-dark")
        window.appearance = NSAppearance(named: .aqua)
        w.sessions[0].open(pod, logs: true)
        guard w.current?.currentDocument?.id == dock.id, w.current?.dockedLog == nil else {
            throw Failure("log expansion")
        }
        print("PASS Pod YAML and linked console, reused stream tab")
        try await wait("first container") {
            w.current?.currentDocument?.body.contains("/api-gateway current") == true
        }
        try await Task.sleep(for: .milliseconds(180))
        try snapshot("logs")
        guard let index = w.sessions[0].documents.firstIndex(where: { $0.isLog }) else {
            throw Failure("no log tab")
        }
        try await checkConsole(index)
        let old = w.sessions[0].documents[index]
        w.sessions[0].documents[index].container = "proxy"
        w.sessions[0].documents[index].previous = true
        w.sessions[0].documents[index].request(clear: true)
        w.sessions[0].received(DocumentReply(text: "obsolete", stage: "", error: "", truncated: false), for: old)
        guard w.current?.currentDocument?.body.isEmpty == true else { throw Failure("late document result") }
        try await wait("previous sidecar") { w.current?.currentDocument?.body.contains("/proxy previous") == true }
        w.selection = "direct"
        try await Task.sleep(for: .milliseconds(160))
        guard w.current?.documents.isEmpty == true else { throw Failure("cross-instance document") }
        w.selection = "tunnel"
        w.sessions[0].open(pod, logs: true)
        guard w.current?.documents.count == 3, w.current?.currentDocument?.container == "proxy",
            var isolated = w.current, let tab = isolated.currentDocument
        else { throw Failure("tab restore") }
        isolated.received(DocumentReply(text: "", stage: "rbac", error: "403", truncated: false), for: tab)
        guard isolated.currentDocument?.body.isEmpty == true, !isolated.pods.isEmpty,
            isolated.documents.contains(where: { !$0.isLog && $0.uid == tab.uid && $0.canEditYAML }),
            isolated.documentAccessEpoch(resource: "pods", namespace: tab.namespace) == nil
        else {
            throw Failure("log denial scope")
        }
        isolated.clearSensitiveSnapshots()
        guard isolated.documents.isEmpty, isolated.pods.isEmpty, isolated.catalog.isEmpty else {
            throw Failure("clear all")
        }
        w.sessions[0].selectedTab = nil
        print("PASS Pod YAML, multi-container and previous logs, UID tabs, late result and RBAC")
    }
}
