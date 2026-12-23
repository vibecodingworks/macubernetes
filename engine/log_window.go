package main

import (
	"bufio"
	"context"
	"io"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"unicode"
	"unicode/utf8"
)

// The sole reader owns the parser. A slow client only retains the current
// frame and one dirty bit. The ring continues to advance during a blocked send.
type logWindow struct {
	mu                 sync.Mutex
	lines              []string
	first, count, size int
	truncated          bool
	dirty              chan struct{}
	parser             logParser
}

func newLogWindow(lines int) *logWindow {
	return &logWindow{lines: make([]string, lines), dirty: make(chan struct{}, 1)}
}

func (w *logWindow) append(raw []byte, excess bool) {
	line, reset := w.parser.clean(raw)
	if excess || len(line) > maxLogBytes {
		excess = true
		line = "[TRUNCATED]\n"
	}
	w.mu.Lock()
	defer w.mu.Unlock()
	if reset {
		clear(w.lines)
		w.count, w.size, w.first = 0, 0, 0
	}
	if excess {
		w.truncated = true
	}
	for w.count == len(w.lines) || w.size+len(line) > maxLogBytes {
		w.truncated = true
		w.size -= len(w.lines[w.first])
		w.lines[w.first] = ""
		w.first = (w.first + 1) % len(w.lines)
		w.count--
	}
	w.lines[(w.first+w.count)%len(w.lines)] = line
	w.count++
	w.size += len(line)
	select {
	case w.dirty <- struct{}{}:
	default:
	}
}

func (w *logWindow) snapshot() textResult {
	w.mu.Lock()
	defer w.mu.Unlock()
	select {
	case <-w.dirty:
	default:
	}
	var b strings.Builder
	b.Grow(w.size)
	for i := 0; i < w.count; i++ {
		b.WriteString(w.lines[(w.first+i)%len(w.lines)])
	}
	return textResult{Text: b.String(), Truncated: w.truncated}
}

// Never publish a fragment until its entire line can be redacted. An
// oversized line is discarded through the next newline, not split and shown.
func (w *logWindow) read(ctx context.Context, r io.Reader) error {
	reader := bufio.NewReaderSize(r, 32<<10)
	var pending []byte
	skip := false
	for {
		if ctx.Err() != nil {
			return ctx.Err()
		}
		part, err := reader.ReadSlice('\n')
		if err != nil && err != io.EOF && err != bufio.ErrBufferFull {
			return err
		}
		if !skip {
			if len(pending)+len(part) > maxLogBytes {
				w.append(pending, true)
				pending = nil
				skip = true
			} else if err == bufio.ErrBufferFull {
				pending = append(pending, part...)
			} else if len(pending) > 0 {
				w.append(append(pending, part...), false)
				pending = nil
			} else if len(part) > 0 {
				w.append(part, false)
			}
		}
		if err == io.EOF {
			return nil
		}
		if err == nil {
			skip = false
		}
	}
}

// OSC, DCS, SOS, PM and APC are opaque control strings; ignore them through
// BEL or ST, even when a control string crosses a line boundary.
type logParser struct{ inControl, privateKey bool }

// A color/reset sequence can separate an identifier from a credential.
// Removing it can also remove an apparent word boundary before e.g. Bearer.
var sensitiveLogLine = regexp.MustCompile(strings.ReplaceAll(sensitiveLine.String(), `\b`, ""))

func (p *logParser) clean(raw []byte) (string, bool) {
	var visible, colored strings.Builder
	newline := ""
	if len(raw) > 0 && raw[len(raw)-1] == '\n' {
		raw = raw[:len(raw)-1]
		newline = "\n"
	}
	for i := 0; i < len(raw); {
		start := i
		c, n := utf8.DecodeRune(raw[i:])
		if c == utf8.RuneError && n == 1 {
			c = rune(raw[i])
			if c >= 160 {
				i++
				continue
			}
		}
		i += n
		if p.inControl {
			if c == '\a' || c == 0x9c {
				p.inControl = false
			}
			if c == 0x1b && i < len(raw) && raw[i] == '\\' {
				i++
				p.inControl = false
			}
			continue
		}
		if c == 0x1b {
			if i >= len(raw) {
				continue
			}
			if raw[i] >= '@' && raw[i] <= '_' {
				c = rune(raw[i]) + 64
				i++
			} else {
				continue
			}
		}
		switch c {
		case 0x90, 0x98, 0x9d, 0x9e, 0x9f:
			p.inControl = true
			continue
		case 0x9b:
			first := i
			for i < len(raw) && raw[i] >= 0x20 && raw[i] <= 0x3f {
				i++
			}
			if i < len(raw) && raw[i] >= 0x40 && raw[i] <= 0x7e {
				if raw[i] == 'm' && i-first <= 96 && safeSGR(string(raw[first:i])) {
					if colored.Len() == 0 {
						colored.WriteString(visible.String())
					}
					colored.WriteString("\x1b[")
					colored.Write(raw[first:i])
					colored.WriteByte('m')
				}
				i++
			}
			continue
		}
		if c != '\t' && (c < 32 || c >= 127 && c <= 159 || c == 0x2028 || c == 0x2029 || c >= 128 && unicode.Is(unicode.Cf, c)) {
			continue
		}
		visible.Write(raw[start:i])
		if colored.Len() != 0 {
			colored.Write(raw[start:i])
		}
	}
	plain := visible.String()
	// Detect sensitive content on the control-free rendering, not on the raw
	// bytes: even an SGR sequence in the middle of "token" must not defeat it.
	if p.privateKey || strings.Contains(plain, "-----") {
		upper := strings.ToUpper(plain)
		if strings.Contains(upper, "PRIVATE KEY-----") {
			p.privateKey = strings.LastIndex(upper, "-----END ") <= strings.LastIndex(upper, "-----BEGIN ")
			return redacted + newline, true
		}
		if p.privateKey {
			return redacted + newline, false
		}
	}
	// Every sensitive pattern uses one of these separators. Skip an expensive
	// regular expression scan of e.g. megabyte-long unbroken output.
	if strings.ContainsAny(plain, ":-.= \t") && sensitiveLogLine.MatchString(plain) {
		return redacted + newline, false
	}
	if colored.Len() > 0 {
		colored.WriteString(newline)
		return colored.String(), false
	}
	visible.WriteString(newline)
	return visible.String(), false
}

func safeSGR(params string) bool {
	if params == "" {
		return true
	}
	parts := strings.Split(params, ";")
	if len(parts) > 24 {
		return false
	}
	var codes [24]int
	for i, part := range parts {
		if len(part) == 0 || len(part) > 3 {
			return false
		}
		n, err := strconv.ParseUint(part, 10, 8)
		if err != nil {
			return false
		}
		codes[i] = int(n)
	}
	for i := 0; i < len(parts); i++ {
		n := codes[i]
		switch {
		case n == 0 || n == 1 || n == 2 || n == 3 || n == 4 || n == 9 || n == 22 || n == 23 || n == 24 || n == 29:
		case n >= 30 && n <= 37 || n == 39 || n >= 40 && n <= 47 || n == 49 || n >= 90 && n <= 97 || n >= 100 && n <= 107:
		case n == 38 || n == 48:
			if i+1 >= len(parts) {
				return false
			}
			switch codes[i+1] {
			case 5:
				i += 2
			case 2:
				i += 4
			default:
				return false
			}
			if i >= len(parts) {
				return false
			}
		default:
			return false
		}
	}
	return true
}
