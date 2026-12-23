import AppKit

/// UTF-16 ranges in the original document. The final separator stays visible
/// so TextKit lays out the next sibling with its original indentation.
struct YAMLFold: Equatable, Sendable {
    let header: Int
    let contentEnd: Int
    let body: NSRange
    let hidden: NSRange
    let endsInBody: Bool

    init?(index: YAMLIndex, line: Int, length: Int) {
        guard index.lines.indices.contains(line), let end = index.lines[line].foldEnd else { return nil }
        header = index.lines[line].start
        contentEnd = NSMaxRange(index.lines[line].content)
        let lower = index.lines[line + 1].start
        let upper = end + 1 < index.lines.count ? index.lines[end + 1].start : length
        guard upper > lower else { return nil }
        body = NSRange(location: lower, length: upper - lower)
        hidden = NSRange(location: contentEnd, length: NSMaxRange(index.lines[end].content) - contentEnd)
        endsInBody = end + 1 == index.lines.count
    }

    private init(header: Int, contentEnd: Int, body: NSRange, hidden: NSRange, endsInBody: Bool) {
        self.header = header
        self.contentEnd = contentEnd
        self.body = body
        self.hidden = hidden
        self.endsInBody = endsInBody
    }

    func protects(_ edit: NSRange) -> Bool {
        if edit.length == 0 {
            return NSLocationInRange(edit.location, body) || endsInBody && edit.location == NSMaxRange(body)
        }
        return NSIntersectionRange(
            edit, NSRange(location: contentEnd, length: NSMaxRange(body) - contentEnd)
        ).length > 0
    }

    func moved(over edit: NSRange, delta: Int) -> YAMLFold? {
        // An insertion exactly at the header may change its indentation or key.
        if edit.location < header && NSMaxRange(edit) <= header {
            return YAMLFold(
                header: header + delta, contentEnd: contentEnd + delta,
                body: NSRange(location: body.location + delta, length: body.length),
                hidden: NSRange(location: hidden.location + delta, length: hidden.length), endsInBody: endsInBody)
        }
        if edit.location >= NSMaxRange(body), !endsInBody { return self }
        return nil
    }
}

/// All coordinates stay in the document. Only the ruler's list of visible
/// rows is projected. TextKit keeps the original character ranges.
struct YAMLProjection: Sendable {
    let source: YAMLIndex
    let visible: [Int]
    let offsets: [Int]
    let folds: Set<Int>
    var tokens: [YAMLToken] { source.tokens }

    init(_ index: YAMLIndex, folds: Set<Int>) {
        source = index
        self.folds = folds
        var rows: [Int] = []
        var row = 0
        while row < index.lines.count {
            rows.append(row)
            if let end = index.lines[row].foldEnd, folds.contains(row) {
                row = end + 1
            } else {
                row += 1
            }
        }
        visible = rows
        offsets = rows.map { index.lines[$0].start }
    }

    func row(_ location: Int) -> Int {
        var start = 0
        var end = offsets.count
        while start < end {
            let mid = (start + end) / 2
            if offsets[mid] <= location { start = mid + 1 } else { end = mid }
        }
        return max(0, start - 1)
    }

    func path(_ row: Int) -> [String] {
        guard visible.indices.contains(row) else { return [] }
        var crumb = [String]()
        var n: Int? = visible[row]
        while let i = n, crumb.count < 6 {
            let line = source.lines[i]
            if let key = line.key { crumb.append(String(key.prefix(55))) }
            n = line.parent
        }
        return crumb.reversed()
    }
}

/// Change glyph properties only. A fold never rewrites NSTextStorage or
/// inserts an attachment or marker into the contents, selection, or undo log.
@MainActor
final class YAMLFoldLayout: NSObject, @preconcurrency NSLayoutManagerDelegate, @preconcurrency NSTextStorageDelegate
{
    private(set) var sections: [YAMLFold] = []
    private var hidden: [NSRange] = []
    private var pending: NSRange?

    func set(_ next: [YAMLFold], in manager: NSLayoutManager?, length: Int) {
        let old = hidden
        update(next)
        let before = Set(old)
        let after = Set(hidden)
        for range in before.symmetricDifference(after) { invalidate(range, in: manager, length: length) }
        if let pending {
            self.pending = nil
            invalidate(pending, in: manager, length: length)
        }
    }

    private func update(_ next: [YAMLFold]) {
        sections = next.sorted { $0.header < $1.header }
        hidden = []
        for record in sections {
            if let last = hidden.last, NSMaxRange(last) >= record.hidden.location {
                hidden[hidden.count - 1] = NSUnionRange(last, record.hidden)
            } else {
                hidden.append(record.hidden)
            }
        }
    }

    private func invalidate(_ range: NSRange, in manager: NSLayoutManager?, length: Int) {
        let safe = NSIntersectionRange(range, NSRange(location: 0, length: length))
        guard safe.length > 0, let manager else { return }
        manager.invalidateGlyphs(forCharacterRange: safe, changeInLength: 0, actualCharacterRange: nil)
        manager.invalidateLayout(forCharacterRange: safe, actualCharacterRange: nil)
    }

    func textStorage(
        _ textStorage: NSTextStorage, willProcessEditing editedMask: NSTextStorageEditActions,
        range editedRange: NSRange, changeInLength delta: Int
    ) {
        guard editedMask.contains(.editedCharacters), !sections.isEmpty else { return }
        let oldRange = NSRange(location: editedRange.location, length: editedRange.length - delta)
        var surviving: [YAMLFold] = []
        for section in sections {
            if let moved = section.moved(over: oldRange, delta: delta) {
                surviving.append(moved)
            } else {
                // AppKit invalidates the edit itself. Schedule the remainder of
                // a removed fold for invalidation after processing has returned.
                let first = min(section.header, editedRange.location)
                let end = max(NSMaxRange(editedRange), NSMaxRange(section.body) + max(0, delta))
                let changed = NSRange(location: first, length: end - first)
                pending = pending.map { NSUnionRange($0, changed) } ?? changed
            }
        }
        update(surviving)
    }

    func layoutManager(
        _ manager: NSLayoutManager, shouldGenerateGlyphs glyphs: UnsafePointer<CGGlyph>,
        properties: UnsafePointer<NSLayoutManager.GlyphProperty>, characterIndexes: UnsafePointer<Int>,
        font: NSFont, forGlyphRange range: NSRange
    ) -> Int {
        guard range.length > 0, !hidden.isEmpty else { return 0 }
        // A glyph batch stays ordered by source character even for bidirectional
        // text. Binary search to the first folded span that could touch it.
        var left = 0
        var right = hidden.count
        while left < right {
            let mid = (left + right) / 2
            if NSMaxRange(hidden[mid]) <= characterIndexes[0] { left = mid + 1 } else { right = mid }
        }
        guard left < hidden.count, hidden[left].location <= characterIndexes[range.length - 1] else { return 0 }
        var substitute = Array(UnsafeBufferPointer(start: properties, count: range.length))
        for i in substitute.indices {
            let position = characterIndexes[i]
            while left < hidden.count, NSMaxRange(hidden[left]) <= position { left += 1 }
            if left == hidden.count { break }
            if position >= hidden[left].location { substitute[i] = .null }
        }
        substitute.withUnsafeBufferPointer {
            manager.setGlyphs(
                glyphs, properties: $0.baseAddress!, characterIndexes: characterIndexes, font: font,
                forGlyphRange: range)
        }
        return range.length
    }
}

extension YAMLKind {
    private static func pair(_ day: Int, _ night: Int) -> NSColor {
        NSColor(name: nil) { style in
            let value = style.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? night : day
            return NSColor(
                srgbRed: CGFloat(value >> 16) / 255, green: CGFloat((value >> 8) & 255) / 255,
                blue: CGFloat(value & 255) / 255, alpha: 1)
        }
    }
    static let palette: [YAMLKind: NSColor] = [
        .key: pair(0x7441a1, 0xc2a6ff), .string: pair(0xb62d28, 0xff9286),
        .number: pair(0x204ec3, 0x9baaff), .boolean: pair(0xad166e, 0xf777b6),
        .null: pair(0xad166e, 0xf777b6), .comment: pair(0x62786a, 0x8ba893),
        .punctuation: pair(0x434854, 0xbcc3cd), .anchor: pair(0x006a7f, 0x66d7e3),
        .tag: pair(0x8f5900, 0xffc077),
    ]
}
