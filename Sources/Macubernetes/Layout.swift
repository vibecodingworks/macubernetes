import Foundation

/// Saved only at normal termination. No resource data or connection parameters.
struct WorkspaceLayout: Codable {
    struct Pane: Codable {
        var route: String
        var inspector, dock: Bool
    }
    var showNav = true, workloads = true, network = true
    var navWidth: CGFloat = 215, inspectorWidth: CGFloat = 285, dockHeight: CGFloat = 162
    private var storageOpen: Bool?
    var storageExpanded: Bool {
        get { storageOpen ?? true }
        set { storageOpen = newValue }
    }
    var expandedGroups: Set<String>?
    var closed: Set<String> = []
    var last = ""
    var panes = [String: Pane]()
    static let key = "workspaceLayout.v1"

    static func decode(_ data: Data?) -> Self {
        guard let data, var value = try? JSONDecoder().decode(Self.self, from: data) else {
            return .init()
        }
        value.navWidth = min(285, max(180, value.navWidth))
        value.inspectorWidth = min(460, max(245, value.inspectorWidth))
        value.dockHeight = min(225, max(106, value.dockHeight))
        return value
    }
    func restoring(_ session: Session) -> Session {
        guard let pane = panes[session.id] else { return session }
        var next = session
        next.route = Route(rawValue: pane.route) ?? .pods
        next.showInspector = pane.inspector
        next.showDock = pane.dock
        return next
    }
    func encoded(_ sessions: [Session], selection: String) throws -> Data {
        var next = self
        next.panes.removeAll()
        for s in sessions where UUID(uuidString: s.id) != nil || ["tunnel", "direct"].contains(s.id) {
            next.panes[s.id] = .init(
                route: s.route.rawValue, inspector: s.showInspector, dock: s.showDock)
        }
        next.closed = closed.filter { UUID(uuidString: $0) != nil }
        next.last = next.panes[selection] == nil ? "" : selection
        return try JSONEncoder().encode(next)
    }
}
