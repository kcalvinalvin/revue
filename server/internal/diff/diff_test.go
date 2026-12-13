package diff

import (
	"context"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"unicode/utf8"
)

func initTestRepo(t *testing.T) string {
	t.Helper()
	dir := t.TempDir()
	// Hostile global gitconfig to verify ExtractRange pins all options cleanly.
	hostileCfg := filepath.Join(t.TempDir(), "hostile.gitconfig")
	if err := os.WriteFile(hostileCfg, []byte(`
[diff]
	mnemonicPrefix = true
	noprefix = true
	renames = false
[core]
	quotepath = true
`), 0600); err != nil {
		t.Fatal(err)
	}
	t.Setenv("GIT_CONFIG_GLOBAL", hostileCfg)

	run := func(args ...string) {
		t.Helper()
		cmd := exec.Command("git", append([]string{"-C", dir}, args...)...)
		cmd.Env = append(os.Environ(),
			"GIT_CONFIG_NOSYSTEM=1",
			"GIT_CONFIG_GLOBAL=/dev/null",
			"GIT_AUTHOR_NAME=Tester",
			"GIT_AUTHOR_EMAIL=test@example.com",
			"GIT_COMMITTER_NAME=Tester",
			"GIT_COMMITTER_EMAIL=test@example.com",
		)
		out, err := cmd.CombinedOutput()
		if err != nil {
			t.Fatalf("git %v failed: %v\n%s", args, err, out)
		}
	}

	run("init", "-b", "main")
	if err := os.WriteFile(filepath.Join(dir, "calc.go"), []byte("package calc\n\nfunc Add(a, b int) int {\n\treturn a + b\n}\n"), 0644); err != nil {
		t.Fatal(err)
	}
	run("add", "calc.go")
	run("commit", "-m", "initial commit")

	if err := os.WriteFile(filepath.Join(dir, "calc.go"), []byte("package calc\n\n// Add sums two integers.\nfunc Add(a, b int) int {\n\tsum := a + b\n\treturn sum\n}\n"), 0644); err != nil {
		t.Fatal(err)
	}
	run("add", "calc.go")
	run("commit", "-m", "calc: name intermediate sum\n\nMakes debugging easier.")

	// Rename + non-ASCII file test
	if err := os.WriteFile(filepath.Join(dir, "café.txt"), []byte("hello\n"), 0644); err != nil {
		t.Fatal(err)
	}
	run("add", "café.txt")
	run("commit", "-m", "docs: add non-ascii filename")

	return dir
}

func TestExtractRangeUnderHostileGitConfig(t *testing.T) {
	repo := initTestRepo(t)
	fix, err := ExtractRange(context.Background(), repo, "demo", "HEAD~2", "HEAD")
	if err != nil {
		t.Fatalf("ExtractRange failed: %v", err)
	}
	if len(fix.Commits) != 2 {
		t.Fatalf("want 2 commits, got %d", len(fix.Commits))
	}

	c0 := fix.Commits[0]
	if c0.Subject != "calc: name intermediate sum" {
		t.Fatalf("unexpected subject: %q", c0.Subject)
	}
	if c0.Body != "Makes debugging easier." {
		t.Fatalf("unexpected body: %q", c0.Body)
	}
	if len(c0.Files) != 1 {
		t.Fatalf("want 1 file, got %d", len(c0.Files))
	}
	f0 := c0.Files[0]
	if f0.Path != "calc.go" || f0.Language != "go" {
		t.Fatalf("unexpected file header: path=%q lang=%q", f0.Path, f0.Language)
	}
	if f0.Added != 3 || f0.Deleted != 1 {
		t.Fatalf("want +3/-1, got +%d/-%d", f0.Added, f0.Deleted)
	}
	if len(f0.Hunks) != 1 {
		t.Fatalf("want 1 hunk, got %d", len(f0.Hunks))
	}

	var foundAddIdent bool
	for _, ln := range f0.Hunks[0].Lines {
		n := utf8.RuneCountInString(ln.Text)
		for _, sp := range ln.Spans {
			if sp.Start < 0 || sp.End > n || sp.Start >= sp.End {
				t.Fatalf("invalid span %+v for line %q (len=%d)", sp, ln.Text, n)
			}
			if ln.Kind == "add" && sp.Answerable {
				foundAddIdent = true
			}
		}
		switch ln.Kind {
		case "context":
			if ln.OldNo == 0 || ln.NewNo == 0 {
				t.Fatalf("context line missing line numbers: %+v", ln)
			}
		case "add":
			if ln.OldNo != 0 || ln.NewNo == 0 {
				t.Fatalf("add line has wrong line numbers: %+v", ln)
			}
		case "del":
			if ln.OldNo == 0 || ln.NewNo != 0 {
				t.Fatalf("del line has wrong line numbers: %+v", ln)
			}
		}
	}
	if !foundAddIdent {
		t.Fatalf("expected at least one answerable identifier span in added Go lines")
	}

	c1 := fix.Commits[1]
	if len(c1.Files) != 1 || c1.Files[0].Path != "café.txt" {
		t.Fatalf("expected unquoted UTF-8 path café.txt, got %+v", c1.Files)
	}
}

func TestHunkSections(t *testing.T) {
	repo, run := newCompareTestRepo(t)
	// The last character of the method name straddles Git's 80-byte limit.
	long := "def " + strings.Repeat("x", 75)
	source := "class Example:\n    def first(self):\n        pass\n    " + long + "가(self):\n        pass"
	writeFile(t, repo, ".gitattributes", "*.py diff=python\n")
	writeFile(t, repo, "example.py", source)
	run("add", ".")
	run("commit", "-m", "add Python methods")

	sections, err := HunkSections(context.Background(), repo, "HEAD:example.py", []byte(source), 3, 5)
	if err != nil {
		t.Fatal(err)
	}
	if len(sections) != 2 || sections[3] != "def first(self):" || sections[5] != long {
		t.Fatalf("unexpected hunk sections: %q", sections)
	}

	// End line is emitted even when unchanged so callers probing end+1 can
	// distinguish an unchanged section from an older server response.
	sameSections, err := HunkSections(context.Background(), repo, "HEAD:example.py", []byte(source), 3, 4)
	if err != nil {
		t.Fatal(err)
	}
	if len(sameSections) != 2 || sameSections[3] != "def first(self):" || sameSections[4] != "def first(self):" {
		t.Fatalf("expected both start and end boundary sections, got %q", sameSections)
	}

	// CRLF files without a trailing newline align line numbers cleanly.
	crlfSource := "package m\r\nfunc Alpha() {\r\n\tx := 1\r\n}"
	writeFile(t, repo, "crlf.go", crlfSource)
	run("add", "crlf.go")
	run("commit", "-m", "add crlf go file")
	crlfSections, err := HunkSections(context.Background(), repo, "HEAD:crlf.go", []byte(crlfSource), 2, 4)
	if err != nil {
		t.Fatal(err)
	}
	if crlfSections[2] != "package m" || crlfSections[3] != "func Alpha() {" || crlfSections[4] != "func Alpha() {" {
		t.Fatalf("unexpected CRLF hunk sections: %q", crlfSections)
	}
}

func TestHighlightLinesMultiLineAndLanguages(t *testing.T) {
	goLines := []string{
		"/* multi-line",
		"   comment café */",
		"",
		"func (rw *sync.RWMutex) RLock() {",
		"\treturn",
		"}",
	}
	spans := HighlightLines("sync/rwmutex.go", "go", goLines)
	if len(spans) != len(goLines) {
		t.Fatalf("want %d span rows, got %d", len(goLines), len(spans))
	}
	for i, row := range spans {
		if row == nil {
			t.Fatalf("row %d must be non-nil slice so JSON encodes [] instead of null", i)
		}
		runeLen := utf8.RuneCountInString(goLines[i])
		for _, sp := range row {
			if sp.Start < 0 || sp.End > runeLen || sp.Start >= sp.End {
				t.Fatalf("invalid span %+v on line %d %q (runeLen=%d)", sp, i, goLines[i], runeLen)
			}
		}
	}
	// Both lines of the block comment must be highlighted as comment.
	if len(spans[0]) == 0 || spans[0][0].Kind != "comment" {
		t.Fatalf("expected comment span on line 0, got %+v", spans[0])
	}
	if len(spans[1]) == 0 || spans[1][0].Kind != "comment" {
		t.Fatalf("expected comment span on line 1, got %+v", spans[1])
	}
	// Blank line has empty slice.
	if len(spans[2]) != 0 {
		t.Fatalf("expected empty spans on blank line, got %+v", spans[2])
	}
	// Signature line highlights func (keyword), * (operator), and RLock (func).
	var sawFuncKw, sawStarOp, sawRLockFunc bool
	runes := []rune(goLines[3])
	for _, sp := range spans[3] {
		tok := string(runes[sp.Start:sp.End])
		if tok == "func" && sp.Kind == "keyword" {
			sawFuncKw = true
		}
		if tok == "*" && sp.Kind == "operator" {
			sawStarOp = true
		}
		if tok == "RLock" && sp.Kind == "func" {
			sawRLockFunc = true
		}
	}
	if !sawFuncKw || !sawStarOp || !sawRLockFunc {
		t.Fatalf("missing expected Go signature spans on %q: %+v", goLines[3], spans[3])
	}

	// Explicit plaintext must NOT fall back to Go lexer.
	if got := HighlightLines("text", "go", []string{"func Foo()"}); got != nil {
		t.Fatalf("expected nil spans for explicit text fence, got %+v", got)
	}
	if got := HighlightLines("notes.txt", "go", []string{"func Foo()"}); got != nil {
		t.Fatalf("expected nil spans for .txt file, got %+v", got)
	}

	// Verify Rust, C++, Python, and Lean all resolve lexers cleanly.
	cases := []struct {
		hint string
		line string
	}{
		{"rust", "pub fn read(&self) -> usize { 1 }"},
		{"cpp", "class CBlockIndex { int nHeight; };"},
		{"python", "def add(x: int) -> int:"},
		{"LeanOracle.lean", "def add (x : Nat) : Nat := x"},
	}
	for _, tc := range cases {
		got := HighlightLines(tc.hint, "", []string{tc.line})
		if len(got) != 1 || len(got[0]) == 0 {
			t.Fatalf("expected non-empty spans for %s (%q), got %+v", tc.hint, tc.line, got)
		}
	}
}
