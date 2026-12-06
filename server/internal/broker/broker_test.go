package broker

import (
	"context"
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

	refs, err := b.References(ctx, repo, sha, "calc.go", 8, 9, map[string]bool{"calc.go": true})
	if err != nil {
		t.Fatalf("References failed: %v", err)
	}
	if refs.Count < 2 {
		t.Fatalf("expected >= 2 references (decl + call), got %+v", refs)
	}
}
