import AppKit

@MainActor private final class YAMLFoldingUndo: NSObject, NSTextViewDelegate {
    let store = UndoManager()
    func undoManager(for view: NSTextView) -> UndoManager? { store }
}

@MainActor func checkYAMLFolding() async throws {
    func expect(_ passed: @autoclosure () -> Bool, _ reason: String) throws {
        if !passed() { throw Failure("YAML 折叠 · " + reason) }
    }
    let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 650, height: 320))
    let container = NSTextContainer(containerSize: NSSize(width: 650, height: CGFloat.greatestFiniteMagnitude))
    let storage = NSTextStorage()
    let manager = NSLayoutManager()
    storage.addLayoutManager(manager)
    manager.addTextContainer(container)
    let view = YAMLTextView(frame: scroll.contentView.bounds, textContainer: container)
    view.isRichText = false
    view.isEditable = true
    view.allowsUndo = true
    let history = YAMLFoldingUndo()
    view.delegate = history
    scroll.documentView = view
    view.configure(wrap: true, size: 13)

    func indexed() async throws {
        for _ in 0..<90 {
            if view.page != nil { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw Failure("YAML 折叠 · 文档未建立索引")
    }
    func visualLines() -> Int {
        manager.ensureLayout(for: container)
        var count = 0
        manager.enumerateLineFragments(forGlyphRange: manager.glyphRange(for: container)) { _, _, _, _, _ in
            count += 1
        }
        return count
    }
    let original = [
        "kind: ConfigMap", "data:", "  script: |", "    🚀\tfirst", "    下一行", "  message: retained", "tail: ok", "",
    ].joined(separator: "\r\n")
    var echoed: [String] = []
    view.change = { echoed.append($0) }
    view.load(original)
    try await indexed()
    let unfolded = visualLines()
    view.fold(2)
    try expect(view.folds == [2] && visualLines() == unfolded - 2, "文字没有在编辑模式折起")
    view.fold(1)
    try expect(view.folds == [1, 2] && visualLines() == unfolded - 4, "父子折叠的可见行数错误")
    try expect(echoed.isEmpty && view.string.utf8.elementsEqual(original.utf8), "折叠修改了草稿")
    view.fold(1)
    try expect(view.folds == [2] && visualLines() == unfolded - 2, "展开父级丢失子级折叠")
    view.fold(1)
    let header = (original as NSString).range(of: "kind: ConfigMap")
    let next = "kind: CustomResource"
    history.store.beginUndoGrouping()
    view.insertText(next, replacementRange: header)
    view.breakUndoCoalescing()
    history.store.endUndoGrouping()
    try await indexed()
    let edited = original.replacingOccurrences(of: "kind: ConfigMap", with: next)
    try expect(view.folds == [1, 2] && visualLines() == unfolded - 4, "普通编辑丢失折叠")
    try expect(view.string.utf8.elementsEqual(edited.utf8) && echoed.last == edited, "普通编辑改写了隐藏正文")
    try expect(history.store.canUndo, "普通编辑没有创建撤销记录")
    let previousSelection = view.selectedRanges
    let changeCount = echoed.count
    let custom = try WorkspaceTheme.parse(
        Data(##"{"version":1,"name":"Test","colors":{"yaml":{"key":{"light":"#006699","dark":"#58CCFF"}}}}"##.utf8),
        id: "test")
    view.applyTheme(custom, appearance: "dark")
    let key = manager.temporaryAttribute(.foregroundColor, atCharacterIndex: 0, effectiveRange: nil) as? NSColor
    try expect(
        key == view.palette.syntax[.key] && key != YAMLKind.palette[.key]
            && view.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua,
        "切换配色没有刷新可见的语法高亮")
    view.applyTheme(.system, appearance: "system")
    try expect(
        echoed.count == changeCount && previousSelection == view.selectedRanges && view.folds == [1, 2]
            && view.string.utf8.elementsEqual(edited.utf8) && history.store.canUndo,
        "切换配色修改了草稿、选择、折叠或撤销历史")
    history.store.undo()
    try await indexed()
    try expect(view.string.utf8.elementsEqual(original.utf8) && view.folds == [1, 2], "撤销影响隐藏正文")
    history.store.redo()
    try await indexed()
    try expect(view.string.utf8.elementsEqual(edited.utf8) && view.folds == [1, 2], "重做影响隐藏正文")

    let headerEnd = NSMaxRange((edited as NSString).range(of: "data:"))
    let nextRow = (edited as NSString).range(of: "tail:").location
    view.setSelectedRange(NSRange(location: headerEnd, length: 0))
    view.moveRight(nil)
    try expect(view.selectedRange().location == nextRow, "方向键没有跳过隐藏行")
    view.moveLeft(nil)
    try expect(view.selectedRange().location == headerEnd, "反向移动没有返回折叠行")

    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    view.setSelectedRange(NSRange(location: 0, length: (edited as NSString).length))
    try expect(view.writeSelection(to: board, types: view.writablePasteboardTypes), "没有复制选定文本")
    try expect(board.string(forType: .string)?.utf8.elementsEqual(edited.utf8) == true, "复制丢失了隐藏正文")

    let protected = (edited as NSString).range(of: "  script")
    let before = echoed.count
    view.insertText("", replacementRange: protected)
    try expect(view.string.utf8.elementsEqual(edited.utf8) && echoed.count == before, "折叠时删除了隐藏正文")
    try expect(!view.folds.contains(1), "跨折叠区修改没有先展开")
    view.fold(1)
    let tail = (edited as NSString).range(of: "tail:").location
    view.setSelectedRange(NSRange(location: tail, length: 0))
    view.deleteBackward(nil)
    try expect(!view.folds.contains(1) && view.string.utf8.elementsEqual(edited.utf8), "折叠边界退格删除了隐藏正文")

    view.fold(1)
    view.jump(5)
    let target = (edited as NSString).range(of: "    下一行").location
    try expect(view.folds.isEmpty && view.selectedRange().location == target, "跳转没有展开并定位至物理行")

    view.fold(1)
    let ime = (edited as NSString).range(of: "ok")
    view.setSelectedRange(ime)
    view.setMarkedText("中文", selectedRange: NSRange(location: 2, length: 0), replacementRange: ime)
    try expect(view.hasMarkedText(), "文本输入法没有建立组合文本")
    view.unmarkText()
    try await indexed()
    try expect(
        view.folds.contains(1)
            && view.string.utf8.elementsEqual(edited.replacingOccurrences(of: "tail: ok", with: "tail: 中文").utf8),
        "组合文本影响折叠区"
    )

    let final = "head:\n  last: 🚀"
    view.load(final)
    try await indexed()
    view.fold(0)
    let finalEnd = (final as NSString).length
    view.insertText("追加", replacementRange: NSRange(location: finalEnd, length: 0))
    try expect(view.folds.isEmpty && view.string.utf8.elementsEqual(final.utf8), "折叠末行的文末输入没有先展开")
    print("PASS YAML AppKit folding preserves the source during editing, undo, copying and input composition")
}
