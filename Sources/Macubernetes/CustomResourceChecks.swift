import AppKit
import ApplicationServices

extension AppDelegate {
    func checkCustomResources() async throws {
        let w = workspace
        guard qaMode, w.selection == "tunnel", let content = window.contentView,
            let i = w.index, w.sessions.count == 2, w.sessions.allSatisfy({ $0.isOnline && $0.profile.demo })
        else { throw Failure("CRD check needs two isolated Lab instances") }
        let priorRoute = w.sessions[i].route
        let priorNamespaces = w.sessions[i].resourceNamespaces
        let priorGroups = w.layout.expandedGroups
        let widgetName = "widgets.lab.example.invalid"
        defer {
            w.selection = "tunnel"
            w.removeCustomResourcePin(widgetName, from: "tunnel")
            w.layout.expandedGroups = priorGroups
            w.sessions[i].closeCustomResourceList()
            w.sessions[i].clearCustomResourceViews()
            w.sessions[i].setResourceNamespaces(priorNamespaces)
            w.sessions[i].documents.removeAll {
                $0.resource == Route.customresourcedefinitions.rawValue.lowercased()
            }
            w.sessions[i].route = priorRoute
        }

        func until(_ name: String, _ condition: () -> Bool) async throws {
            for _ in 0..<140 {
                content.layoutSubtreeIfNeeded()
                if condition() { return }
                try await Task.sleep(for: .milliseconds(50))
            }
            throw Failure("CRD check timed out: " + name)
        }
        func table(in view: NSView, headings: [String]) -> NSTableView? {
            if let table = view as? NSTableView, table.tableColumns.map(\.title) == headings { return table }
            return view.subviews.lazy.compactMap { table(in: $0, headings: headings) }.first
        }
        let ax = AXIsProcessTrusted()
        let ownApp = AXUIElementCreateApplication(getpid())
        func attribute(_ name: String, of element: AXUIElement) -> CFTypeRef? {
            var value: CFTypeRef?
            return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
        }
        func find(_ id: String, from element: AXUIElement, depth: Int = 0) -> AXUIElement? {
            guard depth < 24, attribute(kAXRoleAttribute, of: element) as? String != kAXTableRole
            else { return nil }
            if attribute(kAXIdentifierAttribute, of: element) as? String == id { return element }
            let children = attribute(kAXChildrenAttribute, of: element) as? [AXUIElement] ?? []
            return children.lazy.compactMap { find(id, from: $0, depth: depth + 1) }.first
        }
        func press(_ id: String, fallback: () throws -> Void) async throws {
            if ax {
                try await until("press " + id) {
                    guard let element = find(id, from: ownApp) else { return false }
                    return AXUIElementPerformAction(element, kAXPressAction as CFString) == .success
                }
            } else {
                try fallback()
            }
        }
        func definition(_ name: String) async throws -> CatalogItem {
            try await until("load definitions") {
                w.current?.catalog[.customresourcedefinitions]?.items.contains(where: { $0.name == name }) == true
            }
            guard let item = w.current?.catalog[.customresourcedefinitions]?.items.first(where: { $0.name == name })
            else { throw Failure("missing Lab definition " + name) }
            return item
        }
        func selectDefinition(_ item: CatalogItem) async throws {
            try await until("native CRD table selection") {
                guard
                    let table = table(
                        in: content, headings: ["Name", "Status", "Scope", "Kind · Group · Served versions", "Age"]),
                    let row = w.current?.catalog[.customresourcedefinitions]?.filtered.firstIndex(where: {
                        $0.id == item.id
                    }),
                    row < table.numberOfRows
                else { return false }
                table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
                return w.current?.catalog[.customresourcedefinitions]?.selected == item.id
            }
        }

        w.sessions[i].route = .customresourcedefinitions
        let widget = try await definition(widgetName)
        try await selectDefinition(widget)
        try await press("custom.definition.pin") {
            guard let target = w.current?.currentCustomDefinition(name: widget.name, uid: widget.uid)
            else { throw Failure("missing CRD to pin") }
            w.toggleCustomResourcePin(target)
        }
        try await until("save pin for selected instance") {
            let saved = appPreferences.dictionary(forKey: Workspace.customResourcePinsKey) as? [String: [String]]
            guard let session = w.current else { return false }
            return saved?["tunnel"] == [widgetName] && !w.isCustomResourcePinned(widgetName, in: "direct")
                && w.pinTitle(widgetName, in: Session(profile: session.profile)) == "Widget"
                && w.layout.expandedGroups?.contains("extensions") == true
        }
        try await press("custom.definition.instances") {
            guard let target = w.current?.currentCustomDefinition(name: widget.name, uid: widget.uid)
            else { throw Failure("missing namespaced definition action") }
            w.sessions[i].openCustomResources(target)
        }
        try await until("namespaced instance table") {
            w.current?.customResources?.items.map(\.namespace) == ["default", "platform", "sandbox"]
                && table(in: content, headings: ["Name", "Namespace", "Age"])?.numberOfRows == 3
        }
        try snapshot("crd-widget-instances")
        let namespaces: Set<String> = ["default", "platform"]
        try await press("custom.instances.namespaces") {}
        for namespace in namespaces.sorted() {
            try await press("custom.instances.namespaces." + namespace) {}
        }
        if !ax { w.sessions[i].setResourceNamespaces(namespaces) }
        try await until("namespaced instances combine only selected scopes") {
            w.current?.customResources?.scopes == namespaces.sorted()
                && w.current?.customResources?.items.map(\.namespace) == namespaces.sorted()
                && table(in: content, headings: ["Name", "Namespace", "Age"])?.numberOfRows == 2
        }
        try await press("custom.instances.namespaces.done") {}
        try snapshot("crd-namespace-selection")
        try await until("native custom resource selection") {
            guard let table = table(in: content, headings: ["Name", "Namespace", "Age"]), table.numberOfRows == 2
            else { return false }
            table.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
            return w.current?.customResources?.items[1].uid == w.current?.customResources?.selected
        }
        try await press("custom.instances.yaml") {
            guard let id = w.current?.customResources?.selected else { throw Failure("select custom document") }
            w.sessions[i].openCustomResourceDocument(id)
        }
        try await until("custom resource read-only YAML") {
            guard let doc = w.current?.currentDocument else { return false }
            return doc.namespace == "platform" && doc.body.contains("kind: Widget") && doc.body.contains("size: 3")
                && doc.body.contains("accessToken: synthetic-custom-token") && !doc.body.contains("[REDACTED]")
                && !doc.supportsYAMLEdit && !doc.supportsChanges
        }
        try snapshot("crd-widget-yaml")
        guard let doc = w.current?.currentDocument else { throw Failure("missing custom YAML tab") }
        w.sessions[i].closeTab(doc.id)
        try await press("custom.instances.back") { w.sessions[i].closeCustomResourceList() }
        let report = try await definition("reports.lab.example.invalid")
        try await selectDefinition(report)
        try await press("catalog.yaml") { w.sessions[i].open(report) }
        try await until("definition YAML") {
            w.current?.currentDocument?.body.contains("kind: CustomResourceDefinition") == true
        }
        try await press("custom.definition.document.instances") {
            guard let target = w.current?.currentCustomDefinition(name: report.name, uid: report.uid)
            else { throw Failure("missing cluster definition action") }
            w.sessions[i].openCustomResources(target)
        }
        try await until("cluster-scoped instance table") {
            w.current?.resourceNamespaces == namespaces
                && w.current?.customResources?.scopes == [""]
                && w.current?.customResources?.items.count == 1
                && w.current?.customResources?.items.first?.namespace == ""
                && table(in: content, headings: ["Name", "Age"])?.numberOfRows == 1
        }
        try snapshot("crd-report-instances")
        w.selection = "direct"
        guard w.current?.customResources == nil, w.current?.currentDocument == nil else {
            throw Failure("CRD selection or document crossed instances")
        }
        w.selection = "tunnel"
        try await until("instance selection restored") { w.current?.customResources?.definition.uid == report.uid }
        w.sessions[i].route = .pods
        try await press("custom.pin." + widgetName) {
            w.openCustomResourcePin(widgetName, in: "tunnel")
        }
        try await until("open pinned CRD from sidebar") {
            w.current?.route == .customresourcedefinitions
                && w.current?.customResources?.definition.uid == widget.uid
                && w.current?.customResources?.scopes == namespaces.sorted()
                && table(in: content, headings: ["Name", "Namespace", "Age"])?.numberOfRows == 2
        }
        try await press("custom.instances.pin") {
            guard let target = w.current?.customResources?.definition else { throw Failure("missing pinned CRD") }
            w.toggleCustomResourcePin(target)
        }
        try await until("cancel pin from instance list") {
            let saved = appPreferences.dictionary(forKey: Workspace.customResourcePinsKey) as? [String: [String]]
            return !w.isCustomResourcePinned(widgetName, in: "tunnel") && saved?["tunnel"] == nil
        }
        print("PASS native CRD namespace multi-select, independent cluster scope, complete read-only YAML and instance isolation")
        print("PASS saved per-instance CRD pins, direct instance navigation and unpin")
        print(
            ax
                ? "PASS CRD definition and detail actions via accessibility"
                : "INFO CRD toolbar actions modeled, accessibility unavailable")
    }
}
