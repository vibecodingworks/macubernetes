import AppKit
import SwiftUI

enum PodRowAction: CaseIterable {
    case yaml, logs, terminal, forward, copyName, copyPath

    var title: String {
        switch self {
        case .yaml: return "查看 YAML"
        case .logs: return "查看日志"
        case .terminal: return "容器终端…"
        case .forward: return "端口转发…"
        case .copyName: return "复制名称"
        case .copyPath: return "复制命名空间和名称"
        }
    }
}

@MainActor private final class PodTableView: NSTableView {
    var menuAtRow: ((Int) -> NSMenu?)?

    override func menu(for event: NSEvent) -> NSMenu? {
        let point = convert(event.locationInWindow, from: nil)
        guard visibleRect.contains(point), column(at: point) >= 0 else { return nil }
        if let header = headerView, header.bounds.contains(header.convert(event.locationInWindow, from: nil)) {
            return nil
        }
        return menuAtRow?(row(at: point))
    }
}

@MainActor private final class PodCell: NSTableCellView {
    var theme = WorkspaceTheme.system {
        didSet { if oldValue != theme { needsDisplay = true } }
    }
    var ink = NSColor.labelColor {
        didSet { if oldValue != ink { applyInk() } }
    }
    var states: [String]? {
        didSet { if oldValue != states { needsDisplay = true } }
    }

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet {
            applyInk()
            if states != nil { needsDisplay = true }
        }
    }

    private func applyInk() {
        let color = backgroundStyle == .emphasized ? NSColor.alternateSelectedControlTextColor : ink
        textField?.textColor = color
        imageView?.contentTintColor = color
    }

    // Show each container in spec order. Never draw a partial set that might hide the failing container.
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let states, !states.isEmpty, let field = textField else { return }
        let start = max(30, ceil(field.intrinsicContentSize.width) + 5)
        let step = min(10, floor((bounds.width - start) / CGFloat(states.count)))
        guard step >= 5 else { return }
        let size = step - 2
        for (i, state) in states.enumerated() {
            let rect = NSRect(
                x: start + CGFloat(i) * step, y: floor((bounds.height - size) / 2),
                width: size, height: size)
            let path = NSBezierPath(roundedRect: rect, xRadius: 2, yRadius: 2)
            PodHealth(state).ink(in: theme).setFill()
            path.fill()
            if backgroundStyle == .emphasized {
                NSColor.alternateSelectedControlTextColor.setStroke()
                path.stroke()
            }
        }
    }
}

/// Bind only visible AppKit cells. A cluster switch replaces the data source in
/// one step. AppKit selection notifications during a reload never mutate SwiftUI.
struct PodGrid: NSViewRepresentable {
    @Environment(\.workspaceTheme) private var theme
    let rows: [Pod]
    let connection: String
    let revision: Date?
    let filters: [String]
    let usage: [String: PodUsage]
    let selected: String?
    let width: CGFloat
    let openLogs: (Pod) -> Void
    let canRunMenu: (Pod, PodRowAction) -> Bool
    let runMenu: (Pod, PodRowAction) -> Void
    let pick: (String) -> Void
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        let table = PodTableView()
        table.style = .fullWidth
        table.usesAlternatingRowBackgroundColors = false
        table.rowHeight = 26
        table.intercellSpacing = NSSize(width: 10, height: 1)
        table.columnAutoresizingStyle = .noColumnAutoresizing
        table.allowsMultipleSelection = false
        table.allowsEmptySelection = true
        table.allowsColumnReordering = false
        table.allowsColumnResizing = true
        table.focusRingType = .none
        table.setAccessibilityLabel("Pods")
        for label in ["Name", "Namespace", "Ready", "Status", "Restarts", "CPU", "Memory", "Node", "Pod IP", "Age"]
        {
            let column = NSTableColumn(identifier: .init(label))
            column.title = label
            column.minWidth = label == "Name" ? 122 : 42
            column.sortDescriptorPrototype = NSSortDescriptor(key: label, ascending: true)
            if label == "CPU" { column.headerToolTip = "Pod 各容器的 CPU 用量之和（毫核）" }
            if label == "Memory" { column.headerToolTip = "Pod 各容器的内存用量之和（MiB）" }
            if label == "Ready" { column.headerToolTip = "就绪容器数 / 普通容器总数，悬停查看各容器状态" }
            if label == "Status" { column.headerToolTip = "当前状态或具体原因，悬停查看 Pod Phase" }
            if label == "Restarts" { column.headerToolTip = "普通容器和初始化容器的累计重启次数" }
            table.addTableColumn(column)
        }
        table.dataSource = context.coordinator
        table.delegate = context.coordinator
        table.target = context.coordinator
        table.action = #selector(Coordinator.click(_:))
        table.doubleAction = #selector(Coordinator.doubleClick(_:))
        table.menuAtRow = { [weak coordinator = context.coordinator] row in coordinator?.menu(at: row) }
        scroll.documentView = table
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let table = scroll.documentView as? NSTableView else { return }
        context.coordinator.update(table, self)
    }
    @MainActor final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        private var source: [Pod] = [], rows: [Pod] = []
        private var usage = [String: PodUsage]()
        private var theme = WorkspaceTheme.system
        private var active = "", lastUpdate: Date?, filters = [String](), selected: String?
        private var silent = false
        private var lastWidth: CGFloat = 0
        private var pick: ((String) -> Void)?
        private var openLogs: ((Pod) -> Void)?
        private var canRunMenu: ((Pod, PodRowAction) -> Bool)?
        private var runMenu: ((Pod, PodRowAction) -> Void)?
        private var positions = [String: CGFloat]()

        func update(_ table: NSTableView, _ input: PodGrid) {
            silent = true
            defer { silent = false }
            pick = input.pick
            openLogs = input.openLogs
            canRunMenu = input.canRunMenu
            runMenu = input.runMenu
            let switching = active != input.connection
            let filtering = filters != input.filters
            let rowsChanged =
                switching || filtering || input.revision != lastUpdate || input.rows.count != source.count
            let usageChanged = usage != input.usage
            let themeChanged = theme != input.theme
            if themeChanged {
                theme = input.theme
                table.backgroundColor = theme.color("workbench.background") ?? .textBackgroundColor
                table.enclosingScrollView?.backgroundColor = table.backgroundColor
            }
            let sortKey = table.sortDescriptors.first?.key
            let sortChanged = usageChanged && (sortKey == "CPU" || sortKey == "Memory")
            // NSTableView's floating header overlays the clip view. Zero in document
            // coordinates puts the first row behind it. Save distance from the usable top.
            let top = table.enclosingScrollView?.contentView.contentInsets.top ?? 0
            if switching && !active.isEmpty { positions[active] = max(0, table.visibleRect.minY + top) }
            if abs(input.width - lastWidth) > 1 {
                lastWidth = input.width
                let compact = input.width < 740
                let spacing = table.intercellSpacing.width
                var widths: [CGFloat] = [
                    compact ? 122 : 146, compact ? 80 : 90, compact ? 54 : 62, 140, 60,
                    compact ? 52 : 58, compact ? 66 : 70, 0, 0, 0,
                ]
                let requiredColumns = widths.count(where: { $0 > 0 })
                var remaining = input.width - widths.reduce(0, +) - CGFloat(requiredColumns) * spacing - 15
                // Keep readiness, status and restarts together even with both sidebars open.
                let optional: [(index: Int, width: CGFloat)] = [(9, 62), (7, 112), (8, 102)]
                for (index, width) in optional where remaining >= width + spacing {
                    widths[index] = width
                    remaining -= width + spacing
                }
                let extraStatus = min(64, max(0, remaining - 60))
                widths[3] += extraStatus
                widths[0] += max(0, remaining - extraStatus)
                for (i, col) in table.tableColumns.enumerated() {
                    col.isHidden = widths[i] == 0
                    if !col.isHidden { col.width = widths[i] }
                }
            }
            if usageChanged { usage = input.usage }
            if rowsChanged || sortChanged {
                let countChanged = source.count != input.rows.count
                source = input.rows
                active = input.connection
                lastUpdate = input.revision
                filters = input.filters
                reorder(table)
                if countChanged { table.reloadData() } else { refreshCells(table) }
            } else if usageChanged || themeChanged {
                refreshCells(table)
            }
            if rowsChanged || sortChanged || input.selected != selected {
                selected = input.selected
                select(table)
            }
            if switching || filtering {
                let y = switching ? (positions[active] ?? 0) : 0
                table.scroll(NSPoint(x: 0, y: y - top))
            }
        }
        // An unchanged row count leaves AppKit's row views and selection in place.
        // Rebind every materialized cell (including prefetched ones) by its current index.
        private func refreshCells(_ table: NSTableView) {
            table.enumerateAvailableRowViews { view, row in
                guard self.rows.indices.contains(row) else { return }
                for column in 0..<view.numberOfColumns {
                    if let cell = view.view(atColumn: column) as? PodCell {
                        self.bind(cell, self.rows[row])
                    }
                }
            }
        }
        private func select(_ table: NSTableView) {
            if rows.indices.contains(table.selectedRow), rows[table.selectedRow].uid == selected { return }
            if let id = selected, let n = rows.firstIndex(where: { $0.uid == id }) {
                if n != table.selectedRow {
                    table.selectRowIndexes(IndexSet(integer: n), byExtendingSelection: false)
                }
            } else {
                table.deselectAll(nil)
            }
        }
        private func reorder(_ table: NSTableView) {
            guard let desc = table.sortDescriptors.first, let key = desc.key else {
                rows = source
                return
            }
            if key == "Name" {
                if desc.ascending { rows = source } else { rows = Array(source.reversed()) }
                return
            }
            let ascending = desc.ascending
            if key == "Ready" || key == "Status" {
                // Parse once per Pod, not on each comparison of a large snapshot.
                if key == "Ready" {
                    rows = source.map { pod in
                        let counts = pod.readyCounts
                        let fraction = counts.map { Double($0.ready) / Double($0.total) } ?? -1
                        return (pod, (fraction, counts?.total ?? 0))
                    }.sorted { ascending ? $0.1 < $1.1 : $0.1 > $1.1 }.map(\.0)
                } else {
                    rows = source.map { ($0, $0.statusText) }
                        .sorted { ascending ? $0.1 < $1.1 : $0.1 > $1.1 }.map(\.0)
                }
                return
            }
            if key == "CPU" || key == "Memory" {
                let cpu = key == "CPU"
                func sample(_ pod: Pod) -> Double? {
                    guard let stat = usage[pod.uid], let value = cpu ? stat.cpuMillis : stat.memoryMiB,
                        value.isFinite
                    else { return nil }
                    return value
                }
                rows = source.sorted {
                    // Keep the original name order for ties and unsampled rows.
                    switch (sample($0), sample($1)) {
                    case (.some(let a), .some(let b)): return ascending ? a < b : a > b
                    case (.some, .none): return true
                    default: return false
                    }
                }
                return
            }
            rows = source.sorted { left, right in
                let a = ascending ? left : right
                let b = ascending ? right : left
                switch key {
                case "Namespace": return a.namespace < b.namespace
                case "Restarts": return a.restarts < b.restarts
                case "Pod IP": return a.ip < b.ip
                case "Node": return a.node < b.node
                case "Age": return a.created > b.created
                default: return a.name < b.name
                }
            }
        }
        func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
            guard !silent else { return }
            silent = true
            defer { silent = false }
            reorder(tableView)
            refreshCells(tableView)
            select(tableView)
        }
        func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
        @objc func doubleClick(_ table: NSTableView) {
            guard !silent, rows.indices.contains(table.clickedRow) else { return }
            openLogs?(rows[table.clickedRow])
        }
        @objc func click(_ table: NSTableView) {
            guard !silent, rows.indices.contains(table.clickedRow) else { return }
            pick?(rows[table.clickedRow].uid)
        }
        fileprivate func menu(at index: Int) -> NSMenu? {
            guard !silent, rows.indices.contains(index), let canRunMenu, let runMenu else { return nil }
            let pod = rows[index]
            let menu = NSMenu()
            menu.autoenablesItems = false
            menu.allowsContextMenuPlugIns = false
            for action in PodRowAction.allCases {
                if action == .terminal || action == .copyName { menu.addItem(.separator()) }
                let target = PodMenuTarget { runMenu(pod, action) }
                let item = NSMenuItem(
                    title: action.title, action: #selector(PodMenuTarget.invoke), keyEquivalent: "")
                item.representedObject = target
                item.target = target
                item.isEnabled = canRunMenu(pod, action)
                menu.addItem(item)
            }
            return menu
        }
        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !silent, let view = notification.object as? NSTableView, rows.indices.contains(view.selectedRow)
            else { return }
            let row = rows[view.selectedRow].uid
            if row != selected { pick?(row) }
        }
        func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
            guard let column, rows.indices.contains(row) else { return nil }
            let id = column.identifier
            let cell: PodCell
            if let cached = tableView.makeView(withIdentifier: id, owner: self) as? PodCell {
                cell = cached
            } else {
                cell = PodCell(frame: NSRect(x: 0, y: 0, width: column.width, height: 25))
                cell.identifier = id
                let field = NSTextField(labelWithString: "")
                var leading: CGFloat = id.rawValue == "Name" ? 10 : 1
                switch id.rawValue {
                case "Ready", "Restarts", "CPU", "Memory", "Age":
                    field.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
                case "Status":
                    field.font = .systemFont(ofSize: 12, weight: .medium)
                    let icon = NSImageView(frame: NSRect(x: 1, y: 5, width: 14, height: 15))
                    icon.autoresizingMask = [.minYMargin, .maxYMargin]
                    icon.symbolConfiguration = .init(pointSize: 11.5, weight: .medium)
                    icon.setAccessibilityElement(false)
                    cell.addSubview(icon)
                    cell.imageView = icon
                    leading = 19
                default: field.font = .systemFont(ofSize: 12.5, weight: .regular)
                }
                field.lineBreakMode = id.rawValue == "Name" ? .byTruncatingMiddle : .byTruncatingTail
                field.maximumNumberOfLines = 1
                field.frame = NSRect(x: leading, y: 4, width: max(0, column.width - leading - 1), height: 17)
                field.autoresizingMask = [.width, .minYMargin, .maxYMargin]
                cell.addSubview(field)
                cell.textField = field
            }
            bind(cell, rows[row])
            return cell
        }
        private func bind(_ cell: PodCell, _ p: Pod) {
            guard let id = cell.identifier, let field = cell.textField else { return }
            var color = NSColor.labelColor
            var help: String?
            let label: String
            switch id.rawValue {
            case "Namespace": label = p.namespace
            case "CPU", "Memory":
                let sample = usage[p.uid]
                let text = id.rawValue == "CPU" ? sample?.cpuText : sample?.memoryText
                label = text.flatMap { $0.isEmpty ? nil : $0 } ?? "—"
                if label == "—" {
                    color = .secondaryLabelColor
                    help = "暂无此 Pod 的采样"
                }
            case "Ready":
                label = p.ready
                help = p.readinessHelp
                cell.theme = theme
                cell.states = p.containerStates
                let health = PodHealth(p.statusText)
                if health.needsAttention { color = health.ink(in: theme) }
            case "Status":
                label = p.statusText
                let health = PodHealth(label)
                color = health.ink(in: theme)
                if field.stringValue != label {
                    cell.imageView?.image = NSImage(systemSymbolName: health.symbol, accessibilityDescription: nil)
                }
                help = p.statusHelp
            case "Restarts":
                label = String(p.restarts)
                color = p.restarts == 0 ? .secondaryLabelColor : PodHealth.unready.ink(in: theme)
                help = "累计重启 \(p.restarts) 次，含初始化容器"
            case "Pod IP": label = p.ip
            case "Node": label = p.node
            case "Age":
                label = p.age
                color = .secondaryLabelColor
            default: label = p.name
            }
            if field.stringValue != label { field.stringValue = label }
            let tip = help ?? label
            if cell.toolTip != tip { cell.toolTip = tip }
            cell.ink = color
        }
    }
}

@MainActor private final class PodMenuTarget: NSObject {
    private let run: () -> Void
    init(_ run: @escaping () -> Void) { self.run = run }
    @objc func invoke() { run() }
}
