import AppKit

extension AppDelegate {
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
        try verify()
        for ascending in [false, true] {
            table.sortDescriptors = [NSSortDescriptor(key: "Restarts", ascending: ascending)]
            try verify()
        }
        table.sortDescriptors = []
        w.selection = "direct"
        try await Task.sleep(for: .milliseconds(200))
        try verify()
        w.selection = "tunnel"
        try await Task.sleep(for: .milliseconds(200))
        try verify()
        guard w.current?.selected == initial, var sample = w.current?.pods.first else { throw Failure("selection") }
        let before = PodSnapshot([sample], previous: nil)
        sample.uid += "-replacement"
        let after = PodSnapshot([sample], previous: before)
        guard after.changes.count == 2, after.index[initial] == nil,
            after.filter(namespace: sample.namespace, node: sample.node, query: sample.name.uppercased()).count == 1
        else { throw Failure("replacement or search") }
        print("PASS Pod table selection, sort order, switch and same-name replacement")
    }

    func checkReading() async throws {
        let w = workspace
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
        guard isolated.currentDocument?.body.isEmpty == true, !isolated.pods.isEmpty else {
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
