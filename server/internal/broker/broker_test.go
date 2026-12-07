package broker

import (
	"context"
	"encoding/json"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestBrokerLiveGoplsPeekAndReferences(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 45*time.Second)
	defer cancel()

	repo := t.TempDir()
	state := t.TempDir()

	run := func(args ...string) string {
		t.Helper()
		cmd := exec.Command("git", append([]string{"-C", repo}, args...)...)
		cmd.Env = append(os.Environ(),
			"GIT_CONFIG_NOSYSTEM=1", "GIT_CONFIG_GLOBAL=/dev/null",
			"GIT_AUTHOR_NAME=Calvin", "GIT_AUTHOR_EMAIL=calvin@example.com",
			"GIT_COMMITTER_NAME=Calvin", "GIT_COMMITTER_EMAIL=calvin@example.com",
		)
		out, err := cmd.CombinedOutput()
		if err != nil {
			t.Fatalf("git %v: %v\n%s", args, err, out)
		}
		return strings.TrimSpace(string(out))
	}

	run("init", "-b", "main")
	if err := os.WriteFile(filepath.Join(repo, "go.mod"), []byte("module example.com/demo\n\ngo 1.22\n"), 0644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(repo, "calc.go"), []byte("package demo\n\n// Sum adds x and y.\nfunc Sum(x, y int) int {\n\treturn x + y\n}\n\nfunc Caller() int {\n\treturn Sum(1, 2)\n}\n"), 0644); err != nil {
		t.Fatal(err)
	}
	run("add", ".")
	run("commit", "-m", "initial")
	sha := run("rev-parse", "HEAD")

	// ShellsDir empty -> uses gopls directly on PATH inside revued/nix-shell!
	b := NewBroker(state, "")
	defer b.Close()

	// Line 8 (0-based): "\treturn Sum(1, 2)" -> char 9 is inside "Sum"
	peek, err := b.Peek(ctx, repo, sha, "calc.go", 8, 9)
	if err != nil {
		t.Fatalf("Peek failed: %v", err)
	}
	if !peek.Found || peek.Definition == nil {
		t.Fatalf("expected hover+definition for Sum, got %+v", peek)
	}
	if !strings.Contains(peek.Hover, "Sum") || peek.Definition.Line != 4 {
		t.Fatalf("unexpected peek result: hover=%q def=%+v", peek.Hover, peek.Definition)
	}
	if len(peek.HoverBlocks) == 0 {
		t.Fatalf("expected structured HoverBlocks for Sum, got empty")
	}
	var sawCodeBlockWithSpans bool
	for _, blk := range peek.HoverBlocks {
		if blk.Kind == "code" && len(blk.Lines) > 0 && len(blk.Spans) == len(blk.Lines) {
			for _, row := range blk.Spans {
				if len(row) > 0 {
					sawCodeBlockWithSpans = true
				}
			}
		}
	}
	if !sawCodeBlockWithSpans {
		t.Fatalf("expected highlighted code block in HoverBlocks, got %+v", peek.HoverBlocks)
	}
	if len(peek.Definition.SnippetSpans) != len(peek.Definition.SnippetLines) || len(peek.Definition.SnippetSpans) == 0 {
		t.Fatalf("expected definition SnippetSpans parallel to SnippetLines, got lines=%d spans=%d",
			len(peek.Definition.SnippetLines), len(peek.Definition.SnippetSpans))
	}
	var sawDefKeyword bool
	for _, row := range peek.Definition.SnippetSpans {
		for _, sp := range row {
			if sp.Kind == "keyword" {
				sawDefKeyword = true
			}
		}
	}
	if !sawDefKeyword {
		t.Fatalf("expected keyword span in definition snippet, got %+v", peek.Definition.SnippetSpans)
	}

	refs, err := b.References(ctx, repo, sha, "calc.go", 8, 9, map[string]bool{"calc.go": true})
	if err != nil {
		t.Fatalf("References failed: %v", err)
	}
	if refs.Count < 2 {
		t.Fatalf("expected >= 2 references (decl + call), got %+v", refs)
	}
	for i, site := range refs.Sites {
		if len(site.SnippetSpans) != len(site.SnippetLines) {
			t.Fatalf("ref site %d: want %d span rows, got %d", i, len(site.SnippetLines), len(site.SnippetSpans))
		}
	}
}

func TestExtractHoverMarkdownAndMarkedString(t *testing.T) {
	goplsRaw := json.RawMessage(`{
		"contents": {
			"kind": "markdown",
			"value": "\u0060\u0060\u0060go\nfunc (rw *sync.RWMutex) RLock()\n\u0060\u0060\u0060\n\n---\n\nRLock locks rw for reading.\n\nSee [RWMutex](file:///nix/store/abc/sync/rwmutex.go#39,6) type.\n\n---\n\n[\u0060(sync.RWMutex).RLock\u0060 on pkg.go.dev](https://pkg.go.dev/sync#RWMutex.RLock)"
		}
	}`)
	hoverText, blocks := extractHover(goplsRaw, "go")
	if !strings.Contains(hoverText, "RLock()") {
		t.Fatalf("expected raw hover text preserved, got %q", hoverText)
	}
	if len(blocks) != 5 {
		t.Fatalf("expected 5 hover blocks (code, divider, text, divider, text), got %d: %+v", len(blocks), blocks)
	}
	if blocks[0].Kind != "code" || blocks[0].Language != "go" || len(blocks[0].Lines) != 1 || blocks[0].Lines[0] != "func (rw *sync.RWMutex) RLock()" {
		t.Fatalf("unexpected block 0: %+v", blocks[0])
	}
	if len(blocks[0].Spans) != 1 || len(blocks[0].Spans[0]) == 0 {
		t.Fatalf("expected Chroma spans on block 0, got %+v", blocks[0].Spans)
	}
	for _, blk := range blocks {
		for _, ln := range blk.Lines {
			if strings.HasPrefix(strings.TrimSpace(ln), "```") {
				t.Fatalf("unexpected raw fence line leaked into block %+v", blk)
			}
		}
	}

	// Ensure marshaled JSON never emits null inside spans array even when a code block has a blank line.
	multiRaw := json.RawMessage(`{"contents":{"kind":"markdown","value":"\u0060\u0060\u0060rust,no_run\npub fn f() {\n\n    let x = 1;\n}\n\u0060\u0060\u0060\n\n\u0060\u0060\u0060plaintext\nfunc notCode()\n\u0060\u0060\u0060"}}`)
	_, multiBlocks := extractHover(multiRaw, "rust")
	if len(multiBlocks) != 2 {
		t.Fatalf("want 2 code blocks, got %+v", multiBlocks)
	}
	if multiBlocks[0].Language != "rust" || len(multiBlocks[0].Spans) != 4 || multiBlocks[0].Spans[1] == nil {
		t.Fatalf("expected rust block with non-nil blank-line span slice, got %+v", multiBlocks[0])
	}
	if multiBlocks[1].Language != "text" || multiBlocks[1].Spans != nil {
		t.Fatalf("expected plaintext block with nil spans, got %+v", multiBlocks[1])
	}
	marshaled, err := json.Marshal(multiBlocks[0])
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(string(marshaled), "null") {
		t.Fatalf("marshaled HoverBlock.Spans must not contain null: %s", marshaled)
	}

	// MarkedString single object {language, value}
	msObjRaw := json.RawMessage(`{"contents":{"language":"python","value":"def add(x: int) -> int"}}`)
	_, msObjBlocks := extractHover(msObjRaw, "python")
	if len(msObjBlocks) != 1 || msObjBlocks[0].Kind != "code" || len(msObjBlocks[0].Spans) != 1 || len(msObjBlocks[0].Spans[0]) == 0 {
		t.Fatalf("expected highlighted code block for MarkedString object, got %+v", msObjBlocks)
	}

	// MarkedString array (also preserves leading indentation inside code items)
	msArrRaw := json.RawMessage(`{"contents":[{"language":"python","value":"    def foo():\n        return 1\n"},"Doc text\n    ---"]}`)
	_, msArrBlocks := extractHover(msArrRaw, "python")
	if len(msArrBlocks) != 2 || msArrBlocks[0].Kind != "code" || msArrBlocks[1].Kind != "text" {
		t.Fatalf("expected [code, text] for MarkedString array, got %+v", msArrBlocks)
	}
	if len(msArrBlocks[0].Lines) != 2 || msArrBlocks[0].Lines[0] != "    def foo():" {
		t.Fatalf("expected MarkedString leading indentation preserved, got %+v", msArrBlocks[0].Lines)
	}
	// Indented `    ---` must stay prose text, not turn into a markdown divider.
	if len(msArrBlocks[1].Lines) != 2 || msArrBlocks[1].Lines[1] != "    ---" {
		t.Fatalf("expected 4-space indented --- to stay text, got %+v", msArrBlocks[1].Lines)
	}

	// Whitespace-only hover produces empty text and nil blocks.
	wsRaw := json.RawMessage(`{"contents":{"kind":"plaintext","value":"   \n\t  "}}`)
	wsText, wsBlocks := extractHover(wsRaw, "go")
	if wsText != "" || len(wsBlocks) != 0 {
		t.Fatalf("expected empty hover for whitespace-only payload, got text=%q blocks=%+v", wsText, wsBlocks)
	}
}
