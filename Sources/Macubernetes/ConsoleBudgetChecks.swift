import AppKit

/// Exercise the same off-main rendering and overlap check as the live console.
func checkConsoleBudget() throws {
    let format = LogFormat(dark: true, timestamps: true, colors: true, size: 13, query: "状态", level: nil)
    let colors = String(repeating: "\u{1b}[31mA\u{1b}[32mB", count: 36) + "\u{1b}[0m"
    let matches = String(repeating: "🚀状态", count: 4)
    func snapshot(_ start: Int, dense: Bool) throws -> ConsoleFrame {
        var source = ""
        for i in start..<(start + 2000) {
            let body = dense || i == start + 1999 ? colors + matches : "状态"
            source += "2026-12-23T12:04:05.202Z INFO \(i) \(body)\n"
        }
        guard source.utf8.count <= 1 << 20 else { throw Failure("console fixture exceeds window") }
        let frame = try ConsoleFrame.make(source, format: format)
        guard frame.offsets.count == 2000, let last = frame.offsets.last else {
            throw Failure("console budget dropped log records")
        }
        let text = frame.content.string as NSString
        let row = NSRange(location: last, length: text.length - last)
        let color = text.range(of: "AB", range: row)
        let match = text.range(of: "状态", range: row)
        guard color.location != NSNotFound, match.location != NSNotFound,
            frame.content.attribute(.foregroundColor, at: color.location, effectiveRange: nil) as? NSColor
                == format.ansi(.indexed(1)),
            frame.content.attribute(.backgroundColor, at: match.location, effectiveRange: nil) != nil
        else { throw Failure("console budget starved newest record") }
        var hits = 0
        frame.content.enumerateAttribute(.backgroundColor, in: NSRange(location: 0, length: text.length)) {
            value, _, _ in
            if value != nil { hits += 1 }
        }
        guard hits <= ConsoleFrame.highlightBudget, hits >= 2000 else {
            throw Failure("console highlight budget")
        }
        if !dense {
            guard hits == 2003,
                frame.content.attribute(.foregroundColor, at: color.location + 71, effectiveRange: nil) as? NSColor
                    == format.ansi(.indexed(2))
            else { throw Failure("sparse log formatting clipped unnecessarily") }
        }
        return frame
    }

    let old = try snapshot(0, dense: true)
    let new = try snapshot(200, dense: true)
    guard let edit = ConsoleEdit(base: UUID(), old: old, new: new),
        edit.remove == old.offsets[200], edit.keep == old.content.length - edit.remove
    else { throw Failure("rolling console lost its styled overlap") }
    _ = try snapshot(0, dense: false)
    print("PASS 2000-line console ANSI and search budgets, sparse styles and 1800 retained rows")
}
