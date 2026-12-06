package diff

import (
	"context"
	"os"
	"os/exec"
	"path/filepath"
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
