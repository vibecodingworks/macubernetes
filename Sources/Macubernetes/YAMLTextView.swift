import AppKit

struct YAMLPalette {
    let theme: WorkspaceTheme
    let background, foreground, lineNumber, currentLine, fold: NSColor
    let gutter: NSColor?
    let syntax: [YAMLKind: NSColor]

    init(_ theme: WorkspaceTheme) {
        self.theme = theme
        background = theme.color("yaml.background") ?? .textBackgroundColor
        foreground = theme.color("yaml.foreground") ?? .textColor
        gutter = theme.color("yaml.gutter")
        lineNumber = theme.color("yaml.lineNumber") ?? .secondaryLabelColor
        currentLine = theme.color("yaml.currentLine") ?? NSColor.labelColor.withAlphaComponent(0.048)
        fold = theme.color("yaml.key") ?? .controlAccentColor
        var syntax = YAMLKind.palette
        for kind in YAMLKind.allCases {
            if let color = theme.color("yaml." + kind.rawValue) { syntax[kind] = color }
        }
        self.syntax = syntax
    }
}

@MainActor final class YAMLTextView: NSTextView {
    weak var navigation: YAMLNavigation?
    var indentWidth = 2
    private var indentUnit: String { String(repeating: " ", count: indentWidth) }
    weak var gutter: YAMLGutter?
    private var analysis: Task<Void, Never>?
    private var request = UUID()
    private(set) var raw = ""
    private(set) var page: YAMLProjection?
    private let folding = YAMLFoldLayout()
    var folds: Set<Int> { page?.folds ?? [] }
    private(set) var selectedRow = 0
    var change: ((String) -> Void)?
    var cellWidth: CGFloat = 8
    private var painted: NSRange?
    var issue: YAMLDiagnostic? {
        didSet {
            gutter?.needsDisplay = true
            needsDisplay = true
        }
    }
    private var wrapping: Bool?
    private(set) var palette = YAMLPalette(.system)
    private var appliedAppearance: String?

    func applyTheme(_ theme: WorkspaceTheme, appearance: String) {
        guard let scroll = enclosingScrollView, palette.theme != theme || appliedAppearance != appearance else {
            return
        }
        appliedAppearance = appearance
        palette = YAMLPalette(theme)
        scroll.appearance =
            appearance == "dark" ? NSAppearance(named: .darkAqua)
            : appearance == "light" ? NSAppearance(named: .aqua) : nil
        scroll.backgroundColor = palette.background
        backgroundColor = palette.background
        insertionPointColor = palette.foreground
        // Color changes only touch the visible TextKit overlay, never the draft or its undo history.
        if let painted, NSMaxRange(painted) <= (textStorage?.length ?? 0) {
            layoutManager?.removeTemporaryAttribute(.foregroundColor, forCharacterRange: painted)
        }
        painted = nil
        refresh()
    }

    static func inWindow(_ window: NSWindow) -> YAMLTextView? {
        func walk(_ v: NSView?) -> YAMLTextView? {
            guard let v else { return nil }
            if let result = v as? YAMLTextView { return result }
            for child in v.subviews { if let t = walk(child) { return t } }
            return nil
        }
        return walk(window.contentView)
    }
    func showSearch(replace: Bool = false) {
        expand()
        window?.makeFirstResponder(self)
        let item = NSMenuItem()
        item.tag =
            (replace && isEditable
            ? NSTextFinder.Action.showReplaceInterface : NSTextFinder.Action.showFindInterface).rawValue
        performTextFinderAction(item)
    }
    func configure(wrap: Bool, size: Int) {
        guard let scroll = enclosingScrollView else { return }
        let font = NSFont.monospacedSystemFont(ofSize: CGFloat(size), weight: .regular)
        let resized = self.font?.pointSize != font.pointSize
        guard wrapping != wrap || resized else { return }
        wrapping = wrap
        cellWidth = ("0" as NSString).size(withAttributes: [.font: font]).width
        let paragraph = NSMutableParagraphStyle()
        paragraph.minimumLineHeight = ceil(font.ascender - font.descender) + 4
        paragraph.lineBreakMode = .byCharWrapping
        paragraph.tabStops = []
        paragraph.defaultTabInterval = cellWidth * 2
        defaultParagraphStyle = paragraph
        self.font = font
        typingAttributes = [.font: font, .foregroundColor: NSColor.textColor, .paragraphStyle: paragraph]
        if let storage = textStorage {
            storage.addAttributes(typingAttributes, range: NSRange(location: 0, length: storage.length))
        }
        scroll.hasHorizontalScroller = !wrap
        isHorizontallyResizable = !wrap
        autoresizingMask = wrap ? [.width] : []
        textContainer?.widthTracksTextView = wrap
        textContainer?.containerSize = NSSize(
            width: wrap ? max(1, scroll.contentSize.width - 20) : 10_000_000,
            height: CGFloat.greatestFiniteMagnitude)
        setFrameSize(NSSize(width: max(1, scroll.contentSize.width), height: max(1, scroll.contentSize.height)))
        painted = nil
        refresh()
    }

    func load(_ text: String) {
        guard !raw.utf8.elementsEqual(text.utf8) || page == nil && analysis == nil else { return }
        raw = text
        if let layoutManager { layoutManager.delegate = folding }
        if let textStorage { textStorage.delegate = folding }
        folding.set([], in: layoutManager, length: textStorage?.length ?? 0)
        string = text
        if !text.isEmpty {
            textStorage?.addAttributes(
                typingAttributes, range: NSRange(location: 0, length: (text as NSString).length))
        }
        setSelectedRange(NSRange(location: 0, length: 0))
        scrollToBeginningOfDocument(nil)
        analyze(delay: false)
    }
    override func didChangeText() {
        super.didChangeText()
        guard isEditable else { return }
        raw = string
        change?(raw)
        analyze(delay: true)
    }
    private func analyze(delay: Bool) {
        analysis?.cancel()
        let key = UUID()
        request = key
        let source = raw
        page = nil
        painted = nil
        analysis = Task { [weak self] in
            if delay { try? await Task.sleep(for: .milliseconds(85)) }
            guard !Task.isCancelled else { return }
            let value = await Task.detached(priority: .userInitiated) {
                YAMLLexer.scan(source)
            }.value
            guard !Task.isCancelled, let self, self.request == key else { return }
            self.analysis = nil
            let records = Set(self.folding.sections.map(\.header))
            let restored = Set(value.lines.indices.filter { records.contains(value.lines[$0].start) })
            self.install(value, folds: restored, validating: true)
        }
    }
    private func install(_ index: YAMLIndex, folds: Set<Int>, validating: Bool = false) {
        let length = textStorage?.length ?? 0
        let previous = Dictionary(uniqueKeysWithValues: folding.sections.map { ($0.header, $0) })
        var kept = Set<Int>()
        let records = folds.compactMap { row -> YAMLFold? in
            guard let fold = YAMLFold(index: index, line: row, length: length),
                !validating || previous[fold.header] == fold
            else { return nil }
            kept.insert(row)
            return fold
        }
        page = YAMLProjection(index, folds: kept)
        folding.set(records, in: layoutManager, length: length)
        painted = nil
        if let manager = layoutManager, let store = textStorage {
            manager.removeTemporaryAttribute(
                .foregroundColor, forCharacterRange: NSRange(location: 0, length: store.length))
        }
        refresh()
        selectionChanged()
    }
    func refresh() {
        needsDisplay = true
        gutter?.needsDisplay = true
        guard let page, let manager = layoutManager, let container = textContainer, let storage = textStorage,
            storage.length > 0, visibleRect.width > 0
        else { return }
        let inset = textContainerOrigin
        let rect = visibleRect.offsetBy(dx: -inset.x, dy: -inset.y).insetBy(dx: 0, dy: -200)
        let range = manager.characterRange(
            forGlyphRange: manager.glyphRange(forBoundingRect: rect, in: container), actualGlyphRange: nil)
        if let painted, NSEqualRanges(painted, range) { return }
        if let painted, NSMaxRange(painted) <= storage.length {
            manager.removeTemporaryAttribute(.foregroundColor, forCharacterRange: painted)
        }
        painted = range
        if range.length > 0 {
            manager.addTemporaryAttribute(.foregroundColor, value: palette.foreground, forCharacterRange: range)
        }
        var lo = 0
        var hi = page.tokens.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if NSMaxRange(page.tokens[mid].range) <= range.location { lo = mid + 1 } else { hi = mid }
        }
        for token in page.tokens[lo...] {
            if token.range.location >= NSMaxRange(range) { break }
            let hit = NSIntersectionRange(token.range, range)
            if hit.length > 0, NSMaxRange(hit) <= storage.length, let color = palette.syntax[token.kind] {
                manager.addTemporaryAttribute(.foregroundColor, value: color, forCharacterRange: hit)
            }
        }
    }
    func selectionChanged() {
        guard let page, !page.visible.isEmpty else { return }
        let cursor = selectedRange().location
        guard cursor != NSNotFound else { return }
        let row = page.row(cursor)
        selectedRow = row
        let source = page.source.lines[page.visible[row]]
        let column = max(1, min(source.content.length, cursor - source.start) + 1)
        navigation?.position(line: page.visible[row] + 1, column: column, path: page.path(row))
        gutter?.needsDisplay = true
        needsDisplay = true
    }
    func jump(_ target: Int, column: Int = 1) {
        guard let page, !page.visible.isEmpty else { return }
        let line = min(max(0, target - 1), page.source.lines.count - 1)
        if !page.visible.contains(line) {
            let enclosing = folds.filter { row in
                row < line && (page.source.lines[row].foldEnd ?? row) >= line
            }
            install(page.source, folds: folds.subtracting(enclosing))
        }
        let entry = page.source.lines[line]
        let loc = entry.start + max(0, min(column - 1, entry.content.length))
        let caret = NSRange(location: loc, length: 0)
        window?.makeFirstResponder(self)
        setSelectedRange(caret)
        scrollRangeToVisible(caret)
        selectionChanged()
    }

    func fold(_ line: Int) {
        guard !hasMarkedText(), let page,
            let fold = YAMLFold(index: page.source, line: line, length: textStorage?.length ?? 0)
        else { return }
        var active = folds
        if active.insert(line).inserted {
            // A selection which overlaps the new fold should never silently
            // become an invisible target of the next keypress.
            if selectedRanges.contains(where: { fold.protects($0.rangeValue) }) {
                setSelectedRange(NSRange(location: fold.contentEnd, length: 0))
            }
        } else {
            active.remove(line)
        }
        install(page.source, folds: active)
    }

    func expand() {
        guard !folding.sections.isEmpty else { return }
        if let page {
            install(page.source, folds: [])
        } else {
            folding.set([], in: layoutManager, length: textStorage?.length ?? 0)
        }
    }

    private func permitsFoldedEdit(_ edits: [NSRange]) -> Bool {
        let records = folding.sections
        let covered = records.filter { fold in edits.contains(where: fold.protects) }
        guard !covered.isEmpty else { return true }
        let unsafe = Set(covered.map(\.header))
        if let page {
            install(page.source, folds: folds.filter { !unsafe.contains(page.source.lines[$0].start) })
        } else {
            folding.set(
                records.filter { !unsafe.contains($0.header) }, in: layoutManager, length: textStorage?.length ?? 0)
        }
        // Undo is already a deliberate request to modify the original source.
        // For typing/deletion, reveal the actual target before permitting it.
        return undoManager?.isUndoing == true || undoManager?.isRedoing == true
    }

    override func shouldChangeText(in affectedCharRange: NSRange, replacementString: String?) -> Bool {
        if replacementString != nil, !permitsFoldedEdit([affectedCharRange]) { return false }
        return super.shouldChangeText(in: affectedCharRange, replacementString: replacementString)
    }

    override func shouldChangeText(inRanges affectedRanges: [NSValue], replacementStrings: [String]?) -> Bool {
        if replacementStrings != nil, !permitsFoldedEdit(affectedRanges.map(\.rangeValue)) { return false }
        return super.shouldChangeText(inRanges: affectedRanges, replacementStrings: replacementStrings)
    }

    private func moveAcrossFold(forward: Bool) -> Bool {
        guard selectedRange().length == 0, !hasMarkedText() else { return false }
        let location = selectedRange().location
        guard
            let section = folding.sections.first(where: { fold in
                if forward { return !fold.endsInBody && location == fold.contentEnd }
                return location == NSMaxRange(fold.body)
            })
        else { return false }
        let position = forward ? NSMaxRange(section.body) : section.contentEnd
        let range = NSRange(location: position, length: 0)
        setSelectedRange(range)
        scrollRangeToVisible(range)
        selectionChanged()
        return true
    }

    override func moveRight(_ sender: Any?) {
        if !moveAcrossFold(forward: true) { super.moveRight(sender) }
    }

    override func moveLeft(_ sender: Any?) {
        if !moveAcrossFold(forward: false) { super.moveLeft(sender) }
    }

    override func insertNewline(_ sender: Any?) {
        guard isEditable, !hasMarkedText() else {
            super.insertNewline(sender)
            return
        }
        let text = string as NSString
        let selection = selectedRange()
        let start = text.lineRange(for: NSRange(location: selection.location, length: 0)).location
        let before = text.substring(with: NSRange(location: start, length: selection.location - start))
        let trimmed = before.trimmingCharacters(in: .whitespaces)
        var indent = String(before.prefix(while: { $0 == " " }))
        if trimmed.hasSuffix(":") || trimmed == "-" { indent += indentUnit }
        insertText("\n" + indent, replacementRange: selection)
    }
    override func insertTab(_ sender: Any?) {
        guard isEditable else {
            super.insertTab(sender)
            return
        }
        if selectedRange().length == 0 {
            insertText(indentUnit, replacementRange: selectedRange())
        } else {
            shift(false)
        }
    }
    override func insertBacktab(_ sender: Any?) {
        guard isEditable else {
            super.insertBacktab(sender)
            return
        }
        shift(true)
    }
    func shift(_ remove: Bool) {
        guard isEditable else { return }
        let selection = selectedRange()
        let text = string as NSString
        let r = text.lineRange(for: selection)
        let original = text.substring(with: r)
        var parts = original.components(separatedBy: "\n")
        let trailing = parts.count > 1 && parts.last == ""
        if trailing { parts.removeLast() }
        let replacement =
            parts.map { line -> String in
                if !remove { return indentUnit + line }
                return String(line.dropFirst(line.prefix(indentWidth).prefix(while: { $0 == " " }).count))
            }.joined(separator: "\n") + (trailing ? "\n" : "")
        guard replacement != original else { return }
        insertText(replacement, replacementRange: r)
        let length = (replacement as NSString).length
        if selection.length > 0 {
            setSelectedRange(NSRange(location: r.location, length: length))
        } else {
            setSelectedRange(NSRange(location: max(r.location, selection.location + length - r.length), length: 0))
        }
    }
    deinit { analysis?.cancel() }
}
