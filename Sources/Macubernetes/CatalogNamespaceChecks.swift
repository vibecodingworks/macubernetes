import AppKit
import ApplicationServices

extension AppDelegate {
    func checkCatalogNamespaces() async throws {
        let w = workspace
        guard qaMode, w.selection == "tunnel", let view = window.contentView,
            w.sessions.count == 2, w.sessions.allSatisfy({ $0.isOnline && $0.profile.demo })
        else { throw Failure("catalog namespace check requires both Lab instances") }
        let prior = w.sessions.map(\.resourceNamespaces)
        let priorRoutes = w.sessions.map(\.route)
        defer {
            w.simulate(.normal)
            for i in w.sessions.indices {
                w.sessions[i].setResourceNamespaces(prior[i])
                w.sessions[i].route = priorRoutes[i]
            }
            w.selection = "tunnel"
        }

        // All catalog routes were loaded by checkReading. Compare their complete
        // lists with two-namespace requests from the same real Lab browser.
        let routes: [Route] = [
            .deployments, .statefulsets, .daemonsets, .replicasets, .jobs, .cronjobs, .services,
            .ingresses, .events, .podmetrics, .configmaps, .persistentvolumeclaims, .roles, .rolebindings,
        ]
        let selected: Set<String> = ["default", "platform"]
        let expected = Dictionary(
            uniqueKeysWithValues: routes.map { route in
                let rows = w.sessions[0].catalog[route]?.items ?? []
                return (route, Set(rows.filter { selected.contains($0.namespace) }.map(\.id)))
            })
        guard let deployments = w.sessions[0].catalog[.deployments], !deployments.items.isEmpty,
            expected[.deployments] != nil
        else { throw Failure("missing Lab catalog baseline") }

        func until(_ name: String, _ condition: () -> Bool) async throws {
            for _ in 0..<120 {
                view.layoutSubtreeIfNeeded()
                if condition() { return }
                try await Task.sleep(for: .milliseconds(50))
            }
            throw Failure("catalog namespace timeout: " + name)
        }
        let ax = AXIsProcessTrusted()
        let app = AXUIElementCreateApplication(getpid())
        func find(_ id: String, _ element: AXUIElement, depth: Int = 0) -> AXUIElement? {
            guard depth < 24 else { return nil }
            func attribute(_ name: String) -> CFTypeRef? {
                var value: CFTypeRef?
                return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
            }
            guard attribute(kAXRoleAttribute) as? String != kAXTableRole else { return nil }
            if attribute(kAXIdentifierAttribute) as? String == id { return element }
            let children = attribute(kAXChildrenAttribute) as? [AXUIElement] ?? []
            return children.lazy.compactMap { find(id, $0, depth: depth + 1) }.first
        }
        func press(_ id: String) async throws {
            try await until("press " + id) {
                guard let element = find(id, app) else { return false }
                return AXUIElementPerformAction(element, kAXPressAction as CFString) == .success
            }
        }
        func table(_ root: NSView) -> NSTableView? {
            if let table = root as? NSTableView,
                table.tableColumns.prefix(2).map(\.title) == ["Name", "Namespace"]
            {
                return table
            }
            return root.subviews.lazy.compactMap(table).first
        }

        w.sessions[0].route = .deployments
        if ax {
            let existingWindows = Set(NSApp.windows.map(\.windowNumber))
            try await press("catalog.namespaces")
            for namespace in selected.sorted() { try await press("catalog.namespaces." + namespace) }
            let livePopover = NSApp.windows.first {
                $0.isVisible && !existingWindows.contains($0.windowNumber)
            }
            if let popover = livePopover?.contentView {
                try snapshot(
                    "catalog-namespace-picker", popover,
                    terminalBackground: NSColor(srgbRed: 0.97, green: 0.97, blue: 0.97, alpha: 1))
            }
            try await press("catalog.namespaces.done")
        } else {
            w.sessions[0].setResourceNamespaces(selected)
        }
        for route in routes {
            w.sessions[0].route = route
            try await until(route.rawValue) {
                guard let page = w.current?.catalog[route], page.scopes == selected.sorted(),
                    page.error.isEmpty, page.hasExactSnapshot, Set(page.items.map(\.id)) == expected[route],
                    page.items.allSatisfy({ selected.contains($0.namespace) })
                else { return false }
                if route == .deployments {
                    return table(view)?.numberOfRows == page.items.count
                        && Set(page.items.map(\.namespace)) == selected
                }
                return true
            }
            if route == .deployments { try snapshot("deployment-namespace-selection") }
        }
        w.sessions[0].route = .pods
        try await until("same selection in Pods") {
            w.current?.resourceNamespaces == selected
                && w.current?.filtered.allSatisfy({ selected.contains($0.namespace) }) == true
        }
        w.selection = "direct"
        w.sessions[1].route = .deployments
        try await until("untouched Beta scope") {
            w.current?.resourceNamespaces.isEmpty == true
                && w.current?.catalog[.deployments]?.scopes == [""]
                && w.current?.catalog[.deployments]?.updated != nil
        }
        w.selection = "tunnel"
        w.sessions[0].route = .deployments
        try await until("Alpha selection kept on return") {
            w.current?.resourceNamespaces == selected
                && w.current?.catalog[.deployments]?.scopes == selected.sorted()
        }
        if ax {
            try await press("catalog.namespaces")
            try await press("catalog.namespaces.all")
            try await press("catalog.namespaces.done")
        } else {
            w.sessions[0].setResourceNamespaces([])
        }
        try await until("complete result restored") {
            w.current?.resourceNamespaces.isEmpty == true
                && w.current?.catalog[.deployments]?.scopes == [""]
                && w.current?.catalog[.deployments]?.items.count == deployments.items.count
        }

        try w.simulateForCheck("catalog-deployment-scoped-list")
        try await Task.sleep(for: .milliseconds(200))
        w.sessions[0].setResourceNamespaces(selected)
        try await until("scoped Lab deployment permission") {
            guard let page = w.current?.catalog[.deployments], page.scopes == selected.sorted() else {
                return false
            }
            return page.stage == "rbac" && page.error.contains("platform") && !page.items.isEmpty
                && page.items.allSatisfy { $0.namespace == "default" }
        }
        try snapshot("deployment-namespace-partial-access")
        w.sessions[0].setResourceNamespaces([])
        try await until("cluster list denied without a scoped selection") {
            guard let page = w.current?.catalog[.deployments] else { return false }
            return page.scopes == [""] && page.stage == "rbac" && page.items.isEmpty
        }
        w.simulate(.normal)
        try await Task.sleep(for: .milliseconds(200))
        NotificationCenter.default.post(name: Notification.Name("MacubernetesDirectoryRefresh"), object: nil)
        try await until("catalog permission restored") {
            w.current?.catalog[.deployments]?.items.count == deployments.items.count
                && w.current?.catalog[.deployments]?.error.isEmpty == true
        }

        guard let first = deployments.items.first(where: { $0.namespace == "default" }),
            let second = deployments.items.first(where: { $0.namespace == "platform" })
        else { throw Failure("missing namespace ACL fixtures") }
        var listing = CatalogListing()
        let full = CatalogResponse(snapshot: CatalogSnapshot([first, second]), error: "", stage: "")
        listing.accept([("", .success(full))])
        listing.selectScopes(["default", "platform"])
        guard Set(listing.items.map(\.id)) == [first.id, second.id] else {
            throw Failure("could not narrow offline complete snapshot")
        }
        let permitted = CatalogResponse(snapshot: CatalogSnapshot([first]), error: "", stage: "")
        let denied = CatalogResponse(snapshot: nil, error: "Forbidden", stage: "rbac")
        listing.accept([("default", .success(permitted)), ("platform", .success(denied))])
        guard listing.items == [first], listing.error.contains("platform"), listing.stage == "rbac",
            !listing.namespaces.contains("platform")
        else { throw Failure("catalog namespace denial retained inaccessible rows or suppressed permitted ones") }
        listing.selectScopes([""])
        guard listing.items.isEmpty else { throw Failure("denied catalog rows survived in all namespaces") }
        listing.selectScopes(["default", "platform"])
        let unauthorized = CatalogResponse(snapshot: nil, error: "Unauthorized", stage: "auth")
        listing.accept([("default", .success(permitted)), ("platform", .success(unauthorized))])
        guard listing.items.isEmpty, listing.namespaces.isEmpty, listing.stage == "auth" else {
            throw Failure("catalog 401 did not purge other namespace snapshots")
        }
        print(
            "PASS 14 namespaced catalog lists, native Deployment filter, Pods selection sharing, Beta isolation and scoped cache denial"
        )
    }
}
