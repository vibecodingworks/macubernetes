import AppKit

extension YAMLTextView {
    func visibleLines(_ body: (YAMLProjection, Int, NSRect) -> Void) {
        guard let page, !page.visible.isEmpty, let manager = layoutManager, let container = textContainer else {
            return
        }
        let origin = textContainerOrigin
        let rect = visibleRect.offsetBy(dx: -origin.x, dy: -origin.y)
        let glyphs = manager.glyphRange(forBoundingRect: rect, in: container)
        let chars = manager.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        let first = page.row(chars.location)
        let last = page.row(NSMaxRange(chars))
        guard first <= last else { return }
        let len = textStorage?.length ?? 0
        for i in first...min(last, first + 600) {
            let character = page.offsets[i]
            let line: NSRect
            if character < len {
                let glyph = manager.glyphIndexForCharacter(at: character)
                line = manager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
            } else {
                line = manager.extraLineFragmentRect
            }
            let box = line.offsetBy(dx: origin.x, dy: origin.y)
            if box.maxY >= visibleRect.minY && box.minY <= visibleRect.maxY && box.height > 0 { body(page, i, box) }
        }
    }

    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect.intersection(visibleRect))
        let full = visibleRect
        let text = folds.isEmpty ? nil : string as NSString
        visibleLines { index, row, box in
            let line = index.visible[row]
            let entry = index.source.lines[line]
            let band = NSRect(x: full.minX, y: box.minY, width: full.width, height: box.height)
            guard band.intersects(rect) else { return }
            if issue?.line == line + 1 {
                NSColor.systemRed.withAlphaComponent(0.10).setFill()
                band.fill()
            } else if row == selectedRow {
                palette.currentLine.setFill()
                band.fill()
            }
            NSColor.separatorColor.withAlphaComponent(0.28).setFill()
            for step in 0..<min(48, entry.indent / 2) {
                let x = floor(box.minX + CGFloat(step * 2) * cellWidth) + 0.5
                NSRect(x: x, y: box.minY, width: 0.5, height: box.height).fill()
            }
            if index.folds.contains(line), let end = entry.foldEnd, entry.content.length > 0,
                let text, NSMaxRange(entry.content) <= text.length,
                let manager = layoutManager, let container = textContainer
            {
                let last = text.rangeOfComposedCharacterSequence(at: NSMaxRange(entry.content) - 1)
                let glyphs = manager.glyphRange(forCharacterRange: last, actualCharacterRange: nil)
                let mark = manager.boundingRect(forGlyphRange: glyphs, in: container)
                    .offsetBy(dx: textContainerOrigin.x, dy: textContainerOrigin.y)
                let count = "⋯ \(end - line) 行" as NSString
                let style: [NSAttributedString.Key: Any] = [
                    .font: NSFont.monospacedSystemFont(ofSize: font?.pointSize ?? 13, weight: .regular),
                    .foregroundColor: palette.lineNumber,
                ]
                let size = count.size(withAttributes: style)
                let x = mark.maxX + cellWidth
                if x + size.width < full.maxX {
                    let y = mark.midY - size.height / 2
                    // Drawn decoration only. It is never selectable or part of NSTextStorage.
                    count.draw(at: NSPoint(x: x, y: y), withAttributes: style)
                }
            }
        }
    }
}

@MainActor final class YAMLGutter: NSRulerView {
    weak var editor: YAMLTextView?
    private var actions = [(CGRect, Int)]()
    override var isFlipped: Bool { true }
    override func drawHashMarksAndLabels(in rect: NSRect) {
        actions = []
        guard let editor else { return }
        let colors = editor.palette
        (colors.gutter ?? colors.background).setFill()
        rect.intersection(bounds).fill()
        if colors.gutter == nil {
            NSColor.labelColor.withAlphaComponent(0.025).setFill()
            rect.intersection(bounds).fill()
        }
        NSColor.separatorColor.setFill()
        NSRect(x: bounds.width - 0.5, y: bounds.minY, width: 0.5, height: bounds.height).fill()
        let font = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
        editor.visibleLines { page, i, box in
            let row = page.visible[i]
            let here = convert(box, from: editor)
            let current = editor.selectedRow == i
            let error = editor.issue?.line == row + 1
            let color = error ? NSColor.systemRed : current ? colors.foreground : colors.lineNumber
            let number = String(row + 1) as NSString
            let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
            let size = number.size(withAttributes: attrs)
            number.draw(
                at: NSPoint(x: bounds.width - 23 - size.width, y: floor(here.midY - size.height / 2)),
                withAttributes: attrs)
            let cx = bounds.width - 11
            let cy = here.midY
            if page.source.lines[row].foldEnd != nil {
                let folded = editor.folds.contains(row)
                let path = NSBezierPath()
                path.lineWidth = 1.2
                path.lineCapStyle = .round
                path.lineJoinStyle = .round
                path.move(to: NSPoint(x: cx - (folded ? 1.5 : 3.3), y: cy - (folded ? 3.3 : 1.5)))
                path.line(to: NSPoint(x: cx + (folded ? 1.8 : 0), y: cy + (folded ? 0 : 1.8)))
                path.line(to: NSPoint(x: cx + (folded ? -1.5 : 3.3), y: cy + (folded ? 3.3 : -1.5)))
                (folded ? colors.fold : colors.lineNumber).setStroke()
                path.stroke()
                actions.append((NSRect(x: cx - 10, y: here.minY, width: 20, height: here.height), row))
            } else if error {
                color.setFill()
                NSBezierPath(ovalIn: NSRect(x: cx - 3.5, y: cy - 3.5, width: 7, height: 7)).fill()
            }
        }
    }
    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if let item = actions.first(where: { $0.0.contains(p) }) {
            editor?.fold(item.1)
            return
        }
        guard let editor else { return }
        var line: Int?
        editor.visibleLines { page, i, box in
            if abs(self.convert(box, from: editor).midY - p.y) < box.height / 2 { line = page.visible[i] + 1 }
        }
        if let line { editor.jump(line) }
    }
}
