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
	if fc.Language != "go" || len(fc.Lines) != 4 || fc.TotalLines != 4 || fc.StartLine != 1 || fc.EndLine != 4 {
		t.Fatalf("unexpected file content: lang=%s lines=%d total=%d start=%d end=%d", fc.Language, len(fc.Lines), fc.TotalLines, fc.StartLine, fc.EndLine)
	}

	// Read a 1-based inclusive line slice for diff hunk context expansion
	sliceFC, err := mgr.ReadFileRangeAtCommit(ctx, reg.ID, sha1, "math.go", 2, 3)
	if err != nil {
		t.Fatalf("ReadFileRangeAtCommit(2,3): %v", err)
	}
	if sliceFC.TotalLines != 4 || sliceFC.StartLine != 2 || sliceFC.EndLine != 3 || len(sliceFC.Lines) != 2 {
		t.Fatalf("unexpected sliced file content: %+v", sliceFC)
	}
	if sliceFC.Lines[0].NewNo != 2 || sliceFC.Lines[1].NewNo != 3 {
		t.Fatalf("expected line numbers 2..3, got %d..%d", sliceFC.Lines[0].NewNo, sliceFC.Lines[1].NewNo)
	}
	if sliceFC.Sections[2] != "package m" || sliceFC.Sections[4] != "func One() int { return 1 }" {
		t.Fatalf("expected sections at start (2) and end+1 (4) when end line is a func header, got %v", sliceFC.Sections)
	}

	// End past EOF clamps cleanly
	clampedFC, err := mgr.ReadFileRangeAtCommit(ctx, reg.ID, sha1, "math.go", 3, 99)
	if err != nil {
		t.Fatalf("ReadFileRangeAtCommit(3,99): %v", err)
	}
	if clampedFC.TotalLines != 4 || clampedFC.StartLine != 3 || clampedFC.EndLine != 4 || len(clampedFC.Lines) != 2 {
		t.Fatalf("unexpected clamped file content: %+v", clampedFC)
	}
	if clampedFC.Sections[3] != "package m" || clampedFC.Sections[4] != "func One() int { return 1 }" {
		t.Fatalf("unexpected sections before and within the slice: %v", clampedFC.Sections)
	}

	// Start past EOF returns empty slice with exact TotalLines (no error)
	eofFC, err := mgr.ReadFileRangeAtCommit(ctx, reg.ID, sha1, "math.go", 10, 20)
	if err != nil {
		t.Fatalf("ReadFileRangeAtCommit(10,20): %v", err)
	}
	if eofFC.TotalLines != 4 || len(eofFC.Lines) != 0 {
		t.Fatalf("expected empty EOF response with TotalLines=4, got %+v", eofFC)
	}

	// Inverted range fails cleanly
	if _, err := mgr.ReadFileRangeAtCommit(ctx, reg.ID, sha1, "math.go", 4, 2); err == nil {
		t.Fatalf("expected error for end < start")
	}
}

func TestListReviewsAndReposParallelAndDecisionsAndDetachedHead(t *testing.T) {
	ctx := context.Background()
	scanRoot := t.TempDir()
	state := t.TempDir()

	runGit := func(dir string, args ...string) string {
		t.Helper()
		cmd := exec.Command("git", append([]string{"-C", dir}, args...)...)
		cmd.Env = append(os.Environ(),
			"GIT_CONFIG_NOSYSTEM=1", "GIT_CONFIG_GLOBAL=/dev/null",
			"GIT_AUTHOR_NAME=Calvin", "GIT_AUTHOR_EMAIL=calvin@example.com",
			"GIT_COMMITTER_NAME=Calvin", "GIT_COMMITTER_EMAIL=calvin@example.com",
		)
		out, err := cmd.CombinedOutput()
		if err != nil {
			t.Fatalf("git -C %s %v: %v\n%s", dir, args, err, out)
		}
		return strings.TrimSpace(string(out))
	}

	makeRepo := func(name, defaultBranch string) string {
		dir := filepath.Join(scanRoot, name)
		if err := os.MkdirAll(dir, 0755); err != nil {
			t.Fatal(err)
		}
		runGit(dir, "init", "-b", defaultBranch)
		if err := os.WriteFile(filepath.Join(dir, "a.go"), []byte("package a\n"), 0644); err != nil {
			t.Fatal(err)
		}
		runGit(dir, "add", ".")
		runGit(dir, "commit", "-m", "initial")
		return dir
	}

	// Repo 1: feature branch 2 commits ahead of main, 1 approved + 1 rejected
	repo1 := makeRepo("alpha", "main")
	base1 := runGit(repo1, "rev-parse", "HEAD")
	runGit(repo1, "update-ref", "refs/remotes/origin/main", base1)
	runGit(repo1, "symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/main")
	runGit(repo1, "checkout", "-b", "feat/one")
	_ = os.WriteFile(filepath.Join(repo1, "a.go"), []byte("package a\n// c1\n"), 0644)
	runGit(repo1, "add", ".")
	runGit(repo1, "commit", "-m", "commit 1")
	c1 := runGit(repo1, "rev-parse", "HEAD")
	_ = os.WriteFile(filepath.Join(repo1, "a.go"), []byte("package a\n// c1\n// c2\n"), 0644)
	runGit(repo1, "add", ".")
	runGit(repo1, "commit", "-m", "commit 2")
	c2 := runGit(repo1, "rev-parse", "HEAD")

	// Repo 2: clean on main matching origin/main (0 commits ahead)
	repo2 := makeRepo("beta", "main")
	head2 := runGit(repo2, "rev-parse", "HEAD")
	runGit(repo2, "update-ref", "refs/remotes/origin/main", head2)

	// Repo 3: detached HEAD
	repo3 := makeRepo("gamma", "master")
	head3 := runGit(repo3, "rev-parse", "HEAD")
	runGit(repo3, "checkout", "--detach", head3)
	if got := readGitHeadBranch(repo3); got != "HEAD" {
		t.Fatalf("readGitHeadBranch detached = %q, want HEAD", got)
	}

	// Repo 4: unborn empty git repo (should be skipped cleanly)
	repo4 := filepath.Join(scanRoot, "unborn")
	if err := os.MkdirAll(repo4, 0755); err != nil {
		t.Fatal(err)
	}
	runGit(repo4, "init", "-b", "main")

	// Repo 5: multiple commits ahead with NO decisions (exercises fast no-decision path)
	repo5 := makeRepo("delta", "main")
	base5 := runGit(repo5, "rev-parse", "HEAD")
	runGit(repo5, "update-ref", "refs/remotes/origin/main", base5)
	runGit(repo5, "checkout", "-b", "feat/bulk")
	for i := 0; i < 4; i++ {
		_ = os.WriteFile(filepath.Join(repo5, "a.go"), []byte(strings.Repeat("x\n", i+1)), 0644)
		runGit(repo5, "add", ".")
		runGit(repo5, "commit", "-m", "bulk commit")
	}

	mgr, err := NewManager(state, []string{scanRoot}, nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	reg1, err := mgr.Register(ctx, repo1, "feat/one", "origin/main")
	if err != nil {
		t.Fatalf("Register alpha: %v", err)
	}
	if _, err := mgr.Decide(ctx, reg1.ID, "op-yes", c1, "yes", 1, 0); err != nil {
		t.Fatalf("Decide yes: %v", err)
	}
	if _, err := mgr.Decide(ctx, reg1.ID, "op-no", c2, "no", 1, 0); err != nil {
		t.Fatalf("Decide no: %v", err)
	}

	reviews, err := mgr.ListReviews(ctx)
	if err != nil {
		t.Fatalf("ListReviews: %v", err)
	}
	if len(reviews) != 4 {
		t.Fatalf("want 4 reviews (alpha, beta, gamma, delta; unborn skipped), got %d: %+v", len(reviews), reviews)
	}

	byName := make(map[string]ReviewSummary, len(reviews))
	for _, r := range reviews {
		byName[r.RepoName] = r
	}
	if a := byName["alpha"]; !a.Registered || a.CommitCount != 2 || a.Approved != 1 || a.Rejected != 1 || a.Pending != 0 {
		t.Fatalf("unexpected alpha summary: %+v", a)
	}
	if b := byName["beta"]; b.Registered || b.CommitCount != 0 || b.HeadSHA != head2 || b.UpdatedAt == "" {
		t.Fatalf("unexpected beta summary: %+v", b)
	}
	if g := byName["gamma"]; g.Branch != "HEAD" || g.HeadSHA != head3 {
		t.Fatalf("unexpected gamma summary: %+v", g)
	}
	if d := byName["delta"]; d.CommitCount != 4 || d.Pending != 4 || d.Approved != 0 || d.Rejected != 0 {
		t.Fatalf("unexpected delta summary: %+v", d)
	}

	// Second ListReviews call should hit immutable commitKeyCache for alpha's commits and produce identical results
	reviews2, err := mgr.ListReviews(ctx)
	if err != nil {
		t.Fatalf("ListReviews second call: %v", err)
	}
	if len(reviews2) != len(reviews) {
		t.Fatalf("second ListReviews count mismatch: %d vs %d", len(reviews2), len(reviews))
	}
	for i := range reviews {
		if reviews[i] != reviews2[i] {
			t.Fatalf("summary[%d] mismatch:\n1: %+v\n2: %+v", i, reviews[i], reviews2[i])
		}
	}

	// Verify ListRepos returns all 4 valid repos with correct defaultBaseRef & skips unborn
	repos, err := mgr.ListRepos(ctx)
	if err != nil {
		t.Fatalf("ListRepos: %v", err)
	}
	if len(repos) != 4 {
		t.Fatalf("want 4 repos, got %d: %+v", len(repos), repos)
	}
	repoByName := make(map[string]RepoInfo, len(repos))
	for _, r := range repos {
		repoByName[r.Name] = r
	}
	if repoByName["alpha"].DefaultBaseRef != "origin/main" || !repoByName["alpha"].Registered {
		t.Fatalf("unexpected alpha RepoInfo: %+v", repoByName["alpha"])
	}
	if repoByName["beta"].DefaultBaseRef != "origin/main" || repoByName["beta"].CurrentBranch != "main" {
		t.Fatalf("unexpected beta RepoInfo: %+v", repoByName["beta"])
	}
	if repoByName["gamma"].CurrentBranch != "HEAD" || repoByName["gamma"].DefaultBaseRef != "master" {
		t.Fatalf("unexpected gamma RepoInfo: %+v", repoByName["gamma"])
	}

	// Cancelled context returns context.Canceled instead of a silent partial list
	cancelledCtx, cancel := context.WithCancel(ctx)
	cancel()
	if _, err := mgr.ListReviews(cancelledCtx); err == nil {
		t.Fatalf("expected error from ListReviews with cancelled context")
	}
	if _, err := mgr.ListRepos(cancelledCtx); err == nil {
		t.Fatalf("expected error from ListRepos with cancelled context")
	}
}
