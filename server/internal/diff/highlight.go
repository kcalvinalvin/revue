package diff

import (
	"path/filepath"
	"strings"
	"unicode/utf8"

	"github.com/alecthomas/chroma/v2"
	"github.com/alecthomas/chroma/v2/lexers"
)

// HighlightFile populates File.Language and per-line Chroma syntax spans.
func HighlightFile(f *File) {
	lexer := ResolveLexer(f.Path, "")
	if lexer == nil && f.OldPath != "" {
		lexer = ResolveLexer(f.OldPath, "")
	}
	if lexer == nil {
		f.Language = strings.TrimPrefix(filepath.Ext(f.Path), ".")
		if f.Language == "" {
			f.Language = "text"
		}
		return
	}
	f.Language = strings.ToLower(lexer.Config().Name)

	for hi := range f.Hunks {
		for li := range f.Hunks[hi].Lines {
			line := &f.Hunks[hi].Lines[li]
			if line.Kind == "no_newline" || line.Text == "" {
				continue
			}
			line.Spans = tokenizeLine(lexer, line.Text)
		}
	}
}

// ResolveLexer resolves a Chroma lexer for a file path or language identifier,
// falling back to fallbackLang when pathOrLang is empty or unrecognized.
// Explicit plaintext hints ("text", "plaintext", "txt") return nil without falling back.
func ResolveLexer(pathOrLang, fallbackLang string) chroma.Lexer {
	if l, explicitPlain := lookupLexer(pathOrLang); explicitPlain {
		return nil
	} else if l != nil {
		return chroma.Coalesce(l)
	}
	if l, explicitPlain := lookupLexer(fallbackLang); explicitPlain {
		return nil
	} else if l != nil {
		return chroma.Coalesce(l)
	}
	return nil
}

func lookupLexer(hint string) (lexer chroma.Lexer, explicitPlain bool) {
	hint = strings.TrimSpace(hint)
	if hint == "" {
		return nil, false
	}
	lower := strings.ToLower(hint)
	if lower == "text" || lower == "plaintext" || lower == "txt" {
		return nil, true
	}
	if strings.ContainsAny(hint, "/\\.") {
		ext := strings.TrimPrefix(strings.ToLower(filepath.Ext(hint)), ".")
		if ext == "txt" || ext == "text" || ext == "plaintext" {
			return nil, true
		}
		if l := lexers.Match(hint); l != nil {
			if strings.EqualFold(l.Config().Name, "plaintext") {
				return nil, true
			}
			return l, false
		}
		if ext != "" {
			if l := lexers.Get(ext); l != nil {
				if strings.EqualFold(l.Config().Name, "plaintext") {
					return nil, true
				}
				return l, false
			}
		}
		return nil, false
	}
	if l := lexers.Get(lower); l != nil {
		if strings.EqualFold(l.Config().Name, "plaintext") {
			return nil, true
		}
		return l, false
	}
	if l := lexers.Match(hint); l != nil {
		if strings.EqualFold(l.Config().Name, "plaintext") {
			return nil, true
		}
		return l, false
	}
	return nil, false
}

// HighlightLines tokenizes a contiguous multi-line code snippet using Chroma
// and returns per-line syntax spans (parallel to lines) in rune offsets.
// Multi-line tokens (block comments, raw strings) are split across line boundaries.
func HighlightLines(pathOrLang, fallbackLang string, lines []string) [][]Span {
	if len(lines) == 0 {
		return nil
	}
	lexer := ResolveLexer(pathOrLang, fallbackLang)
	if lexer == nil {
		return nil
	}
	return tokenizeLines(lexer, lines)
}

func tokenizeLines(lexer chroma.Lexer, lines []string) [][]Span {
	if len(lines) == 0 {
		return nil
	}
	joined := strings.Join(lines, "\n")
	iter, err := lexer.Tokenise(nil, joined)
	if err != nil {
		return nil
	}

	lineLens := make([]int, len(lines))
	out := make([][]Span, len(lines))
	for i, ln := range lines {
		lineLens[i] = utf8.RuneCountInString(ln)
		out[i] = []Span{}
	}

	lineIdx := 0
	runePos := 0
	for tok := iter(); tok != chroma.EOF; tok = iter() {
		if lineIdx >= len(lines) {
			break
		}
		parts := strings.Split(tok.Value, "\n")
		for pi, part := range parts {
			if pi > 0 {
				lineIdx++
				runePos = 0
				if lineIdx >= len(lines) {
					break
				}
			}
			if part == "" {
				continue
			}
			n := utf8.RuneCountInString(part)
			start := runePos
			end := runePos + n
			runePos = end
			if start >= lineLens[lineIdx] {
				continue
			}
			if end > lineLens[lineIdx] {
				end = lineLens[lineIdx]
			}
			kind, answerable := classifyToken(tok.Type, part)
			if start < end && (kind != "plain" || answerable) {
				out[lineIdx] = append(out[lineIdx], Span{
					Start:      start,
					End:        end,
					Kind:       kind,
					Answerable: answerable,
				})
			}
		}
	}
	return out
}

func tokenizeLine(lexer chroma.Lexer, text string) []Span {
	iter, err := lexer.Tokenise(nil, text)
	if err != nil {
		return nil
	}
	var spans []Span
	runePos := 0
	for tok := iter(); tok != chroma.EOF; tok = iter() {
		val := strings.TrimRight(tok.Value, "\r\n")
		if val == "" {
			continue
		}
		n := utf8.RuneCountInString(val)
		kind, answerable := classifyToken(tok.Type, val)
		if kind != "plain" || answerable {
			spans = append(spans, Span{
				Start:      runePos,
				End:        runePos + n,
				Kind:       kind,
				Answerable: answerable,
			})
		}
		runePos += n
	}
	return spans
}

func classifyToken(tt chroma.TokenType, value string) (kind string, answerable bool) {
	switch {
	case tt == chroma.KeywordType:
		return "type", true
	case tt.InCategory(chroma.Keyword):
		return "keyword", false
	case tt == chroma.NameFunction || tt == chroma.NameFunctionMagic:
		return "func", true
	case tt == chroma.NameClass || tt == chroma.NameNamespace || tt == chroma.NameBuiltin || tt == chroma.NameBuiltinPseudo:
		return "type", true
	case tt == chroma.NameOther || tt == chroma.NameVariable || tt == chroma.NameVariableInstance ||
		tt == chroma.NameVariableGlobal || tt == chroma.NameConstant || tt == chroma.NameAttribute ||
		tt == chroma.NameTag || tt == chroma.NameDecorator || tt == chroma.NameProperty:
		return "ident", isWordLike(value)
	case tt.InCategory(chroma.Name):
		return "ident", isWordLike(value)
	case tt.InCategory(chroma.LiteralString):
		return "string", false
	case tt.InCategory(chroma.LiteralNumber):
		return "number", false
	case tt.InCategory(chroma.Comment):
		return "comment", false
	case tt.InCategory(chroma.Operator):
		return "operator", false
	case tt.InCategory(chroma.Punctuation):
		return "punct", false
	default:
		return "plain", false
	}
}

func isWordLike(s string) bool {
	trimmed := strings.TrimSpace(s)
	if trimmed == "" {
		return false
	}
	for _, r := range trimmed {
		if (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9') || r == '_' {
			return true
		}
	}
	return false
}
