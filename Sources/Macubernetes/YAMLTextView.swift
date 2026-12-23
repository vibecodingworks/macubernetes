import AppKit

@MainActor final class YAMLTextView: NSTextView {
    weak var navigation: YAMLNavigation?
    var indentWidth = 2
    private var indentUnit: String { String(repeating: " ", count: indentWidth) }
    weak var gutter: YAMLGutter?
    private var analysis: Task<Void, Never>?
    private var request = UUID()
    private(set) var raw = ""
    private(set) var page: YAMLProjection?
    private(set) var folds = Set<Int>()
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
        if !folds.isEmpty { expand() }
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
        folds = []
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
                YAMLProjection(source, index: YAMLLexer.scan(source), folds: [])
            }.value
            guard !Task.isCancelled, let self, self.request == key else { return }
            self.analysis = nil
            self.install(value)
        }
    }
    private func install(_ result: YAMLProjection) {
        page = result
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
        var lo = 0
        var hi = page.tokens.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if NSMaxRange(page.tokens[mid].range) <= range.location { lo = mid + 1 } else { hi = mid }
        }
        for token in page.tokens[lo...] {
            if token.range.location >= NSMaxRange(range) { break }
            let hit = NSIntersectionRange(token.range, range)
            if hit.length > 0, NSMaxRange(hit) <= storage.length, let color = YAMLKind.palette[token.kind] {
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
        let column = max(1, cursor - page.offsets[row] + 1)
        navigation?.position(line: page.visible[row] + 1, column: column, path: page.path(row))
        gutter?.needsDisplay = true
        needsDisplay = true
    }
    func jump(_ target: Int, column: Int = 1) {
        guard let page, !page.visible.isEmpty else { return }
        let line = min(max(0, target - 1), page.source.lines.count - 1)
        if !page.visible.contains(line) { expand() }
        guard let shown = self.page, let v = shown.visible.firstIndex(of: line) else { return }
        let loc = shown.offsets[v] + max(0, min(column - 1, shown.source.lines[line].content.length))
        let caret = NSRange(location: loc, length: 0)
        window?.makeFirstResponder(self)
        setSelectedRange(caret)
        scrollRangeToVisible(caret)
        selectionChanged()
    }
    func fold(_ line: Int) {
        guard !isEditable, let page, page.source.lines.indices.contains(line),
            page.source.lines[line].foldEnd != nil
        else { return }
        if !folds.insert(line).inserted { folds.remove(line) }
        rebuild(page.source, line)
    }
    func expand() {
        guard !folds.isEmpty, let page else { return }
        let line = page.visible[selectedRow]
        folds = []
        rebuild(page.source, line)
    }
    private func rebuild(_ index: YAMLIndex, _ line: Int) {
        guard !isEditable else { return }
        let result = YAMLProjection(raw, index: index, folds: folds)
        let offset = visibleRect.origin
        page = nil
        string = result.display
        textStorage?.addAttributes(
            typingAttributes, range: NSRange(location: 0, length: (string as NSString).length))
        install(result)
        if let v = result.visible.firstIndex(of: line) {
            setSelectedRange(NSRange(location: result.offsets[v], length: 0))
        }
        scroll(offset)
        selectionChanged()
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
