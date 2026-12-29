import Foundation

enum YAMLKind: String, CaseIterable, Sendable {
    case key, string, number, boolean, null, comment, punctuation, anchor, tag
}

struct YAMLToken: Sendable {
    let range: NSRange
    let kind: YAMLKind
}

struct YAMLLine: Sendable {
    let start: Int
    let content: NSRange
    let indent: Int
    fileprivate(set) var foldEnd: Int?
    let key: String?
    fileprivate(set) var parent: Int?
}

struct YAMLIndex: Sendable {
    let tokens: [YAMLToken]
    let lines: [YAMLLine]
    let tabLines: [Int]
}

/// Tolerant highlighting, not a YAML validator. Ranges match NSTextStorage's UTF-16 offsets.
/// Physical lines, parent and the inclusive foldEnd use zero-based indices.
enum YAMLLexer {
    static func scan(_ raw: String) -> YAMLIndex {
        var scanner = YAMLScanner(text: Array(raw.utf16))
        return scanner.run()
    }
}

private struct YAMLScanner {
    struct Frame {
        let row: Int
        let indent: Int
        let allowsSequence: Bool
    }

    struct Block {
        let base: Int
        var required: Int?
    }

    struct Fields {
        var key: String?
        var keyColumn: Int?
        var pendingValue = false
    }

    let text: [UInt16]
    var tokens: [YAMLToken] = []
    var lines: [YAMLLine] = []
    var tabLines: [Int] = []
    var stack: [Frame] = []
    var lastContent = -1
    var block: Block?
    var quote: UInt16?
    var depth = 0

    mutating func run() -> YAMLIndex {
        var end = 0
        while true {
            let start = end
            while end < text.count, text[end] != 10, text[end] != 13 { end += 1 }
            row(start, end)
            if end == text.count { break }
            if text[end] == 13, end + 1 < text.count, text[end + 1] == 10 { end += 1 }
            end += 1
        }
        while !stack.isEmpty { close() }
        // A comment or an empty line between siblings may temporarily belong to the previous one.
        for i in lines.indices {
            if let p = lines[i].parent, i > (lines[p].foldEnd ?? p) {
                lines[i].parent = nil
            }
        }
        return YAMLIndex(tokens: tokens, lines: lines, tabLines: tabLines)
    }

    mutating func close() {
        let frame = stack.removeLast()
        if lastContent > frame.row { lines[frame.row].foldEnd = lastContent }
    }

    mutating func emit(_ kind: YAMLKind, _ start: Int, _ end: Int) {
        // Pathological flow collections should not create millions of attributed runs.
        if start < end, tokens.count < 100_000 {
            tokens.append(YAMLToken(range: NSRange(location: start, length: end - start), kind: kind))
        }
    }

    func space(_ i: Int) -> Bool { text[i] == 32 || text[i] == 9 }

    func skipSpace(_ start: Int, _ end: Int) -> Int {
        var i = start
        while i < end, space(i) { i += 1 }
        return i
    }

    func marker(_ i: Int, _ end: Int) -> Bool {
        i + 3 <= end && (text[i] == 45 || text[i] == 46) && text[i + 1] == text[i]
            && text[i + 2] == text[i] && (i + 3 == end || space(i + 3))
    }

    mutating func row(_ start: Int, _ end: Int) {
        let origin = start == 0 && text.first == 0xFEFF ? 1 : start
        var i = origin
        while i < end, text[i] == 32 { i += 1 }
        let spaces = i - origin
        let first = skipSpace(i, end)
        let indent = first - origin
        let index = lines.count
        let content = NSRange(location: start, length: end - start)
        var line = YAMLLine(start: start, content: content, indent: indent, key: nil, parent: stack.last?.row)

        if let b = block {
            // After a literal's indentation prefix even tabs, '#' and '---' are text.
            if spaces >= (b.required ?? (b.base + 1)), i < end {
                if b.required == nil { block?.required = spaces }
                emit(.string, origin + (block?.required ?? spaces), end)
                lines.append(line)
                lastContent = index
                return
            }
            if first < end { block = nil }
        }
        if i != first { tabLines.append(index) }
        if first == end {
            lines.append(line)
            return
        }

        let markerLine = indent == 0 && marker(first, end)
        if markerLine {
            quote = nil
            depth = 0
        }
        // Recover while typing an unmatched quote rather than coloring the rest of the document.
        if let q = quote, depth == 0, indent <= (stack.last?.indent ?? 0), text[first] != q { quote = nil }
        let continuation = depth > 0 || quote != nil
        if quote == nil, text[first] == 35 {
            emit(.comment, first, end)
            if continuation || indent > (stack.last?.indent ?? indent) { lastContent = index }
            lines.append(line)
            return
        }

        let sequence = text[first] == 45 && (first + 1 == end || space(first + 1))
        if !continuation {
            // "containers:\n- image: ..." is valid YAML. A sibling dash closes the
            // previous item, but keeps an otherwise empty mapping value open.
            while let top = stack.last, indent <= top.indent {
                if sequence, top.indent == indent, top.allowsSequence { break }
                close()
            }
            line.parent = stack.last?.row
        }
        let fields = fields(from: first, to: end, origin: origin, markerLine: markerLine)
        lines.append(YAMLLine(start: start, content: content, indent: indent, key: fields.key, parent: line.parent))
        lastContent = index
        if !continuation && (sequence || fields.keyColumn != nil || block != nil || depth > 0 || quote != nil) {
            stack.append(Frame(row: index, indent: indent, allowsSequence: !sequence && fields.pendingValue))
        }
    }

    func flowDelimiter(_ i: Int) -> Bool {
        switch text[i] {
        case 44, 91, 93, 123, 125: return true
        default: return false
        }
    }

    func separator(_ i: Int, _ end: Int) -> Bool {
        text[i] == 58 && (i + 1 == end || space(i + 1) || (depth > 0 && flowDelimiter(i + 1)))
    }

    mutating func quotedEnd(_ start: Int, _ end: Int) -> Int {
        let delimiter = quote ?? text[start]
        var i = quote == nil ? start + 1 : start
        quote = delimiter
        while i < end {
            let current = text[i]
            i += 1
            if current == delimiter {
                if delimiter == 39, i < end, text[i] == 39 {
                    i += 1
                } else {
                    quote = nil
                    break
                }
            } else if delimiter == 34, current == 92, i < end {
                i += 1
            }
        }
        return i
    }

    func label(_ start: Int, _ end: Int, quoted: Bool) -> String? {
        guard end - start <= 512 else { return nil }
        let trim = quoted && end - start >= 2 ? 1 : 0
        let value = String(decoding: text[(start + trim)..<(end - trim)], as: UTF16.self)
        if quoted, text[start] == 39 { return value.replacingOccurrences(of: "''", with: "'") }
        return value
    }

    mutating func fields(from start: Int, to end: Int, origin: Int, markerLine: Bool) -> Fields {
        var result = Fields()
        var i = start
        var stringTag = false
        if markerLine {
            emit(.punctuation, i, i + 3)
            i += 3
        }
        while i < end {
            i = skipSpace(i, end)
            if i == end { break }
            let c = text[i]
            let begin = i
            let quoted = quote != nil || c == 34 || c == 39
            if !quoted {
                switch c {
                case 35:  // #
                    emit(.comment, begin, end)
                    return result
                case 91, 123:  // [ {
                    depth += 1
                    result.pendingValue = false
                    emit(.punctuation, i, i + 1)
                    i += 1
                    continue
                case 93, 125, 44:
                    if c != 44 { depth = max(0, depth - 1) }
                    emit(.punctuation, i, i + 1)
                    i += 1
                    continue
                case 38, 42, 33, 37:  // &anchor *alias !tag %directive
                    i += 1
                    while i < end, !space(i), !flowDelimiter(i), !separator(i, end) { i += 1 }
                    let tag = c == 33 || c == 37
                    if c == 42 { result.pendingValue = false }
                    if c == 33, i - begin == 5, text[begin..<i].elementsEqual("!!str".utf16) { stringTag = true }
                    emit(tag ? .tag : .anchor, begin, i)
                    continue
                default: break
                }
                if ((c == 45 || c == 63) && (i + 1 == end || space(i + 1))) || separator(i, end) {
                    emit(.punctuation, i, i + 1)
                    i += 1
                    continue
                }
                if depth == 0, c == 124 || c == 62 {  // | or >
                    var digit: Int?
                    i += 1
                    while i < end, text[i] == 43 || text[i] == 45 || (49...57).contains(text[i]) {
                        if text[i] >= 49 { digit = Int(text[i]) - 48 }
                        i += 1
                    }
                    if i == end || space(i) {
                        let base = result.keyColumn ?? (start - origin)
                        block = Block(base: base, required: digit.map { base + $0 })
                        result.pendingValue = false
                        emit(.punctuation, begin, i)
                        continue
                    }
                    i = begin
                }
            }

            if quoted {
                i = quotedEnd(begin, end)
            } else {
                // ':' and '#' inside image tags, URLs and timestamps belong to plain text.
                i += 1
                while i < end {
                    if (depth > 0 && flowDelimiter(i)) || separator(i, end) || (text[i] == 35 && space(i - 1)) {
                        break
                    }
                    i += 1
                }
            }
            var stop = i
            if !quoted { while stop > begin, space(stop - 1) { stop -= 1 } }
            i = skipSpace(i, end)
            if i < end, text[i] == 58, quote == nil, quoted || separator(i, end) {
                if depth == 0, result.keyColumn == nil {
                    result.key = label(begin, stop, quoted: quoted)
                    result.keyColumn = begin - origin
                    result.pendingValue = true
                }
                emit(.key, begin, stop)
                emit(.punctuation, i, i + 1)
                i += 1
            } else {
                result.pendingValue = false
                emit(quoted || stringTag ? .string : scalar(begin, stop), begin, stop)
            }
            stringTag = false
        }
        return result
    }

    func scalar(_ start: Int, _ end: Int) -> YAMLKind {
        guard end - start <= 96 else { return .string }
        let c = text[start]
        switch c {
        case 126 where end == start + 1: return .null
        case 70, 78, 79, 84, 89, 102, 110, 111, 116, 121:
            if end - start <= 5 {
                switch String(decoding: text[start..<end], as: UTF16.self).lowercased() {
                case "true", "false", "yes", "no", "on", "off": return .boolean
                case "null": return .null
                default: break
                }
            }
            return .string
        case 43, 45, 46, 48...57:
            var value = String(decoding: text[start..<end], as: UTF16.self)
            if value.contains("_") { value.removeAll { $0 == "_" } }
            let magnitude = value.drop(while: { $0 == "-" || $0 == "+" })
            if magnitude.hasPrefix("0o") || magnitude.hasPrefix("0b") {
                let radix = magnitude.hasPrefix("0o") ? 8 : 2
                return UInt64(magnitude.dropFirst(2), radix: radix) == nil ? .string : .number
            }
            if magnitude == ".inf" || magnitude == ".Inf" || magnitude == ".nan" || magnitude == ".NaN" {
                return .number
            }
            return Double(value) != nil ? .number : .string
        default: return .string
        }
    }
}
