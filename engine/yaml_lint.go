package main

import (
	"context"
	"encoding/json"
	"io"
	"regexp"
	"strconv"
	"strings"
	"unicode/utf8"

	"sigs.k8s.io/yaml"
	yamlv2 "sigs.k8s.io/yaml/goyaml.v2"
)

type yamlDiagnostic struct {
	Line    int    `json:"line"`
	Column  int    `json:"column"`
	Message string `json:"message"`
}

const (
	yamlTooLarge    = "清单不能超过 512 KiB。"
	yamlTooComplex  = "清单嵌套过深、别名展开过大或内容过于复杂，请简化后重试。"
	yamlOneObject   = "请输入一个 Kubernetes 对象，最外层应为键值映射。"
	yamlOneDocument = "一次只能编辑一个 YAML 文档，请移除多余的文档分隔符。"
	yamlDuplicate   = "同一映射中有重复的键，请合并或重命名。"
	yamlInvalid     = "无法解析 YAML，请检查缩进、引号和分隔符。"
)

var (
	// Parsing isn't interruptible inside go-yaml. Bound concurrent work even
	// when the editor supersedes an in-flight validation.
	yamlWorkers    = make(chan struct{}, 2)
	yamlErrorLine  = regexp.MustCompile(`^yaml: (?:unmarshal errors:\n +)?line ([0-9]+):`)
	yamlDocStart   = regexp.MustCompile(`(?m)^---(?:[ \t]|$)`)
	yamlAlias      = regexp.MustCompile(`(?:^|[[:space:][{,:?-])\*[a-zA-Z0-9_-]+`)
	yamlTag        = regexp.MustCompile(`(?:^|[[:space:][{,:?-])![^[:space:]]`)
	yamlLineBreaks = strings.NewReplacer("\r\n", "\n", "\r", "\n", "\u0085", "\n", "\u2028", "\n", "\u2029", "\n")
)

// This RPC has no profile, client or session. Diagnostics are chosen from
// fixed messages only: parser errors can contain the key, value or anchor.
func lintYAML(ctx context.Context, payload string) (result yamlDiagnostic) {
	fail := func(message string) yamlDiagnostic { return yamlDiagnostic{1, 1, message} }
	// Allow the worst-case JSON escape expansion, but reject a large envelope
	// before allocating another copy. The actual limit is on decoded UTF-8.
	if len(payload) > 6*maxMutationBytes+128 {
		return fail(yamlTooLarge)
	}
	select {
	case <-ctx.Done():
		return fail("校验已取消。")
	case yamlWorkers <- struct{}{}:
	}
	defer func() {
		<-yamlWorkers
		if recover() != nil {
			result = fail(yamlInvalid)
		}
	}()
	var q struct {
		YAML *string `json:"yaml"`
	}
	if json.Unmarshal([]byte(payload), &q) != nil || q.YAML == nil {
		return fail("YAML 校验请求无效。")
	}
	if len(*q.YAML) > maxMutationBytes {
		return fail(yamlTooLarge)
	}
	src := yamlLineBreaks.Replace(strings.TrimPrefix(*q.YAML, "\ufeff"))
	if strings.TrimSpace(src) == "" {
		return fail(yamlOneObject)
	}
	if ctx.Err() != nil {
		return fail("校验已取消。")
	}

	// go-yaml limits recursive aliases, but some scalar tags (e.g. !!binary)
	// can allocate the same large value repeatedly before that limit applies.
	if strings.Contains(src, "&") && strings.Contains(src, "*") {
		refs := yamlAlias.FindAllStringIndex(src, 33)
		if len(refs) > 0 && (len(refs) > 32 || len(refs)*len(src) > 4<<20 || yamlTag.MatchString(src)) {
			return fail(yamlTooComplex)
		}
	}

	// Decode one strictly typed YAML 1.1 stream first. YAMLToJSONStrict alone
	// silently accepts extra documents. Bound the expanded structure before
	// asking the same Kubernetes converter used by Apply to serialize it.
	d := yamlv2.NewDecoder(strings.NewReader(src))
	d.SetStrict(true)
	var root any
	if err := d.Decode(&root); err != nil {
		if err == io.EOF {
			return fail(yamlOneObject)
		}
		return yamlParseProblem(src, err)
	}
	if ctx.Err() != nil {
		return fail("校验已取消。")
	}
	var extra any
	if err := d.Decode(&extra); err != io.EOF {
		for _, m := range yamlDocStart.FindAllStringIndex(src, 2) {
			if yamlHasContent(src[:m[0]]) {
				return yamlDiagnostic{strings.Count(src[:m[0]], "\n") + 1, 1, yamlOneDocument}
			}
		}
		if err != nil {
			return yamlParseProblem(src, err)
		}
		return fail(yamlOneDocument)
	}
	if _, mapping := root.(map[any]any); !mapping {
		return fail(yamlOneObject)
	}
	budget := yamlBudget{nodes: 65536, bytes: 2 * maxMutationBytes}
	if msg := budget.check(root, 0); msg != "" {
		return fail(msg)
	}
	if ctx.Err() != nil {
		return fail("校验已取消。")
	}
	_, err := yaml.YAMLToJSONStrict([]byte(src))
	if err != nil {
		return yamlParseProblem(src, err)
	}
	return yamlDiagnostic{}
}

func yamlHasContent(s string) bool {
	for line := range strings.SplitSeq(s, "\n") {
		line = strings.TrimSpace(line)
		if line != "" && !strings.HasPrefix(line, "#") && !strings.HasPrefix(line, "%") {
			return true
		}
	}
	return false
}

type yamlBudget struct{ nodes, bytes int }

func (b *yamlBudget) check(v any, depth int) string {
	b.nodes--
	if depth > 64 || b.nodes < 0 {
		return yamlTooComplex
	}
	switch v := v.(type) {
	case map[any]any:
		// The YAML 1.1 resolver can distinguish a boolean key from a
		// quoted string even when both become the same JSON field.
		seen := make(map[string]bool)
		for k, child := range v {
			if msg := b.check(k, depth+1); msg != "" {
				return msg
			}
			var key string
			switch k := k.(type) {
			case string:
				key = k
			case int:
				key = strconv.Itoa(k)
			case int64:
				key = strconv.FormatInt(k, 10)
			case float64:
				key = strconv.FormatFloat(k, 'g', -1, 32)
			case bool:
				key = strconv.FormatBool(k)
			default:
				return "映射键无法转换为 Kubernetes JSON，请用引号包裹字段名。"
			}
			if seen[key] {
				return yamlDuplicate
			}
			seen[key] = true
			if msg := b.check(child, depth+1); msg != "" {
				return msg
			}
		}
	case []any:
		for _, child := range v {
			if msg := b.check(child, depth+1); msg != "" {
				return msg
			}
		}
	case string:
		b.bytes -= len(v)
		if b.bytes < 0 {
			return yamlTooComplex
		}
	}
	return ""
}

func yamlParseProblem(src string, err error) yamlDiagnostic {
	// go-yaml v2 reports scanner lines one-based, parser marks zero-based
	// and duplicate keys at the start of the value. It has no public column
	// API. Use the first non-space column unless a better location is known.
	detail := err.Error()
	line := 1
	if m := yamlErrorLine.FindStringSubmatch(detail); len(m) == 2 {
		line, _ = strconv.Atoi(m[1])
	}
	msg := yamlInvalid
	lines := strings.Split(src, "\n")
	indent := func(s string) int { return len(s) - len(strings.TrimLeft(s, " ")) }
	missingColon := false
	if line >= 1 && line <= len(lines) && strings.HasPrefix(strings.TrimLeft(lines[line-1], " "), "\t") {
		return yamlDiagnostic{line, indent(lines[line-1]) + 1, "缩进不能使用制表符，请改用空格。"}
	}
	switch {
	case strings.Contains(detail, "already set in map"):
		msg = yamlDuplicate
		if line > 1 && line <= len(lines) && indent(lines[line-2]) < indent(lines[line-1]) && strings.HasSuffix(strings.TrimSpace(lines[line-2]), ":") {
			line--
		}
	case strings.Contains(detail, "did not find expected key"), strings.Contains(detail, "did not find expected '-'"):
		line++
		msg = "缩进未对齐，请检查当前键或列表项的层级。"
	case strings.Contains(detail, "could not find expected ':'"):
		line--
		for line > 1 && line <= len(lines) && strings.TrimSpace(lines[line-1]) == "" {
			line--
		}
		missingColon = true
	case strings.Contains(detail, "mapping values are not allowed"):
		msg = "冒号位置不正确，请检查上一个键、当前缩进或字符串引号。"
		if line > 1 && line <= len(lines) {
			prev := strings.TrimSpace(lines[line-2])
			if prev != "" && !strings.ContainsAny(prev, ":#") && !strings.HasPrefix(prev, "-") && indent(lines[line-2]) == indent(lines[line-1]) {
				line--
				missingColon = true
			}
		}
	case strings.Contains(detail, "tab character"):
		msg = "缩进不能使用制表符，请改用空格。"
	case strings.Contains(detail, "did not find expected ','"):
		msg = "请检查行内列表或映射中的逗号和括号。"
	case strings.Contains(detail, "unexpected end of stream"):
		msg = "文档提前结束，请检查未闭合的引号。"
	case strings.Contains(detail, "unknown escape"):
		msg = "双引号字符串中的转义字符无效。"
	case strings.Contains(detail, "unknown anchor"), strings.Contains(detail, "contains itself"):
		msg = "引用的锚点不存在或出现循环引用。"
	case strings.Contains(detail, "excessive aliasing"), strings.Contains(detail, "max depth"):
		msg = yamlTooComplex
	}
	line = min(max(1, line), len(lines))
	for line > 1 && strings.TrimSpace(lines[line-1]) == "" {
		line--
	}
	text := lines[line-1]
	column := indent(text) + 1
	if missingColon {
		msg = "键后缺少冒号。"
		column = utf8.RuneCountInString(text) + 1
	}
	return yamlDiagnostic{line, column, msg}
}
