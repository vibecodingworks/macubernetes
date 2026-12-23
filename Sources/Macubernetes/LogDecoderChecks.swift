import Foundation

/// Synthetic records only. This can run before any window or API session is created.
func checkLogDecoder() throws {
    func require(_ ok: Bool, _ name: String) throws {
        if !ok { throw Failure("LogDecoder " + name) }
    }
    func one(_ raw: String) throws -> LogLine {
        let rows = LogDecoder.decode(raw)
        guard rows.count == 1, let line = rows.first else { throw Failure("LogDecoder row count") }
        return line
    }
    func token(_ line: LogLine) -> String? {
        guard let range = line.levelRange, range.location >= 0, range.upperBound <= line.text.utf16.count else {
            return nil
        }
        return (line.text as NSString).substring(with: range)
    }
    let esc = "\u{1b}"
    try require(LogDecoder.decode("").isEmpty, "empty")
    let rows = LogDecoder.decode("first\r\n\n10%\r30%\r100%\nlast")
    try require(rows.map(\.text) == ["first", "", "100%", "last"], "newlines and progress")
    let colors = LogDecoder.decode("\(esc)[1;3;4;91;44m🔥\n跨行\(esc)[22;23;24mX\(esc)[39;49m!\nreset")
    try require(
        colors.count == 3 && colors[0].runs.count == 1 && colors[1].runs.count == 2
            && colors[2].runs.isEmpty, "SGR persistence")
    let first = colors[0].runs[0]
    try require(
        first.style
            == LogStyle(foreground: .indexed(9), background: .indexed(4), bold: true, italic: true, underline: true)
            && first.range == NSRange(location: 0, length: 2) && colors[1].runs[0].style == first.style
            && colors[1].runs[1].style == LogStyle(foreground: .indexed(9), background: .indexed(4)),
        "selective resets")
    let rgb = try one("🚀\(esc)[38;5;173;48;2;17;203;42m👩‍💻\(esc)[0m!")
    try require(
        rgb.runs.count == 1
            && rgb.runs[0].style == LogStyle(foreground: .indexed(173), background: .rgb(17, 203, 42))
            && rgb.runs[0].range == NSRange(location: 2, length: "👩‍💻".utf16.count), "RGB and UTF-16")
    let colon = try one("\u{9b}38:2::21:42:63;107mA\u{9b}mB")
    try require(
        colon.text == "AB"
            && colon.runs.first?.style == LogStyle(foreground: .rgb(21, 42, 63), background: .indexed(15)),
        "C1 and colon RGB")
    let strings = try one(
        "\(esc)]8;;https://example.invalid\(esc)\\link\(esc)]8;;\(esc)\\\(esc)]52;c;opaque\u{7}\(esc)[2K\t🚀\u{9d}x\u{9c}\(esc)Ppayload\(esc)\\!"
    )
    try require(strings.text == "link\t🚀!" && strings.runs.isEmpty, "control strings")
    let incomplete = LogDecoder.decode("ok\(esc)[38;2;12\nnext\(esc)]52;data\nend\(esc)")
    try require(incomplete.map(\.text) == ["ok", "next", "end"], "incomplete controls")
    let stamped = LogDecoder.decode(
        "1970-01-01T02:30:00.123456789+02:30 info\r\n1970-01-01T00:00:00.1Z later\n1970-01-01T00:00:00Z last\n2025-02-29T00:00:00Z invalid"
    )
    let local = Calendar.current.dateComponents([.hour, .minute, .second], from: Date(timeIntervalSince1970: 0))
    let clock = String(format: "%02d:%02d:%02d.", local.hour ?? -1, local.minute ?? -1, local.second ?? -1)
    try require(
        stamped.count == 4 && stamped[0].timestamp == clock + "123" && stamped[0].text == "info"
            && stamped[1].timestamp == clock + "100" && stamped[2].timestamp == clock + "000"
            && stamped[3].timestamp == nil && stamped[3].text.hasPrefix("2025-02-29"), "timestamps")
    let plain = try one("\(esc)[32m🚀\(esc)[m [Warning] service")
    let already = try one("🔥 \(esc)[31mERROR\(esc)[0m bad")
    let background = try one("\(esc)[44;1mDEBUG\(esc)[m text")
    try require(
        plain.level == .warn && token(plain) == "Warning" && plain.levelRange?.location == 4
            && already.level == .error && already.levelRange == nil && background.level == .debug
            && token(background) == "DEBUG", "token overlap")
    let structured = try one(#"{"message":"error 🚀 \"level\":\"warn\"","level":"ERROR"}"#)
    let nested = try one(#"{"log":{"level":"trace"},"severity":"critical"}"#)
    let logfmt = try one(#"time="17:24:18" level=info message="error text""#)
    let other = try one(#"{"message":"this was not an error"}"#)
    try require(
        structured.level == .error && token(structured) == "ERROR" && token(nested) == "critical"
            && nested.level == .fatal && token(logfmt) == "info" && other.level == nil, "structured level")
    let noisy = String(repeating: "\(esc)[31mA\(esc)[32mB", count: 43)
    let many = LogDecoder.decode(Array(repeating: noisy, count: 2000).joined(separator: "\n"))
    try require(
        many.count == 2000 && many.allSatisfy({ $0.text.utf8.count == 86 })
            && many.reduce(0, { $0 + $1.runs.count }) <= 8192, "style limit preserves text")
    print("PASS log decoder ANSI, timestamps, levels, UTF-16 ranges and bounded styling")
}
