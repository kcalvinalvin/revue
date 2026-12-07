package review

import (
	"context"
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

func TestCompareTargetsHistoryReflogAndDecisionCarryover(t *testing.T) {
	ctx := context.Background()
	bare := t.TempDir()
	repo := t.TempDir()
	state := t.TempDir()

	runIn := func(dir string, args ...string) string {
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

	runIn(bare, "init", "--bare", "-b", "main")
	runIn(repo, "init", "-b", "main")
	runIn(repo, "remote", "add", "origin", bare)

	if err := os.WriteFile(filepath.Join(repo, "a.go"), []byte("package p\n\nfunc A() int { return 1 }\n"), 0644); err != nil {
		t.Fatal(err)
	}
	runIn(repo, "add", ".")
	runIn(repo, "commit", "-m", "base")
	runIn(repo, "push", "-u", "origin", "main")
	baseSHA := runIn(repo, "rev-parse", "HEAD")

	// Create PR branch with 2 commits and push to origin (simulating GitHub PR).
	runIn(repo, "checkout", "-b", "feat-pr")
	if err := os.WriteFile(filepath.Join(repo, "one.go"), []byte("package p\n\nfunc One() int {\n\tx := 1\n\treturn x\n}\n"), 0644); err != nil {
		t.Fatal(err)
	}
	runIn(repo, "add", ".")
	runIn(repo, "commit", "-m", "feat: add One")
	c1Orig := runIn(repo, "rev-parse", "HEAD")

	if err := os.WriteFile(filepath.Join(repo, "two.go"), []byte("package p\n\nfunc Two() int {\n\ta := 2\n\tb := 3\n\treturn a + b\n}\n"), 0644); err != nil {
		t.Fatal(err)
	}
	runIn(repo, "add", ".")
	runIn(repo, "commit", "-m", "feat: add Two")
	origPRHead := runIn(repo, "rev-parse", "HEAD")
	runIn(repo, "push", "-u", "origin", "feat-pr")

	mgr, err := NewManager(state, nil, nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	reg, err := mgr.Register(ctx, repo, "feat-pr", baseSHA)
	if err != nil {
		t.Fatal(err)
	}
	// Open review (records origPRHead in head history) and approve commit 1.
	if _, err := mgr.LoadReview(ctx, reg.ID); err != nil {
		t.Fatal(err)
	}
	if _, err := mgr.Decide(ctx, reg.ID, "op-c1", c1Orig, "yes", 1, 0); err != nil {
		t.Fatal(err)
	}

	// Address GitHub review on commit 2 via git commit --amend (local branch diverges from origin/feat-pr).
	if err := os.WriteFile(filepath.Join(repo, "two.go"), []byte("package p\n\nfunc Two() int {\n\ta := 2\n\tb := 4\n\treturn a + b\n}\n"), 0644); err != nil {
		t.Fatal(err)
	}
	runIn(repo, "add", "two.go")
	runIn(repo, "commit", "--amend", "-m", "feat: add Two (fixed per review)")
	amendedHead := runIn(repo, "rev-parse", "HEAD")

	// Also create a backup branch pointing to another commit to verify ref discovery.
	runIn(repo, "branch", "backup-v0", c1Orig)

	// 1. ListCompareTargets should find origin/feat-pr (remote) as well as branch commits / refs.
	targetsResp, err := mgr.ListCompareTargets(ctx, reg.ID)
	if err != nil {
		t.Fatalf("ListCompareTargets: %v", err)
	}
	if targetsResp.HeadSHA != amendedHead {
		t.Fatalf("want head=%s, got %s", amendedHead, targetsResp.HeadSHA)
	}
	var foundRemote, foundBranchCommit bool
	for _, tg := range targetsResp.Targets {
		if tg.Category == "remote" && tg.SHA == origPRHead && tg.Ref == "origin/feat-pr" {
			foundRemote = true
		}
		if tg.SHA == c1Orig {
			foundBranchCommit = true
		}
	}
	if !foundRemote {
		t.Fatalf("expected remote target origin/feat-pr (%s) in targets: %+v", origPRHead, targetsResp.Targets)
	}
	if !foundBranchCommit {
		t.Fatalf("expected earlier branch commit (%s) in targets: %+v", c1Orig, targetsResp.Targets)
	}

	// 2. CompareReview against origin/feat-pr:
	//    - NetDiff should show ONLY two.go (b: 3 -> 4), NOT one.go!
	//    - Entry 1 (One) should be unchanged AND keep decision=="yes"!
	//    - Entry 2 (Two) should be reworked AND decision=="undecided"!
	cmp, err := mgr.CompareReview(ctx, reg.ID, "origin/feat-pr", false)
	if err != nil {
		t.Fatalf("CompareReview: %v", err)
	}
	if cmp.Relation != "same_base_rework" {
		t.Fatalf("want same_base_rework, got %q", cmp.Relation)
	}
	if cmp.Summary.NetFiles != 1 || cmp.NetDiff.Files[0].Path != "two.go" {
		t.Fatalf("expected net diff to touch only two.go, got %+v", cmp.NetDiff.Files)
	}
	if cmp.Summary.Unchanged != 1 || cmp.Summary.Reworked != 1 {
		t.Fatalf("want 1 unchanged + 1 reworked, got %+v", cmp.Summary)
	}
	if cmp.Entries[0].Decision != "yes" {
		t.Fatalf("expected carried approval on unchanged commit, got %q", cmp.Entries[0].Decision)
	}
	if cmp.Entries[1].Decision != "undecided" || !cmp.Entries[1].Decidable {
		t.Fatalf("expected reworked commit to be decidable+undecided, got %+v", cmp.Entries[1])
	}

	// 3. Approving the reworked commit via Decide updates CompareReview decision to yes!
	if _, err := mgr.Decide(ctx, reg.ID, "op-c2", cmp.Entries[1].Commit.SHA, "yes", 1, 0); err != nil {
		t.Fatalf("Decide reworked commit: %v", err)
	}
	cmp2, err := mgr.CompareReview(ctx, reg.ID, "origin/feat-pr", false)
	if err != nil {
		t.Fatal(err)
	}
	if cmp2.Entries[1].Decision != "yes" {
		t.Fatalf("expected decision=yes after approving reworked commit, got %q", cmp2.Entries[1].Decision)
	}

	// 4. RegisterWithCompare stores compareRef and exposes it on ListReviews and LoadReview.
	regCmp, err := mgr.RegisterWithCompare(ctx, repo, "feat-pr", baseSHA, "origin/feat-pr")
	if err != nil {
		t.Fatalf("RegisterWithCompare: %v", err)
	}
	if regCmp.CompareRef != "origin/feat-pr" || regCmp.CompareSHA != origPRHead {
		t.Fatalf("unexpected registered compare metadata: %+v", regCmp)
	}
	detail, err := mgr.LoadReview(ctx, regCmp.ID)
	if err != nil {
		t.Fatal(err)
	}
	if detail.CompareRef != "origin/feat-pr" || detail.CompareSHA != origPRHead {
		t.Fatalf("LoadReview missing compare metadata: %+v", detail)
	}

	// 5. Sensitive repositories must be refused on RegisterWithCompare, ListCompareTargets, and CompareReview.
	sensMgr, err := NewManager(state, nil, []string{repo}, nil)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := sensMgr.RegisterWithCompare(ctx, repo, "feat-pr", baseSHA, "origin/feat-pr"); !errors.Is(err, ErrSensitiveRefused) {
		t.Fatalf("expected ErrSensitiveRefused on RegisterWithCompare, got %v", err)
	}
	if _, err := sensMgr.ListCompareTargets(ctx, regCmp.ID); !errors.Is(err, ErrSensitiveRefused) {
		t.Fatalf("expected ErrSensitiveRefused on ListCompareTargets, got %v", err)
	}
	if _, err := sensMgr.CompareReview(ctx, regCmp.ID, "origin/feat-pr", false); !errors.Is(err, ErrSensitiveRefused) {
		t.Fatalf("expected ErrSensitiveRefused on CompareReview, got %v", err)
	}

	// 6. UTF-8 safe rune truncation for reflog messages.
	utf8Str := strings.Repeat("한글", 30)
	trunc := truncateRunes(utf8Str, 10)
	if len([]rune(trunc)) != 10 || !strings.HasSuffix(trunc, "...") {
		t.Fatalf("unexpected truncated UTF-8 string: %q (runes=%d)", trunc, len([]rune(trunc)))
	}
}
