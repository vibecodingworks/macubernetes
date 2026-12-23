import AppKit

extension AppDelegate {
    func checkPodUsage() async throws {
        let w = workspace
        guard qaMode, w.selection == "tunnel", w.sessions.count == 2,
            w.sessions.allSatisfy({ $0.profile.demo && $0.isOnline })
        else { throw Failure("Pod usage check requires the isolated Lab") }
        defer {
            try? w.simulateForCheck("normal")
            w.selection = "tunnel"
        }

        func table(_ view: NSView) -> NSTableView? {
            if let pods = view as? NSTableView, pods.accessibilityLabel() == "Pods" { return pods }
            return view.subviews.lazy.compactMap(table).first
        }
        func cell(_ key: String, in grid: NSTableView, row: Int = 0) -> String? {
            guard let column = grid.tableColumns.firstIndex(where: { $0.identifier.rawValue == key }),
                let cell = grid.view(atColumn: column, row: row, makeIfNecessary: true) as? NSTableCellView
            else { return nil }
            return cell.textField?.stringValue
        }
        func verify(_ state: PodUsageCache.State) async throws {
            let available = state == .sampled
            for _ in 0..<140 {
                if let current = w.current, let root = window.contentView,
                    let grid = table(root), let first = current.filtered.first,
                    current.podUsage.checked != nil, current.podUsage.state == state, current.isOnline
                {
                    let value = current.visiblePodUsage[first.uid]
                    let expectedCPU = value?.cpuText ?? "—"
                    let expectedMemory = value?.memoryText ?? "—"
                    root.layoutSubtreeIfNeeded()
                    if cell("Name", in: grid) == first.name, grid.numberOfRows == current.filtered.count,
                        (value != nil) == available, cell("CPU", in: grid) == expectedCPU,
                        cell("Memory", in: grid) == expectedMemory
                    {
                        if available {
                            // With 10,000 rows, the first name in Beta is not the
                            // fixed, two-container gateway used for the known totals.
                            guard
                                let gateway = current.snapshot.rows.first(where: {
                                    $0.containers?.contains("proxy") == true
                                }),
                                let sample = current.visiblePodUsage[gateway.uid],
                                sample.cpuMillis == 75, sample.memoryMiB == 96,
                                sample.cpuText == "75m", sample.memoryText == "96 MiB",
                                current.visiblePodUsage.keys.allSatisfy({ current.snapshot.index[$0] != nil })
                            else { throw Failure("Pod usage units, aggregation or instance scope") }
                        }
                        return
                    }
                }
                try await Task.sleep(for: .milliseconds(50))
            }
            throw Failure("Pod usage did not match the live AppKit table for \(w.selection): \(state)")
        }
        func refresh() {
            NotificationCenter.default.post(name: Notification.Name("MacubernetesDirectoryRefresh"), object: nil)
        }

        guard let original = w.current?.filtered.first else { throw Failure("No Lab Pod to match") }
        var old = original
        old.created = 16_000
        var replacement = old
        replacement.uid += "-replacement"
        replacement.created = 16_090
        var other = old
        other.uid += "-other"
        other.namespace = "different"
        let sample = CatalogItem(
            uid: old.namespace + "/" + old.name, name: old.name, namespace: old.namespace,
            status: "75m", detail: "", ready: "96 MiB", created: 16_060, cpuMillis: 75, memoryMiB: 96)
        guard PodUsageCache.match([sample], to: [old, other], now: 16_090).keys.sorted() == [old.uid],
            PodUsageCache.match([sample], to: [replacement], now: 16_090).isEmpty,
            PodUsageCache.match([sample], to: [old], now: 16_200).isEmpty
        else { throw Failure("Pod metrics inherited a stale or cross-namespace sample") }

        try await verify(.sampled)
        try snapshot("pod-usage")
        guard let root = window.contentView, let grid = table(root), let usage = w.current?.visiblePodUsage
        else { throw Failure("Pod usage table") }
        for column in ["CPU", "Memory"] {
            let values = usage.values.compactMap { sample -> (Double, String)? in
                if column == "CPU", let value = sample.cpuMillis { return (value, sample.cpuText) }
                if column == "Memory", let value = sample.memoryMiB { return (value, sample.memoryText) }
                return nil
            }.sorted { $0.0 < $1.0 }
            for ascending in [true, false] {
                grid.sortDescriptors = [NSSortDescriptor(key: column, ascending: ascending)]
                guard let expected = (ascending ? values.first : values.last)?.1, cell(column, in: grid) == expected
                else { throw Failure("Pod usage did not sort numerically by " + column) }
            }
        }
        grid.sortDescriptors = []
        for (mode, state) in [
            ("metrics-unavailable", PodUsageCache.State.unavailable), ("metrics-forbidden", .forbidden),
        ] {
            try w.simulateForCheck(mode)
            try await Task.sleep(for: .milliseconds(150))
            refresh()
            try await verify(state)
            try snapshot("pod-usage-" + (state == .unavailable ? "unavailable" : "forbidden"))
        }
        w.selection = "direct"
        try await verify(.sampled)
        w.selection = "tunnel"
        try w.simulateForCheck("normal")
        try await Task.sleep(for: .milliseconds(150))
        refresh()
        try await verify(.sampled)
        if var offline = w.current {
            offline.state = "retrying"
            guard offline.visiblePodUsage.isEmpty, offline.podUsage.checked == nil
            else { throw Failure("Offline Pod table kept stale usage") }
        }
        print("PASS Pod CPU and memory totals, missing or denied metrics, independent Beta and offline clearing")
    }
}
