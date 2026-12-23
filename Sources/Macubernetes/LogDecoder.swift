import Foundation

enum LogColor: Hashable, Sendable {
    case indexed(Int)
    case rgb(Int, Int, Int)
}

struct LogStyle: Hashable, Sendable {
    var foreground: LogColor?
    var background: LogColor?
    var bold = false
    var italic = false
    var underline = false
}

struct LogRun: Sendable {
    let range: NSRange
    let style: LogStyle
}

enum LogLevel: String, CaseIterable, Sendable {
    case trace, debug, info, warn, error, fatal
}

struct LogLine: Sendable {
    /// All ranges are UTF-16 offsets into text, excluding the timestamp and line separator.
    let text: String
    let timestamp: String?
    let runs: [LogRun]
    let level: LogLevel?
    let levelRange: NSRange?
}

enum LogDecoder {
    static let styleBudget = 8192

    static func decode(_ raw: String) -> [LogLine] {
        let bytes = Array(raw.utf8)
        var parser = Parser()
        var lines = parser.decode(bytes)
        // Keep sparse styling intact. On overflow, a stable allowance per row
        // keeps the tail colored and overlapping rows identical as the log rolls.
        if parser.exhausted && !Task.isCancelled {
            let share = max(1, styleBudget / lines.count)
            lines.removeAll()
            parser = Parser()
            parser.runLimit = min(parser.runLimit, share)
            lines = parser.decode(bytes)
        }
        return lines
    }
}

private typealias Bytes = ArraySlice<UInt8>

// Work on UTF-8 boundaries. C1 controls encoded as Unicode take two bytes. Raw continuation
// bytes with the same numeric value are part of an ordinary scalar and must be preserved.
private struct Parser {
    private var clock = LogClock()
    private var style = LogStyle()
    private var parameters = [Int]()
    private var knownStyles = Set<LogStyle>()
    private var remaining = LogDecoder.styleBudget
    var runLimit = 256
    private(set) var exhausted = false
    private var text = [UInt8]()

    mutating func decode(_ source: [UInt8]) -> [LogLine] {
        var result = [LogLine]()
        var start = 0
        while start < source.count {
            let end = source[start...].firstIndex(of: 10) ?? source.count
            let stop = end > start && source[end - 1] == 13 ? end - 1 : end
            let bytes = source[start..<stop]
            let stamp = clock.prefix(bytes)
            result.append(line(bytes[(stamp?.end ?? start)...], timestamp: stamp?.text))
            start = end + 1
        }
        return result
    }

    private mutating func line(_ bytes: Bytes, timestamp: String?) -> LogLine {
        var i = bytes.startIndex
        var length = 0
        var runs = [LogRun]()
        text.removeAll(keepingCapacity: true)
        while i < bytes.endIndex {
            let first = i
            let offset = length
            while i < bytes.endIndex {
                let b = bytes[i]
                if (b < 32 && b != 9) || b == 127 || c1(bytes, i) { break }
                if b < 128 || b >= 192 { length += b >= 240 ? 2 : 1 }
                i += 1
            }
            if i > first {
                text.append(contentsOf: bytes[first..<i])
                if !exhausted, runs.count < runLimit, style != LogStyle() {
                    if let last = runs.last, last.range.upperBound == offset, last.style == style {
                        let start = last.range.location
                        runs[runs.count - 1] = LogRun(
                            range: NSRange(location: start, length: length - start), style: style)
                    } else if remaining == 0 {
                        exhausted = true
                    } else if knownStyles.count < 512 || knownStyles.contains(style) {
                        // Bound both the number of attributed ranges and the renderer's style cache.
                        // Excess styling is ignored, but no log text is discarded.
                        knownStyles.insert(style)
                        runs.append(LogRun(range: NSRange(location: offset, length: length - offset), style: style))
                        remaining -= 1
                    }
                }
            }
            guard i < bytes.endIndex else { break }
            switch bytes[i] {
            case 13:
                // Process snapshots from progress bars, not a full terminal grid.
                text.removeAll(keepingCapacity: true)
                runs.removeAll(keepingCapacity: true)
                length = 0
                i += 1
            case 27, 194:
                consumeControl(bytes, &i)
            default:
                i += 1
            }
        }

        let token = LevelToken.find(text[...])
        var highlight = token?.range
        if let range = highlight,
            runs.contains(where: {
                $0.style.foreground != nil && NSIntersectionRange($0.range, range).length > 0
            })
        {
            highlight = nil
        }
        return LogLine(
            text: String(decoding: text, as: UTF8.self), timestamp: timestamp,
            runs: runs, level: token?.level, levelRange: highlight)
    }

    private func c1(_ bytes: Bytes, _ i: Int) -> Bool {
        bytes[i] == 194 && i + 1 < bytes.endIndex && (128...159).contains(bytes[i + 1])
    }

    private mutating func consumeControl(_ bytes: Bytes, _ i: inout Int) {
        let escape = bytes[i] == 27
        i += 1
        guard i < bytes.endIndex else { return }
        let command = bytes[i]
        if !escape {
            i += 1
        } else if command < 32 || command >= 127 {
            return
        } else {
            i += 1
        }
        switch command {
        case 91, 155:  // CSI
            let start = i
            while i < bytes.endIndex && (32...63).contains(bytes[i]) { i += 1 }
            guard i < bytes.endIndex, (64...126).contains(bytes[i]) else { return }
            if bytes[i] == 109, i - start <= 256 {
                sgr(bytes[start..<i])
            }
            i += 1
        case 93, 157, 80, 144, 88, 152, 94, 158, 95, 159:  // OSC, DCS, SOS, PM, APC
            // Treat an unterminated string as opaque to the end of this record.
            // Never interpret links, clipboard data, titles, graphics or device requests.
            while i < bytes.endIndex {
                if bytes[i] == 7 || bytes[i] == 24 || bytes[i] == 26 {
                    i += 1
                    break
                }
                if i + 1 < bytes.endIndex,
                    (bytes[i] == 27 && bytes[i + 1] == 92) || (bytes[i] == 194 && bytes[i + 1] == 156)
                {
                    i += 2
                    break
                }
                i += 1
            }
        case 99: style = LogStyle()  // RIS
        case 32...47:
            while i < bytes.endIndex && (32...47).contains(bytes[i]) { i += 1 }
            if i < bytes.endIndex && (48...126).contains(bytes[i]) { i += 1 }
        default: break
        }
    }

    private mutating func sgr(_ bytes: Bytes) {
        if bytes.isEmpty {
            style = LogStyle()
            return
        }
        parameters.removeAll(keepingCapacity: true)
        var value = -1
        var subfields: UInt64 = 0
        for b in bytes {
            switch b {
            case 48...57:
                guard value < 6554 else { return }
                value = max(0, value) * 10 + Int(b - 48)
            case 59, 58:
                guard parameters.count < 63 else { return }
                parameters.append(value)
                if b == 58 { subfields |= 1 << parameters.count }
                value = -1
            default: return
            }
        }
        parameters.append(value)
        var i = 0
        while i < parameters.count {
            let code = max(parameters[i], 0)
            i += 1
            switch code {
            case 0: style = LogStyle()
            case 1: style.bold = true
            case 3: style.italic = true
            case 4, 21:
                style.underline = true
                if i < parameters.count && subfields & (1 << i) != 0 {
                    style.underline = parameters[i] != 0
                    i += 1
                }
            case 22: style.bold = false
            case 23: style.italic = false
            case 24: style.underline = false
            case 30...37: style.foreground = .indexed(code - 30)
            case 40...47: style.background = .indexed(code - 40)
            case 90...97: style.foreground = .indexed(code - 90 + 8)
            case 100...107: style.background = .indexed(code - 100 + 8)
            case 39: style.foreground = nil
            case 49: style.background = nil
            case 38, 48, 58:
                guard i < parameters.count else { return }
                let mode = parameters[i]
                i += 1
                let color: LogColor
                switch mode {
                case 5:
                    guard i < parameters.count, (0...255).contains(parameters[i]) else { return }
                    color = .indexed(parameters[i])
                    i += 1
                case 2:
                    // ISO colon form may include an empty or explicit color-space field.
                    if i + 3 < parameters.count && subfields & (1 << (i + 3)) != 0 { i += 1 }
                    guard i + 2 < parameters.count else { return }
                    let r = parameters[i]
                    let g = parameters[i + 1]
                    let b = parameters[i + 2]
                    guard (0...255).contains(r), (0...255).contains(g), (0...255).contains(b) else { return }
                    color = .rgb(r, g, b)
                    i += 3
                default: return
                }
                if code == 38 { style.foreground = color }
                if code == 48 { style.background = color }
            default: break
            }
        }
    }
}

// Validate the fixed UTC date once per day. Compute the offset at the event itself
// so a snapshot crossing a local DST boundary still shows both local times correctly.
private struct LogClock {
    private let zone = TimeZone.current
    private var day = -1
    private var midnight = Date(timeIntervalSince1970: 0)
    private var utc: Calendar = {
        var value = Calendar(identifier: .gregorian)
        value.timeZone = TimeZone(secondsFromGMT: 0)!
        return value
    }()

    mutating func prefix(_ bytes: Bytes) -> (end: Int, text: String)? {
        let p = bytes.startIndex
        let limit = bytes.endIndex
        guard bytes.count >= 20, bytes[p + 4] == 45, bytes[p + 7] == 45, bytes[p + 10] == 84,
            bytes[p + 13] == 58, bytes[p + 16] == 58
        else { return nil }
        func pair(_ i: Int) -> Int? {
            let a = bytes[p + i]
            let b = bytes[p + i + 1]
            if !(48...57).contains(a) || !(48...57).contains(b) { return nil }
            return Int(a - 48) * 10 + Int(b - 48)
        }
        guard let y0 = pair(0), let y1 = pair(2), let month = pair(5), let date = pair(8),
            let h = pair(11), let m = pair(14), let s = pair(17),
            h < 24, m < 60, s < 60
        else { return nil }
        var i = p + 19
        var millis = 0
        if bytes[i] == 46 {
            i += 1
            let start = i
            var multiplier = 100
            while i < limit, (48...57).contains(bytes[i]) {
                guard i - start < 9 else { return nil }
                millis += Int(bytes[i] - 48) * multiplier
                multiplier /= 10
                i += 1
            }
            guard i > start, i < limit else { return nil }
        }
        var seconds = 3600 * h + 60 * m + s
        switch bytes[i] {
        case 90: i += 1
        case 43, 45:
            guard i + 6 <= limit, bytes[i + 3] == 58, let oh = pair(i + 1 - p),
                let om = pair(i + 4 - p), oh < 24, om < 60
            else { return nil }
            seconds += (bytes[i] == 43 ? -1 : 1) * (oh * 3600 + om * 60)
            i += 6
        default: return nil
        }
        if i < limit {
            guard bytes[i] == 32 || bytes[i] == 9 else { return nil }
            i += 1
        }
        let year = y0 * 100 + y1
        let key = year * 10000 + month * 100 + date
        if key != day {
            let fields = DateComponents(year: year, month: month, day: date)
            guard year > 0, fields.isValidDate(in: utc), let start = utc.date(from: fields) else { return nil }
            midnight = start
            day = key
        }
        let instant = midnight.addingTimeInterval(Double(seconds))
        let local = (seconds + zone.secondsFromGMT(for: instant) + 172800) % 86400
        let hour = local / 3600
        let minute = local / 60 % 60
        let second = local % 60
        func digit(_ n: Int) -> UInt8 { 48 + UInt8(n % 10) }
        let stamp: [UInt8] = [
            digit(hour / 10), digit(hour), 58, digit(minute / 10), digit(minute), 58,
            digit(second / 10), digit(second), 46, digit(millis / 100), digit(millis / 10), digit(millis),
        ]
        return (i, String(decoding: stamp, as: UTF8.self))
    }
}

private struct LevelToken {
    let level: LogLevel
    let range: NSRange

    private static func word(_ b: UInt8) -> Bool {
        (65...90).contains(b) || (97...122).contains(b) || (48...57).contains(b) || b == 95
    }

    private static func severity(_ token: Bytes, numeric: Bool = false) -> LogLevel? {
        guard (2...8).contains(token.count) else { return nil }
        switch String(decoding: token, as: UTF8.self).lowercased() {
        case "trace", "trc": return .trace
        case "debug", "dbg": return .debug
        case "info", "inf", "notice": return .info
        case "warn", "warning", "wrn": return .warn
        case "error", "err", "severe": return .error
        case "fatal", "panic", "crit", "critical": return .fatal
        case "10" where numeric: return .trace
        case "20" where numeric: return .debug
        case "30" where numeric: return .info
        case "40" where numeric: return .warn
        case "50" where numeric: return .error
        case "60" where numeric: return .fatal
        default: return nil
        }
    }

    private static func key(_ token: Bytes) -> Bool {
        guard (3...13).contains(token.count) else { return false }
        switch String(decoding: token, as: UTF8.self).lowercased() {
        case "level", "lvl", "severity", "loglevel", "log.level", "levelname", "severity_text": return true
        default: return false
        }
    }

    // A single lexical pass retains the exact position of the level (including when
    // the same token appears earlier inside a JSON message). Avoid a JSON object graph.
    static func find(_ bytes: Bytes) -> Self? {
        let end = bytes.endIndex
        var i = bytes.startIndex
        func skipSpace() {
            while i < end && (bytes[i] == 32 || bytes[i] == 9) { i += 1 }
        }
        func quoted() -> Bytes {
            i += 1
            let first = i
            while i < end && bytes[i] != 34 {
                if bytes[i] == 92 && i + 1 < end { i += 1 }
                i += 1
            }
            let token = bytes[first..<i]
            if i < end { i += 1 }
            return token
        }
        func token() -> Bytes {
            if i < end, bytes[i] == 34 { return quoted() }
            let first = i
            while i < end && word(bytes[i]) { i += 1 }
            return bytes[first..<i]
        }
        func match(_ part: Bytes, _ severity: LogLevel) -> Self {
            let prefix = String(decoding: bytes[..<part.startIndex], as: UTF8.self)
            return Self(level: severity, range: NSRange(location: prefix.utf16.count, length: part.count))
        }
        skipSpace()
        let json = i < end && bytes[i] == 123
        var candidate: (Bytes, LogLevel)?
        var depth = 0
        while i < end {
            let b = bytes[i]
            guard word(b) || b == 34 else {
                if b == 123 || b == 91 { depth += 1 }
                if b == 125 || b == 93 { depth = max(0, depth - 1) }
                i += 1
                continue
            }
            let part = token()
            skipSpace()
            if i < end, bytes[i] == 58 || bytes[i] == 61, key(part) {
                i += 1
                skipSpace()
                let value = token()
                if let level = severity(value, numeric: true) {
                    if !json || depth <= 1 { return match(value, level) }
                    if candidate == nil { candidate = (value, level) }
                }
            } else if !json && candidate == nil && b != 34, let level = severity(part) {
                // Do not treat path components and dashed identifiers as log levels.
                let before = part.startIndex > bytes.startIndex ? bytes[part.startIndex - 1] : 32
                let after = part.endIndex < end ? bytes[part.endIndex] : 32
                if before != 47 && before != 45 && before != 46 && after != 47 && after != 45 {
                    candidate = (part, level)
                }
            }
        }
        if let (part, level) = candidate { return match(part, level) }
        return nil
    }
}
