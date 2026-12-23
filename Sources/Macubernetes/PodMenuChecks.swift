import AppKit

extension AppDelegate {
    func checkPodMenu() async throws {
        let w = workspace
        guard qaMode, w.selection == "tunnel", let initial = w.current?.selected else {
            throw Failure("Pod menu needs the Lab table")
        }
        func rightClick(_ table: NSTableView, _ point: NSPoint) throws -> NSEvent {
            guard
                let event = NSEvent.mouseEvent(
                    with: .rightMouseDown, location: table.convert(point, to: nil), modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 1, pressure: 1)
            else { throw Failure("could not create a Lab right-click") }
            return event
        }
        func click(_ menu: NSMenu, _ action: PodRowAction) throws {
            guard let item = menu.items.first(where: { $0.title == action.title }), item.isEnabled,
                let selector = item.action, NSApp.sendAction(selector, to: item.target, from: item)
            else { throw Failure("Pod menu action unavailable: " + action.title) }
        }
        func prepare() throws -> (NSTableView, Pod, NSEvent) {
            guard let content = window.contentView, let table = podTableForMenuCheck(in: content),
                table.numberOfRows > 2
            else { throw Failure("Pod table missing") }
            table.scrollRowToVisible(0)
            table.sortDescriptors = [NSSortDescriptor(key: "Name", ascending: false)]
            // Choose a materialized row other than the current selection.
            let row = table.selectedRow == 1 ? 2 : 1
            guard
                let name = (table.view(atColumn: 0, row: row, makeIfNecessary: true) as? NSTableCellView)?
                    .textField?.stringValue,
                let scope = (table.view(atColumn: 1, row: row, makeIfNecessary: true) as? NSTableCellView)?
                    .textField?.stringValue,
                let pod = w.current?.pods.first(where: { $0.name == name && $0.namespace == scope }),
                pod.uid != initial
            else { throw Failure("could not resolve unselected Pod row") }
            let event = try rightClick(table, NSPoint(x: 24, y: table.rect(ofRow: row).midY))
            return (table, pod, event)
        }
        let (table, pod, event) = try prepare()
        guard let menu = table.menu(for: event),
            menu.items.filter({ !$0.isSeparatorItem }).map(\.title) == PodRowAction.allCases.map(\.title),
            w.current?.selected == initial
        else { throw Failure("Pod row menu missing after right-click or opened for wrong selection") }

        w.selection = "direct"
        try await Task.sleep(for: .milliseconds(150))
        try click(menu, .yaml)
        guard w.sessions.allSatisfy({ $0.documents.isEmpty }) else {
            throw Failure("old Pod menu opened YAML after a cluster switch")
        }
        w.selection = "tunnel"
        try await Task.sleep(for: .milliseconds(150))

        let (liveTable, livePod, liveEvent) = try prepare()
        guard livePod.uid == pod.uid, let fresh = liveTable.menu(for: liveEvent)
        else { throw Failure("Pod menu rebound to a different resource") }
        guard let i = w.index else { throw Failure("missing Lab session") }
        let snapshot = w.sessions[i].snapshot
        var replacement = pod
        replacement.uid += "-replacement"
        w.sessions[i].snapshot = PodSnapshot(
            snapshot.rows.map { $0.uid == pod.uid ? replacement : $0 }, previous: snapshot)
        try click(fresh, .yaml)
        w.sessions[i].snapshot = snapshot
        guard w.current?.documents.isEmpty == true else {
            throw Failure("old Pod menu opened YAML after a same-name replacement")
        }
        try click(fresh, .yaml)
        guard let doc = w.current?.currentDocument, doc.uid == pod.uid, doc.name == pod.name,
            doc.namespace == pod.namespace, !doc.isLog, w.current?.selected == pod.uid
        else { throw Failure("right-click opened the selected row instead of the clicked Pod") }
        for _ in 0..<90 {
            if w.current?.currentDocument?.loaded != nil { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        guard w.current?.currentDocument?.body.contains("kind: Pod") == true else {
            throw Failure("right-click YAML did not load from the Lab")
        }
        w.sessions[i].closeTab(doc.id)
        w.sessions[i].selected = initial
        w.sessions[i].search = pod.name
        try await Task.sleep(for: .milliseconds(160))
        guard let content = window.contentView, let filtered = self.podTableForMenuCheck(in: content),
            filtered.numberOfRows == 1
        else { throw Failure("blank area check requires one Pod") }
        let blank = NSPoint(x: 24, y: filtered.rect(ofRow: 0).maxY + 16)
        guard try filtered.menu(for: rightClick(filtered, blank)) == nil else {
            throw Failure("right-click in blank table space opened a row menu")
        }
        guard let runnable = w.sessions[i].pods.first(where: { $0.name.hasPrefix("api-gateway-") }),
            !runnable.terminalContainers.isEmpty
        else { throw Failure("missing runnable Lab Pod") }
        w.sessions[i].search = runnable.name
        try await Task.sleep(for: .milliseconds(150))
        let runnableClick = try rightClick(filtered, NSPoint(x: 24, y: filtered.rect(ofRow: 0).midY))
        guard filtered.numberOfRows == 1, let runnableMenu = filtered.menu(for: runnableClick) else {
            throw Failure("right-click did not identify the runnable Pod")
        }
        try click(runnableMenu, .terminal)
        guard let stream = w.current.flatMap({ w.selectedRemoteShell(in: $0) }), stream.pod?.uid == runnable.uid,
            stream.window == nil
        else { throw Failure("one native menu click did not select a Pod Shell tab") }
        for _ in 0..<90 {
            if stream.terminal.window === window && stream.phase == .running { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        guard stream.terminal.window === window, stream.phase == .running,
            w.closeWorkspaceTabs([stream.tabID], in: w.sessions[i].id)
        else { throw Failure("native Pod menu terminal did not run in the main window") }
        print("PASS native Pod menu opens one interactive terminal tab after one action")
        guard let pending = w.current?.pods.first(where: { $0.phase == "ContainerCreating" })
        else { throw Failure("missing pending Lab Pod") }
        w.sessions[i].search = pending.name
        try await Task.sleep(for: .milliseconds(160))
        guard let pendingTable = podTableForMenuCheck(in: content), pendingTable.numberOfRows == 1 else {
            throw Failure("Pod table did not return after closing its terminal tab")
        }
        let pendingClick = try rightClick(pendingTable, NSPoint(x: 24, y: pendingTable.rect(ofRow: 0).midY))
        guard let menu = pendingTable.menu(for: pendingClick),
            menu.item(withTitle: PodRowAction.terminal.title)?.isEnabled == false,
            menu.item(withTitle: PodRowAction.forward.title)?.isEnabled == false,
            menu.item(withTitle: PodRowAction.yaml.title)?.isEnabled == true
        else { throw Failure("Pod right-click enabled terminal or port forwarding on a pending Pod") }
        pendingTable.sortDescriptors = []
        w.sessions[i].search = ""
        try await Task.sleep(for: .milliseconds(160))
        print(
            "PASS Pod right-click targets the clicked row, rejects the other cluster and replaced UID, ignores blank space"
        )
    }

    private func podTableForMenuCheck(in view: NSView) -> NSTableView? {
        if let table = view as? NSTableView, table.accessibilityLabel() == "Pods" { return table }
        for child in view.subviews {
            if let target = podTableForMenuCheck(in: child) { return target }
        }
        return nil
    }
}
