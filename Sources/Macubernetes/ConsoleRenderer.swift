import AppKit

struct LogFormat: Equatable, Sendable {
    let dark, timestamps, colors: Bool
    let size: Int
    let query: String
    let level: LogLevel?
    var theme: WorkspaceTheme = .system

    func color(_ darkRGB: Int, _ lightRGB: Int) -> NSColor {
        let rgb = dark ? darkRGB : lightRGB
        return NSColor(
            srgbRed: CGFloat((rgb >> 16) & 255) / 255,
            green: CGFloat((rgb >> 8) & 255) / 255, blue: CGFloat(rgb & 255) / 255, alpha: 1)
    }
    var background: NSColor { theme.color("console.background", dark: dark) ?? color(0x17191e, 0xfafafc) }
    var foreground: NSColor { theme.color("console.foreground", dark: dark) ?? color(0xdce0e7, 0x20232b) }
    var muted: NSColor { theme.color("console.muted", dark: dark) ?? color(0x8693a7, 0x6c7483) }

    func ansi(_ value: LogColor) -> NSColor {
        var components: (Int, Int, Int)
        switch value {
        case .rgb(let r, let g, let b): components = (r, g, b)
        case .indexed(let n):
            if n < 16 {
                let night = [
                    0x353a46, 0xff717b, 0x72d9a6, 0xffc166, 0x74adff, 0xd9a0ff, 0x69d8ea, 0xe6e9ed,
                    0x858ea2, 0xff959f, 0x93f2ba, 0xffda85, 0x97c6ff, 0xf1bdff, 0x97edf6, 0xffffff,
                ]
                let day = [
                    0x14171b, 0xbf283c, 0x057948, 0x956010, 0x215bbb, 0x8737b3, 0x067684, 0x565c67,
                    0x697080, 0xd7374c, 0x048354, 0x9c640c, 0x175ace, 0x932aba, 0x057883, 0x5b6071,
                ]
                return color(night[n], day[n])
            }
            if n < 232 {
                func component(_ v: Int) -> Int { v == 0 ? 0 : 55 + 40 * v }
                let v = n - 16
                components = (component(v / 36), component((v / 6) % 6), component(v % 6))
            } else {
                let c = 8 + 10 * (n - 232)
                components = (c, c, c)
            }
        }
        return NSColor(
            srgbRed: CGFloat(components.0) / 255, green: CGFloat(components.1) / 255,
            blue: CGFloat(components.2) / 255, alpha: 1)
    }
    func tint(_ level: LogLevel) -> NSColor {
        if let custom = theme.color("console." + level.rawValue, dark: dark) { return custom }
        switch level {
        case .debug: return ansi(.indexed(4))
        case .trace: return muted
        case .info: return ansi(.indexed(2))
        case .warn: return ansi(.indexed(3))
        case .error: return ansi(.indexed(1))
        case .fatal: return ansi(.indexed(5))
        }
    }
}

// Fully immutable after rendering. No view or layout manager crosses threads.
final class ConsoleFrame: @unchecked Sendable {
    static let highlightBudget = 3500

    let content: NSAttributedString
    let offsets: [Int]
    let total: Int
    let format: LogFormat
    let lineHeight: CGFloat
    let counts: [LogLevel: Int]
    init(
        _ text: NSAttributedString, _ offsets: [Int], _ total: Int, _ format: LogFormat,
        _ height: CGFloat, _ counts: [LogLevel: Int]
    ) {
        self.content = text
        self.offsets = offsets
        self.total = total
        self.format = format
        self.lineHeight = height
        self.counts = counts
    }

    static func make(_ raw: String, format: LogFormat) throws -> ConsoleFrame {
        try Task.checkCancellation()
        let lines = LogDecoder.decode(raw)
        try Task.checkCancellation()
        let size = CGFloat(format.size)
        let font = NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
        let bold = NSFont.monospacedSystemFont(ofSize: size, weight: .bold)
        let paragraph = NSMutableParagraphStyle()
        let height = ceil(font.ascender - font.descender) + 5
        paragraph.minimumLineHeight = height
        paragraph.lineBreakMode = .byCharWrapping
        let width = ("0" as NSString).size(withAttributes: [.font: font]).width
        if format.timestamps { paragraph.headIndent = width * 14 }
        paragraph.defaultTabInterval = 4 * width
        paragraph.tabStops = []
        let base: [NSAttributedString.Key: Any] = [
            .font: font, .foregroundColor: format.foreground,
            .paragraphStyle: paragraph.copy() as! NSParagraphStyle,
        ]
        let text = NSMutableAttributedString()
        var counts = [LogLevel: Int]()
        var offsets = [Int]()
        let needle = format.query
        var firstMatches = [NSRange]()
        var attributes = [LogStyle: [NSAttributedString.Key: Any]]()
        let hit: [NSAttributedString.Key: Any] = [
            .backgroundColor: format.color(0x705729, 0xffdf8c), .foregroundColor: format.color(0xfff4bc, 0x221902),
        ]
        for line in lines {
            try Task.checkCancellation()
            if let level = line.level { counts[level, default: 0] += 1 }
            guard format.level == nil || line.level == format.level else { continue }
            let timestamp = format.timestamps ? ((line.timestamp ?? "            ") + "  ") : ""
            let row = (timestamp + line.text) as NSString
            let match =
                needle.isEmpty
                ? NSRange(location: NSNotFound, length: 0) : row.range(of: needle, options: .caseInsensitive)
            guard needle.isEmpty || match.location != NSNotFound else { continue }
            if !offsets.isEmpty { text.append(NSAttributedString(string: "\n", attributes: base)) }
            let start = text.length
            offsets.append(start)
            if match.location != NSNotFound {
                firstMatches.append(NSRange(location: start + match.location, length: match.length))
            }
            text.append(NSAttributedString(string: row as String, attributes: base))
            let prefix = timestamp.utf16.count
            if prefix > 0 {
                text.addAttribute(
                    .foregroundColor, value: format.muted, range: NSRange(location: start, length: prefix))
            }
            func span(_ range: NSRange) -> NSRange {
                NSRange(location: start + prefix + range.location, length: range.length)
            }
            if format.colors {
                for run in line.runs {
                    let style = run.style
                    if attributes[style] == nil {
                        var paint = [NSAttributedString.Key: Any]()
                        if style.bold { paint[.font] = bold }
                        if style.italic { paint[.obliqueness] = 0.18 }
                        if style.underline { paint[.underlineStyle] = NSUnderlineStyle.single.rawValue }
                        if let color = style.foreground { paint[.foregroundColor] = format.ansi(color) }
                        if let color = style.background { paint[.backgroundColor] = format.ansi(color) }
                        attributes[style] = paint
                    }
                    if let paint = attributes[style] { text.addAttributes(paint, range: span(run.range)) }
                }
                if let level = line.level, let range = line.levelRange {
                    text.addAttribute(.foregroundColor, value: format.tint(level), range: span(range))
                }
            }
        }
        if !firstMatches.isEmpty {
            let ranges = try highlights(needle, in: text.string as NSString, offsets: offsets, first: firstMatches)
            for range in ranges {
                text.addAttributes(hit, range: range)
            }
        }
        return ConsoleFrame(
            NSAttributedString(attributedString: text), offsets, lines.count, format, height, counts)
    }

    // Keep every match when possible. A noisy line must not monopolize the
    // highlight budget or change its neighbors' styles as the buffer slides.
    private static func highlights(
        _ needle: String, in text: NSString, offsets: [Int], first: [NSRange]
    ) throws -> [NSRange] {
        guard first.count < highlightBudget else { return Array(first.prefix(highlightBudget)) }
        var hits = [NSRange]()
        func collect(perLine limit: Int) throws -> Bool {
            for (i, start) in first.enumerated() {
                try Task.checkCancellation()
                let end = i + 1 < offsets.count ? offsets[i + 1] - 1 : text.length
                var match = start
                for n in 0..<limit {
                    if match.location == NSNotFound || match.length == 0 { break }
                    guard hits.count < highlightBudget else { return false }
                    hits.append(match)
                    let next = NSMaxRange(match)
                    guard n + 1 < limit, next < end else { break }
                    match = text.range(
                        of: needle, options: .caseInsensitive, range: NSRange(location: next, length: end - next))
                }
            }
            return true
        }
        if try !collect(perLine: Int.max) {
            hits.removeAll(keepingCapacity: true)
            _ = try collect(perLine: highlightBudget / first.count)
        }
        return hits
    }
}
