import Foundation

func checkYAMLLexer() throws {
    func expect(_ passed: Bool, _ reason: String) throws {
        if !passed { throw Failure("YAML · " + reason) }
    }

    func inspect(_ source: String, _ expected: [(YAMLKind, String)]) throws -> YAMLIndex {
        let table = YAMLLexer.scan(source)
        let document = source as NSString
        var found: [YAMLKind: Set<String>] = [:]
        var after = 0
        for t in table.tokens {
            try expect(
                t.range.location >= after && t.range.length > 0 && NSMaxRange(t.range) <= document.length,
                "高亮区间越界或重叠")
            after = NSMaxRange(t.range)
            found[t.kind, default: []].insert(document.substring(with: t.range))
        }
        for (kind, value) in expected {
            try expect(found[kind]?.contains(value) == true, "未识别 \(kind) \(value)")
        }
        for (i, line) in table.lines.enumerated() {
            try expect(
                line.content.location == line.start && NSMaxRange(line.content) <= document.length,
                "行范围错误")
            if let parent = line.parent {
                try expect(parent < i && (table.lines[parent].foldEnd ?? -1) >= i, "父行索引错误")
            }
            if let last = line.foldEnd {
                try expect(last > i && last < table.lines.count, "折叠区间错误")
            }
        }
        return table
    }

    let pod = [
        "spec:", "  containers:", "  - image: registry:5000/team/app:v1.0", "    name: web",
        "    env:", "    - name: DEBUG", "      value: \"true\"", "  - image: other",
        "  restartPolicy: Always", "metadata:", "  '🚀: 键': https://example.test:443/a#b # 说明", "",
    ].joined(separator: "\r\n")
    let index = try inspect(
        pod,
        [
            (.string, "registry:5000/team/app:v1.0"), (.key, "'🚀: 键'"), (.string, "https://example.test:443/a#b"),
            (.comment, "# 说明"), (.string, "\"true\""),
        ])
    try expect(
        index.lines.map(\.foldEnd) == [8, 7, 6, nil, 6, 6, nil, nil, nil, 10, nil, nil],
        "容器与环境变量的折叠范围错误")
    try expect(
        index.lines.map(\.parent) == [nil, 0, 1, 2, 2, 4, 5, 1, 0, nil, 9, nil],
        "无缩进序列的父级错误")
    try expect(
        index.lines[10].key == "🚀: 键" && index.lines[2].key == "image" && index.lines[3].indent == 4,
        "键名或缩进不匹配")
    try expect(index.lines.last?.start == pod.utf16.count && index.lines[1].start == 7, "CRLF 位置错误")

    let body = [
        "data:", "  script: |2- # init", "    # not a comment", "    echo '🚀: OK'", "", "    \tcmd: 42",
        "  note: >+", "    text: # raw", "---", "list:", "- script: |", "    a: b", "  name: second",
        "...", "\tbad: indent",
    ].joined(separator: "\n")
    let literals = try inspect(
        body,
        [
            (.punctuation, "|2-"), (.comment, "# init"), (.string, "# not a comment"), (.string, "\tcmd: 42"),
            (.string, "text: # raw"), (.punctuation, "---"), (.string, "a: b"),
        ])
    try expect(literals.tabLines == [14] && literals.lines[5].key == nil, "块字符串中的 Tab 被当成缩进")
    try expect(
        literals.lines[1].foldEnd == 5 && literals.lines[0].foldEnd == 7 && literals.lines[10].foldEnd == 12,
        "跨行字符串或文档分隔符的折叠范围错误")

    let flow = try inspect(
        """
        spec: &defaults
          ports: [80, -2.5e3, true, null, ~,
            {"https:key":"escaped \\"# colon: ", hex: 0x2a, oct: 0o17}, false]
          replicas: !!str 123
          memory: 512Mi
          alias: *defaults
          'it''s': 'not # comment'
          msg: "first
            next: # literal"
        status: ok
        """,
        [
            (.anchor, "&defaults"), (.anchor, "*defaults"), (.tag, "!!str"), (.string, "123"), (.string, "512Mi"),
            (.key, "\"https:key\""), (.string, "\"escaped \\\"# colon: \""), (.number, "-2.5e3"),
            (.number, "0x2a"), (.number, "0o17"), (.null, "~"), (.null, "null"), (.boolean, "false"),
            (.boolean, "true"), (.string, "'not # comment'"), (.string, "next: # literal\""),
        ])
    try expect(
        flow.lines[1].foldEnd == 2 && flow.lines[6].key == "it's" && flow.lines[7].foldEnd == 8,
        "跨行集合或引号键解析错误")
    try expect(YAMLLexer.scan("").lines.count == 1 && YAMLLexer.scan("\r\n\n\r").lines.count == 4, "尾空行丢失")
    let partial = try inspect("a: 'unfinished\nb: [\n---\nvalid: 42\n# end", [(.key, "b"), (.number, "42")])
    try expect(partial.lines[3].key == "valid", "不完整的编辑内容影响后续文档")
}
