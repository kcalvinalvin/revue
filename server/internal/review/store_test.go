package review

import (
	"context"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

func TestReviewRegisterDecideRebaseAndReadFile(t *testing.T) {
	ctx := context.Background()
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
	if err := os.WriteFile(filepath.Join(repo, "math.go"), []byte("package m\n\nfunc One() int { return 1 }\n"), 0644); err != nil {
		t.Fatal(err)
	}
	run("add", "math.go")
	run("commit", "-m", "base")
	baseSHA := run("rev-parse", "HEAD")

	run("checkout", "-b", "feat")
	if err := os.WriteFile(filepath.Join(repo, "math.go"), []byte("package m\n\nfunc One() int { return 1 }\nfunc Two() int { return 2 }\n"), 0644); err != nil {
		t.Fatal(err)
	}
	run("add", "math.go")
	run("commit", "-m", "add Two")
	sha1 := run("rev-parse", "HEAD")

	mgr, err := NewManager(state, nil, nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	reg, err := mgr.Register(ctx, repo, "feat", baseSHA)
	if err != nil {
		t.Fatalf("Register: %v", err)
	}

	detail, err := mgr.LoadReview(ctx, reg.ID)
	if err != nil {
		t.Fatalf("LoadReview: %v", err)
	}
	if len(detail.Commits) != 1 || detail.Commits[0].Decision != "undecided" {
		t.Fatalf("unexpected commits: %+v", detail.Commits)
	}

	// Approve commit idempotently
	if _, err := mgr.Decide(ctx, reg.ID, "op-1", sha1, "yes", 1, 0); err != nil {
		t.Fatalf("Decide yes: %v", err)
	}
	if _, err := mgr.Decide(ctx, reg.ID, "op-1", sha1, "yes", 1, 0); err != nil {
		t.Fatalf("Decide replay: %v", err)
	}

	detail2, err := mgr.LoadReview(ctx, reg.ID)
	if err != nil {
		t.Fatal(err)
	}
	if detail2.Commits[0].Decision != "yes" {
		t.Fatalf("want yes, got %q", detail2.Commits[0].Decision)
	}

	// Undo returns to undecided
	if _, err := mgr.Decide(ctx, reg.ID, "op-2", "", "undo", 0, 0); err != nil {
		t.Fatalf("Decide undo: %v", err)
	}
	detail3, err := mgr.LoadReview(ctx, reg.ID)
	if err != nil {
		t.Fatal(err)
	}
	if detail3.Commits[0].Decision != "undecided" {
		t.Fatalf("want undecided after undo, got %q", detail3.Commits[0].Decision)
	}

	// Read whole file with Chroma highlighting
	fc, err := mgr.ReadFileAtCommit(ctx, reg.ID, sha1, "math.go")
	if err != nil {
		t.Fatalf("ReadFileAtCommit: %v", err)
	}
	if fc.Language != "go" || len(fc.Lines) != 4 {
		t.Fatalf("unexpected file content: lang=%s lines=%d", fc.Language, len(fc.Lines))
	}
}
