import AppKit

/// The folded representation is used only for reading. Edits, validation,
/// comparisons and manifests always use the original source.
struct YAMLProjection: Sendable {
    let source: YAMLIndex
    let display: String
    let visible: [Int]
    let offsets: [Int]
    let tokens: [YAMLToken]

    init(_ raw: String, index: YAMLIndex, folds: Set<Int>) {
        source = index
        if folds.isEmpty {
            display = raw
            visible = Array(index.lines.indices)
            offsets = index.lines.map(\.start)
            tokens = index.tokens
            return
        }
        var positions = [Int]()
        var lines = [Int]()
        var runs = [YAMLToken]()
        let output = NSMutableString(capacity: (raw as NSString).length)
        let original = raw as NSString
        var i = 0
        var t = 0
        while i < index.lines.count {
            let row = index.lines[i]
            if !lines.isEmpty { output.append("\n") }
            let offset = output.length
            positions.append(offset)
            lines.append(i)
            output.append(original.substring(with: row.content))
            while t < index.tokens.count && index.tokens[t].range.location < NSMaxRange(row.content) {
                let token = index.tokens[t]
                if token.range.location >= row.start && NSMaxRange(token.range) <= NSMaxRange(row.content) {
                    runs.append(
                        YAMLToken(
                            range: NSRange(
                                location: offset + token.range.location - row.start, length: token.range.length),
                            kind: token.kind))
                }
                t += 1
            }
            if let end = row.foldEnd, folds.contains(i) {
                let begin = output.length
                output.append("   ⋯  \(end-i) 行")
                runs.append(
                    YAMLToken(range: NSRange(location: begin, length: output.length - begin), kind: .comment))
                i = end
            }
            i += 1
        }
        visible = lines
        offsets = positions
        tokens = runs
        display = output as String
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
