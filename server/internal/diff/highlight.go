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
	lexer := lexers.Match(f.Path)
	if lexer == nil && f.OldPath != "" {
		lexer = lexers.Match(f.OldPath)
	}
	if lexer == nil {
		f.Language = strings.TrimPrefix(filepath.Ext(f.Path), ".")
		if f.Language == "" {
			f.Language = "text"
		}
		return
	}
	lexer = chroma.Coalesce(lexer)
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
