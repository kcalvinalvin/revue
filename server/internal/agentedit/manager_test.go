package agentedit

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/kcalvinalvin/revue/server/internal/review"
)

type funcRunner struct {
	fn func(ctx context.Context, req RunRequest) (RunResult, error)
}

func (f funcRunner) Run(ctx context.Context, req RunRequest) (RunResult, error) {
	return f.fn(ctx, req)
}

func initTestRepo(t *testing.T) (repoDir, baseSHA, c1SHA, c2SHA, c3SHA string) {
	t.Helper()
	ctx := context.Background()
	repoDir = t.TempDir()

	env := []string{
		"GIT_AUTHOR_NAME=Alice Dev",
		"GIT_AUTHOR_EMAIL=alice@example.com",
		"GIT_AUTHOR_DATE=2026-01-02T03:04:05Z",
		"GIT_COMMITTER_NAME=Alice Dev",
		"GIT_COMMITTER_EMAIL=alice@example.com",
		"GIT_COMMITTER_DATE=2026-01-02T03:04:05Z",
	}

	mustGit := func(args ...string) string {
		t.Helper()
		out, err := gitRun(ctx, repoDir, env, args...)
		if err != nil {
			t.Fatalf("git %v: %v", args, err)
		}
		return strings.TrimSpace(out)
	}

	mustGit("init", "-b", "main")
	mustGit("config", "user.name", "Alice Dev")
	mustGit("config", "user.email", "alice@example.com")

	write := func(rel, content string) {
		t.Helper()
		p := filepath.Join(repoDir, rel)
		if err := os.MkdirAll(filepath.Dir(p), 0755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(p, []byte(content), 0644); err != nil {
			t.Fatal(err)
		}
	}

	write("alpha.go", "package demo\n\nfunc Alpha() int {\n\treturn 1\n}\n")
	write("beta.go", "package demo\n\nfunc Beta() int {\n\treturn 2\n}\n")
	mustGit("add", "-A")
	mustGit("commit", "-m", "base commit")
	baseSHA = mustGit("rev-parse", "HEAD")

	mustGit("checkout", "-b", "feat/work")

	// Commit 1: modifies alpha.go
	write("alpha.go", "package demo\n\nfunc Alpha() int {\n\treturn 10 // bug: should be 42\n}\n")
	mustGit("add", "alpha.go")
	mustGit("commit", "-m", "feat: compute alpha value")
	c1SHA = mustGit("rev-parse", "HEAD")

	// Commit 2: modifies beta.go (independent of alpha.go)
	write("beta.go", "package demo\n\nfunc Beta() int {\n\treturn 20\n}\n")
	mustGit("add", "beta.go")
	mustGit("commit", "-m", "feat: compute beta value")
	c2SHA = mustGit("rev-parse", "HEAD")

	// Commit 3: adds gamma.go
	write("gamma.go", "package demo\n\nfunc Gamma() int {\n\treturn 30\n}\n")
	mustGit("add", "gamma.go")
	mustGit("commit", "-m", "feat: add gamma helper")
	c3SHA = mustGit("rev-parse", "HEAD")

	return repoDir, baseSHA, c1SHA, c2SHA, c3SHA
}

func waitForJobTerminal(t *testing.T, mgr *Manager, reviewID, jobID string) Job {
	t.Helper()
	deadline := time.Now().Add(15 * time.Second)
	for time.Now().Before(deadline) {
		job, err := mgr.GetJob(context.Background(), reviewID, jobID)
		if err != nil {
			t.Fatalf("GetJob: %v", err)
		}
		if job.Status != "running" && job.Status != "queued" {
			return job
		}
		time.Sleep(25 * time.Millisecond)
	}
	t.Fatalf("timed out waiting for job %s", jobID)
	return Job{}
}

func TestEditEarlierCommitRebasesAndReverts(t *testing.T) {
	ctx := context.Background()
	repoDir, baseSHA, c1SHA, c2SHA, c3SHA := initTestRepo(t)
	stateDir := t.TempDir()

	revMgr, err := review.NewManager(stateDir, []string{filepath.Dir(repoDir)}, nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	reg, err := revMgr.Register(ctx, repoDir, "feat/work", baseSHA)
	if err != nil {
		t.Fatal(err)
	}

	// Approve commits 1, 2, and 3 before editing commit 1.
	for i, sha := range []string{c1SHA, c2SHA, c3SHA} {
		if _, err := revMgr.Decide(ctx, reg.ID, "op_"+string(rune('a'+i)), sha, "yes", 1, 0); err != nil {
			t.Fatalf("decide %s: %v", sha, err)
		}
	}

	var seenPrompt string
	runner := funcRunner{fn: func(ctx context.Context, req RunRequest) (RunResult, error) {
		seenPrompt = req.Prompt
		if req.OnProgress != nil {
			req.OnProgress("editing alpha.go")
		}
		// Ensure isolated worktree is checked out at c1SHA (so gamma.go does not exist yet!).
		if _, err := os.Stat(filepath.Join(req.Workdir, "gamma.go")); !os.IsNotExist(err) {
			return RunResult{}, errors.New("expected worktree to be at commit 1 before gamma.go existed")
		}
		updated := "package demo\n\nfunc Alpha() int {\n\treturn 42\n}\n"
		if err := os.WriteFile(filepath.Join(req.Workdir, "alpha.go"), []byte(updated), 0644); err != nil {
			return RunResult{}, err
		}
		return RunResult{Summary: "Updated Alpha() to return 42."}, nil
	}}

	editMgr, err := NewManager(Config{
		StateDir:       stateDir,
		Reviews:        revMgr,
		Runner:         runner,
		DefaultBackend: "agy",
	})
	if err != nil {
		t.Fatal(err)
	}

	started, err := editMgr.StartEdit(ctx, reg.ID, StartEditRequest{
		CommitSHA:       c1SHA,
		ExpectedHeadSHA: c3SHA,
		FilePath:        "alpha.go",
		Line:            4,
		NewLine:         4,
		Side:            "new",
		LineText:        "\treturn 10 // bug: should be 42",
		TokenText:       "Alpha",
		Instruction:     "Change the return value from 10 to 42 and drop the bug comment.",
	})
	if err != nil {
		t.Fatalf("StartEdit: %v", err)
	}
	if started.Backend != "agy" {
		t.Fatalf("expected default backend agy, got %q", started.Backend)
	}

	done := waitForJobTerminal(t, editMgr, reg.ID, started.ID)
	if done.Status != "succeeded" {
		t.Fatalf("expected succeeded, got %s (err=%s)", done.Status, done.Error)
	}
	if done.RebasedCommits != 2 {
		t.Fatalf("expected 2 rebased descendants, got %d", done.RebasedCommits)
	}
	if !done.Revertible {
		t.Fatalf("expected job to be revertible")
	}
	if !strings.Contains(seenPrompt, "Change the return value from 10 to 42") {
		t.Fatalf("prompt missing reviewer instruction: %s", seenPrompt)
	}

	// Checked-out working tree should now reflect the updated alpha.go AND keep beta.go & gamma.go.
	alphaBytes, err := os.ReadFile(filepath.Join(repoDir, "alpha.go"))
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(alphaBytes), "return 42") {
		t.Fatalf("expected working tree alpha.go to contain return 42, got:\n%s", string(alphaBytes))
	}
	if _, err := os.Stat(filepath.Join(repoDir, "gamma.go")); err != nil {
		t.Fatalf("expected gamma.go to remain after descendant rebase: %v", err)
	}

	// Verify Revue commit decisions: c1 became undecided (patch changed), c2 & c3 stayed approved via CommitKey!
	detail, err := revMgr.LoadReview(ctx, reg.ID)
	if err != nil {
		t.Fatal(err)
	}
	if len(detail.Commits) != 3 {
		t.Fatalf("expected 3 commits, got %d", len(detail.Commits))
	}
	if detail.Commits[0].SHA != done.NewCommitSHA {
		t.Fatalf("expected commit 0 SHA %s, got %s", done.NewCommitSHA, detail.Commits[0].SHA)
	}
	if detail.Commits[0].Decision != "undecided" {
		t.Fatalf("expected edited commit 0 decision undecided, got %q", detail.Commits[0].Decision)
	}
	if detail.Commits[1].Decision != "yes" || detail.Commits[2].Decision != "yes" {
		t.Fatalf("expected rebased commits 1 & 2 to preserve yes approval, got %q and %q", detail.Commits[1].Decision, detail.Commits[2].Decision)
	}

	// Verify CompareReview against pre-edit head works seamlessly!
	cmp, err := revMgr.CompareReview(ctx, reg.ID, done.OldHeadSHA, false)
	if err != nil {
		t.Fatalf("CompareReview vs pre-edit head: %v", err)
	}
	if cmp.Summary.Reworked != 1 {
		t.Fatalf("expected 1 reworked commit in interdiff, got %+v", cmp.Summary)
	}

	// Verify 1-tap Revert restores exact OldHeadSHA and working tree, and re-opens the comment.
	reverted, err := editMgr.RevertJob(ctx, reg.ID, done.ID)
	if err != nil {
		t.Fatalf("RevertJob: %v", err)
	}
	if reverted.Status != "reverted" || reverted.Revertible {
		t.Fatalf("unexpected reverted job state: %+v", reverted)
	}
	headNow, err := gitRun(ctx, repoDir, nil, "rev-parse", "HEAD")
	if err != nil {
		t.Fatal(err)
	}
	if strings.TrimSpace(headNow) != c3SHA {
		t.Fatalf("expected HEAD restored to %s, got %s", c3SHA, strings.TrimSpace(headNow))
	}
	alphaReverted, _ := os.ReadFile(filepath.Join(repoDir, "alpha.go"))
	if !strings.Contains(string(alphaReverted), "return 10") {
		t.Fatalf("expected alpha.go reverted to return 10, got:\n%s", string(alphaReverted))
	}
	comments, err := revMgr.ListComments(ctx, reg.ID, "")
	if err != nil {
		t.Fatal(err)
	}
	if len(comments) != 1 || comments[0].Status != "open" {
		t.Fatalf("expected reverted comment to reopen, got %+v", comments)
	}
}

func TestDirtyWorktreeRefusesBeforeRunningAgent(t *testing.T) {
	ctx := context.Background()
	repoDir, baseSHA, c1SHA, _, _ := initTestRepo(t)
	stateDir := t.TempDir()

	revMgr, err := review.NewManager(stateDir, nil, nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	reg, err := revMgr.Register(ctx, repoDir, "feat/work", baseSHA)
	if err != nil {
		t.Fatal(err)
	}

	// Dirty a tracked file in the checked-out worktree.
	if err := os.WriteFile(filepath.Join(repoDir, "beta.go"), []byte("// dirty local edit\n"), 0644); err != nil {
		t.Fatal(err)
	}

	agentCalled := false
	editMgr, err := NewManager(Config{
		StateDir: stateDir,
		Reviews:  revMgr,
		Runner: funcRunner{fn: func(ctx context.Context, req RunRequest) (RunResult, error) {
			agentCalled = true
			return RunResult{}, nil
		}},
	})
	if err != nil {
		t.Fatal(err)
	}

	_, err = editMgr.StartEdit(ctx, reg.ID, StartEditRequest{
		CommitSHA:   c1SHA,
		FilePath:    "alpha.go",
		Line:        4,
		Instruction: "fix alpha",
	})
	if !errors.Is(err, ErrWorktreeDirty) {
		t.Fatalf("expected ErrWorktreeDirty, got %v", err)
	}
	if agentCalled {
		t.Fatalf("agent should NOT have been called when worktree is dirty")
	}
}

func TestRebaseConflictLeavesBranchUntouched(t *testing.T) {
	ctx := context.Background()
	repoDir, baseSHA, c1SHA, _, _ := initTestRepo(t)
	stateDir := t.TempDir()

	// Add a 4th commit that also edits line 4 of alpha.go so modifying line 4 in c1 will conflict on rebase.
	env := []string{
		"GIT_AUTHOR_NAME=Alice Dev",
		"GIT_AUTHOR_EMAIL=alice@example.com",
		"GIT_COMMITTER_NAME=Alice Dev",
		"GIT_COMMITTER_EMAIL=alice@example.com",
	}
	if err := os.WriteFile(filepath.Join(repoDir, "alpha.go"), []byte("package demo\n\nfunc Alpha() int {\n\treturn 11 // adjusted in commit 4\n}\n"), 0644); err != nil {
		t.Fatal(err)
	}
	if _, err := gitRun(ctx, repoDir, env, "add", "alpha.go"); err != nil {
		t.Fatal(err)
	}
	if _, err := gitRun(ctx, repoDir, env, "commit", "-m", "feat: tweak alpha return"); err != nil {
		t.Fatal(err)
	}
	c4SHA, err := gitRun(ctx, repoDir, nil, "rev-parse", "HEAD")
	if err != nil {
		t.Fatal(err)
	}
	c4SHA = strings.TrimSpace(c4SHA)

	revMgr, err := review.NewManager(stateDir, nil, nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	reg, err := revMgr.Register(ctx, repoDir, "feat/work", baseSHA)
	if err != nil {
		t.Fatal(err)
	}

	editMgr, err := NewManager(Config{
		StateDir: stateDir,
		Reviews:  revMgr,
		Runner: funcRunner{fn: func(ctx context.Context, req RunRequest) (RunResult, error) {
			if err := os.WriteFile(filepath.Join(req.Workdir, "alpha.go"), []byte("package demo\n\nfunc Alpha() int {\n\treturn 999 // conflicting rewrite\n}\n"), 0644); err != nil {
				return RunResult{}, err
			}
			return RunResult{Summary: "Changed Alpha to 999."}, nil
		}},
	})
	if err != nil {
		t.Fatal(err)
	}

	started, err := editMgr.StartEdit(ctx, reg.ID, StartEditRequest{
		CommitSHA:   c1SHA,
		FilePath:    "alpha.go",
		Line:        4,
		Instruction: "Return 999 instead",
	})
	if err != nil {
		t.Fatal(err)
	}
	done := waitForJobTerminal(t, editMgr, reg.ID, started.ID)
	if done.Status != "failed" {
		t.Fatalf("expected failed on rebase conflict, got %s", done.Status)
	}
	if !strings.Contains(done.Error, "conflict") || !strings.Contains(done.Error, "alpha.go") {
		t.Fatalf("expected conflict error mentioning alpha.go, got: %s", done.Error)
	}

	headNow, _ := gitRun(ctx, repoDir, nil, "rev-parse", "HEAD")
	if strings.TrimSpace(headNow) != c4SHA {
		t.Fatalf("expected real branch HEAD untouched at %s, got %s", c4SHA, strings.TrimSpace(headNow))
	}
}

func TestQueuedBatchCommentsAndNonCheckedOutBranch(t *testing.T) {
	ctx := context.Background()
	repoDir, baseSHA, _, _, c3SHA := initTestRepo(t)
	stateDir := t.TempDir()

	// Switch checked-out worktree to main so feat/work is NOT checked out anywhere.
	if _, err := gitRun(ctx, repoDir, nil, "checkout", "main"); err != nil {
		t.Fatal(err)
	}

	revMgr, err := review.NewManager(stateDir, nil, nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	reg, err := revMgr.Register(ctx, repoDir, "feat/work", baseSHA)
	if err != nil {
		t.Fatal(err)
	}

	cmt1, err := revMgr.CreateComment(ctx, reg.ID, review.CreateCommentInput{
		CommitSHA: c3SHA,
		FilePath:  "gamma.go",
		Line:      3,
		Body:      "Add doc comment to Gamma",
	})
	if err != nil {
		t.Fatal(err)
	}
	cmt2, err := revMgr.CreateComment(ctx, reg.ID, review.CreateCommentInput{
		CommitSHA: c3SHA,
		FilePath:  "gamma.go",
		Line:      4,
		Body:      "Return 300 instead of 30",
	})
	if err != nil {
		t.Fatal(err)
	}

	editMgr, err := NewManager(Config{
		StateDir: stateDir,
		Reviews:  revMgr,
		Runner: funcRunner{fn: func(ctx context.Context, req RunRequest) (RunResult, error) {
			content := "package demo\n\n// Gamma returns the configured gamma value.\nfunc Gamma() int {\n\treturn 300\n}\n"
			if err := os.WriteFile(filepath.Join(req.Workdir, "gamma.go"), []byte(content), 0644); err != nil {
				return RunResult{}, err
			}
			// Simulate an agent that mistakenly runs git commit itself — Revue should still fold cleanly into c3!
			env := []string{
				"GIT_AUTHOR_NAME=Agent",
				"GIT_AUTHOR_EMAIL=agent@local",
				"GIT_COMMITTER_NAME=Agent",
				"GIT_COMMITTER_EMAIL=agent@local",
			}
			if _, err := gitRun(ctx, req.Workdir, env, "add", "gamma.go"); err != nil {
				return RunResult{}, err
			}
			if _, err := gitRun(ctx, req.Workdir, env, "-c", "commit.gpgsign=false", "commit", "-m", "extra commit"); err != nil {
				return RunResult{}, err
			}
			return RunResult{Summary: "Added doc comment and returned 300."}, nil
		}},
	})
	if err != nil {
		t.Fatal(err)
	}

	started, err := editMgr.StartEdit(ctx, reg.ID, StartEditRequest{
		CommitSHA:  c3SHA,
		CommentIDs: []string{cmt1.ID, cmt2.ID},
	})
	if err != nil {
		t.Fatal(err)
	}
	done := waitForJobTerminal(t, editMgr, reg.ID, started.ID)
	if done.Status != "succeeded" {
		t.Fatalf("expected succeeded, got %s (err=%s)", done.Status, done.Error)
	}

	// Branch feat/work should still have exactly 3 commits above main (extra agent commit was squashed cleanly into c3).
	countOut, err := gitRun(ctx, repoDir, nil, "rev-list", "--count", baseSHA+"..feat/work")
	if err != nil {
		t.Fatal(err)
	}
	if strings.TrimSpace(countOut) != "3" {
		t.Fatalf("expected 3 commits on feat/work, got %s", strings.TrimSpace(countOut))
	}
	gammaAtBranch, err := gitRun(ctx, repoDir, nil, "show", "feat/work:gamma.go")
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(gammaAtBranch, "return 300") || !strings.Contains(gammaAtBranch, "// Gamma returns") {
		t.Fatalf("unexpected gamma.go on feat/work:\n%s", gammaAtBranch)
	}
}

func TestNoOpAgentFailsCleanlyWithoutTouchingBranch(t *testing.T) {
	ctx := context.Background()
	repoDir, baseSHA, c1SHA, _, c3SHA := initTestRepo(t)
	stateDir := t.TempDir()

	revMgr, err := review.NewManager(stateDir, nil, nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	reg, err := revMgr.Register(ctx, repoDir, "feat/work", baseSHA)
	if err != nil {
		t.Fatal(err)
	}

	editMgr, err := NewManager(Config{
		StateDir: stateDir,
		Reviews:  revMgr,
		Runner: funcRunner{fn: func(ctx context.Context, req RunRequest) (RunResult, error) {
			return RunResult{Summary: "Nothing needed changing."}, nil
		}},
	})
	if err != nil {
		t.Fatal(err)
	}

	started, err := editMgr.StartEdit(ctx, reg.ID, StartEditRequest{
		CommitSHA:   c1SHA,
		FilePath:    "alpha.go",
		Line:        4,
		Instruction: "No-op test",
	})
	if err != nil {
		t.Fatal(err)
	}
	done := waitForJobTerminal(t, editMgr, reg.ID, started.ID)
	if done.Status != "failed" || !strings.Contains(done.Error, "without making any file changes") {
		t.Fatalf("expected no-change failure, got %+v", done)
	}
	headNow, _ := gitRun(ctx, repoDir, nil, "rev-parse", "HEAD")
	if strings.TrimSpace(headNow) != c3SHA {
		t.Fatalf("expected HEAD unchanged at %s, got %s", c3SHA, strings.TrimSpace(headNow))
	}
}

func TestCancelRunningEditReopensCommentAndLeavesBranchUntouched(t *testing.T) {
	ctx := context.Background()
	repoDir, baseSHA, c1SHA, _, c3SHA := initTestRepo(t)
	stateDir := t.TempDir()

	revMgr, err := review.NewManager(stateDir, nil, nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	reg, err := revMgr.Register(ctx, repoDir, "feat/work", baseSHA)
	if err != nil {
		t.Fatal(err)
	}

	entered := make(chan struct{})
	editMgr, err := NewManager(Config{
		StateDir: stateDir,
		Reviews:  revMgr,
		Runner: funcRunner{fn: func(ctx context.Context, req RunRequest) (RunResult, error) {
			close(entered)
			<-ctx.Done()
			return RunResult{}, ctx.Err()
		}},
	})
	if err != nil {
		t.Fatal(err)
	}

	started, err := editMgr.StartEdit(ctx, reg.ID, StartEditRequest{
		CommitSHA:   c1SHA,
		FilePath:    "alpha.go",
		Line:        4,
		Instruction: "Slow edit to cancel",
	})
	if err != nil {
		t.Fatal(err)
	}
	<-entered

	if _, err := editMgr.CancelJob(ctx, reg.ID, started.ID); err != nil {
		t.Fatalf("CancelJob: %v", err)
	}
	done := waitForJobTerminal(t, editMgr, reg.ID, started.ID)
	if done.Status != "cancelled" {
		t.Fatalf("expected cancelled status, got %+v", done)
	}
	headNow, _ := gitRun(ctx, repoDir, nil, "rev-parse", "HEAD")
	if strings.TrimSpace(headNow) != c3SHA {
		t.Fatalf("expected HEAD unchanged at %s, got %s", c3SHA, strings.TrimSpace(headNow))
	}
	comments, err := revMgr.ListComments(ctx, reg.ID, "")
	if err != nil {
		t.Fatal(err)
	}
	if len(comments) != 1 || comments[0].Status != "open" {
		t.Fatalf("expected cancelled comment reopened, got %+v", comments)
	}
}

func TestRebasePreservesDescendantAuthorsAndDates(t *testing.T) {
	ctx := context.Background()
	repoDir, baseSHA, c1SHA, _, _ := initTestRepo(t)
	stateDir := t.TempDir()

	// Add a 4th commit authored by a DIFFERENT author & date to verify descendant rebase does NOT overwrite authorship.
	bobEnv := []string{
		"GIT_AUTHOR_NAME=Bob Contributor",
		"GIT_AUTHOR_EMAIL=bob@example.com",
		"GIT_AUTHOR_DATE=2026-02-03T04:05:06Z",
		"GIT_COMMITTER_NAME=Bob Contributor",
		"GIT_COMMITTER_EMAIL=bob@example.com",
		"GIT_COMMITTER_DATE=2026-02-03T04:05:06Z",
	}
	if err := os.WriteFile(filepath.Join(repoDir, "delta.go"), []byte("package demo\n\nfunc Delta() int { return 40 }\n"), 0644); err != nil {
		t.Fatal(err)
	}
	if _, err := gitRun(ctx, repoDir, bobEnv, "add", "delta.go"); err != nil {
		t.Fatal(err)
	}
	if _, err := gitRun(ctx, repoDir, bobEnv, "commit", "-m", "feat: add delta by Bob"); err != nil {
		t.Fatal(err)
	}

	revMgr, err := review.NewManager(stateDir, nil, nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	reg, err := revMgr.Register(ctx, repoDir, "feat/work", baseSHA)
	if err != nil {
		t.Fatal(err)
	}

	editMgr, err := NewManager(Config{
		StateDir: stateDir,
		Reviews:  revMgr,
		Runner: funcRunner{fn: func(ctx context.Context, req RunRequest) (RunResult, error) {
			return RunResult{Summary: "Updated Alpha to 42."}, os.WriteFile(
				filepath.Join(req.Workdir, "alpha.go"),
				[]byte("package demo\n\nfunc Alpha() int {\n\treturn 42\n}\n"),
				0644,
			)
		}},
	})
	if err != nil {
		t.Fatal(err)
	}

	started, err := editMgr.StartEdit(ctx, reg.ID, StartEditRequest{
		CommitSHA:   c1SHA,
		FilePath:    "alpha.go",
		Line:        4,
		Instruction: "Return 42",
	})
	if err != nil {
		t.Fatal(err)
	}
	done := waitForJobTerminal(t, editMgr, reg.ID, started.ID)
	if done.Status != "succeeded" {
		t.Fatalf("expected succeeded, got %+v", done)
	}

	// Verify Commit 1 kept Alice's author/date.
	c1Meta, err := readCommitMeta(ctx, repoDir, done.NewCommitSHA)
	if err != nil {
		t.Fatal(err)
	}
	if c1Meta.AuthorName != "Alice Dev" || c1Meta.AuthorEmail != "alice@example.com" || c1Meta.AuthorDate != "2026-01-02T03:04:05Z" {
		t.Fatalf("target commit author/date changed: %+v", c1Meta)
	}

	// Verify rebased HEAD (Commit 4) kept Bob's author/date!
	headMeta, err := readCommitMeta(ctx, repoDir, done.NewHeadSHA)
	if err != nil {
		t.Fatal(err)
	}
	if headMeta.AuthorName != "Bob Contributor" || headMeta.AuthorEmail != "bob@example.com" || headMeta.AuthorDate != "2026-02-03T04:05:06Z" {
		t.Fatalf("rebased descendant commit lost original author/date: %+v", headMeta)
	}
}

func TestRefusesEditWhenDescendantMergeCommitExists(t *testing.T) {
	ctx := context.Background()
	repoDir, baseSHA, c1SHA, _, _ := initTestRepo(t)
	stateDir := t.TempDir()

	env := []string{
		"GIT_AUTHOR_NAME=Alice Dev",
		"GIT_AUTHOR_EMAIL=alice@example.com",
		"GIT_COMMITTER_NAME=Alice Dev",
		"GIT_COMMITTER_EMAIL=alice@example.com",
	}
	if _, err := gitRun(ctx, repoDir, env, "checkout", "-b", "side", baseSHA); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(repoDir, "side.go"), []byte("package demo\n"), 0644); err != nil {
		t.Fatal(err)
	}
	if _, err := gitRun(ctx, repoDir, env, "add", "side.go"); err != nil {
		t.Fatal(err)
	}
	if _, err := gitRun(ctx, repoDir, env, "commit", "-m", "side commit"); err != nil {
		t.Fatal(err)
	}
	if _, err := gitRun(ctx, repoDir, env, "checkout", "feat/work"); err != nil {
		t.Fatal(err)
	}
	if _, err := gitRun(ctx, repoDir, env, "merge", "--no-ff", "-m", "merge side", "side"); err != nil {
		t.Fatal(err)
	}

	revMgr, err := review.NewManager(stateDir, nil, nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	reg, err := revMgr.Register(ctx, repoDir, "feat/work", baseSHA)
	if err != nil {
		t.Fatal(err)
	}

	called := false
	editMgr, err := NewManager(Config{
		StateDir: stateDir,
		Reviews:  revMgr,
		Runner: funcRunner{fn: func(ctx context.Context, req RunRequest) (RunResult, error) {
			called = true
			return RunResult{}, nil
		}},
	})
	if err != nil {
		t.Fatal(err)
	}

	_, err = editMgr.StartEdit(ctx, reg.ID, StartEditRequest{
		CommitSHA:   c1SHA,
		FilePath:    "alpha.go",
		Line:        4,
		Instruction: "Return 42",
	})
	if !errors.Is(err, ErrMergeCommitInRange) {
		t.Fatalf("expected ErrMergeCommitInRange, got %v", err)
	}
	if called {
		t.Fatalf("agent should not run when descendant merge commit exists")
	}
}

func TestLiveAgyEditEndToEnd(t *testing.T) {
	if os.Getenv("REVUE_LIVE_AGY_TEST") != "1" {
		t.Skip("set REVUE_LIVE_AGY_TEST=1 to run live agy CLI end-to-end test")
	}
	ctx := context.Background()
	repoDir, baseSHA, c1SHA, _, c3SHA := initTestRepo(t)
	stateDir := t.TempDir()

	revMgr, err := review.NewManager(stateDir, nil, nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	reg, err := revMgr.Register(ctx, repoDir, "feat/work", baseSHA)
	if err != nil {
		t.Fatal(err)
	}

	editMgr, err := NewManager(Config{
		StateDir:       stateDir,
		Reviews:        revMgr,
		DefaultBackend: "agy",
		Timeout:        2 * time.Minute,
	})
	if err != nil {
		t.Fatal(err)
	}

	started, err := editMgr.StartEdit(ctx, reg.ID, StartEditRequest{
		CommitSHA:       c1SHA,
		ExpectedHeadSHA: c3SHA,
		Backend:         "agy",
		FilePath:        "alpha.go",
		Line:            4,
		NewLine:         4,
		Side:            "new",
		LineText:        "\treturn 10 // bug: should be 42",
		Instruction:     "Change the return value on line 4 of alpha.go from 10 to 42 and remove the comment.",
	})
	if err != nil {
		t.Fatalf("StartEdit: %v", err)
	}

	deadline := time.Now().Add(2 * time.Minute)
	var done Job
	for time.Now().Before(deadline) {
		done, err = editMgr.GetJob(ctx, reg.ID, started.ID)
		if err != nil {
			t.Fatal(err)
		}
		if done.Status != "running" && done.Status != "queued" {
			break
		}
		time.Sleep(250 * time.Millisecond)
	}
	t.Logf("live agy job status=%s newCommit=%s rebased=%d progress=%v summary=%q err=%q",
		done.Status, done.NewShortSHA, done.RebasedCommits, done.Progress, done.Summary, done.Error)
	if done.Status != "succeeded" {
		t.Fatalf("live agy edit failed: %+v", done)
	}
	if done.RebasedCommits != 2 {
		t.Fatalf("expected 2 rebased commits, got %d", done.RebasedCommits)
	}
	got, err := os.ReadFile(filepath.Join(repoDir, "alpha.go"))
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(got), "return 42") {
		t.Fatalf("expected alpha.go to contain return 42, got:\n%s", string(got))
	}
	if _, err := os.Stat(filepath.Join(repoDir, "gamma.go")); err != nil {
		t.Fatalf("expected gamma.go preserved after descendant rebase: %v", err)
	}
}

func TestAgentEditCommitMessageOnlyRebasesAndReverts(t *testing.T) {
	ctx := context.Background()
	repoDir, baseSHA, c1SHA, c2SHA, c3SHA := initTestRepo(t)
	stateDir := t.TempDir()

	// Give c1 a realistic multi-line commit message body, then replay c2 and c3 on top so c1 is an earlier commit.
	env := []string{
		"GIT_AUTHOR_NAME=Alice Dev",
		"GIT_AUTHOR_EMAIL=alice@example.com",
		"GIT_AUTHOR_DATE=2026-01-02T03:04:05Z",
		"GIT_COMMITTER_NAME=Alice Dev",
		"GIT_COMMITTER_EMAIL=alice@example.com",
		"GIT_COMMITTER_DATE=2026-01-02T03:04:05Z",
	}
	origMsg := "feat: compute alpha value\n\nAlpha currently returns 10.\nFurthermore, Forest.Undo does not verify prevRoots.\n"
	if _, err := gitRun(ctx, repoDir, env, "checkout", "--detach", c1SHA); err != nil {
		t.Fatal(err)
	}
	if _, err := gitRunWithStdin(ctx, repoDir, env, origMsg, "commit", "--amend", "-F", "-"); err != nil {
		t.Fatal(err)
	}
	newC1, err := gitRun(ctx, repoDir, nil, "rev-parse", "HEAD")
	if err != nil {
		t.Fatal(err)
	}
	newC1 = strings.TrimSpace(newC1)
	if _, err := gitRun(ctx, repoDir, env, "checkout", "feat/work"); err != nil {
		t.Fatal(err)
	}
	if _, err := gitRun(ctx, repoDir, env, "rebase", "--onto", newC1, c1SHA); err != nil {
		t.Fatal(err)
	}
	rebasedList, err := gitRun(ctx, repoDir, nil, "rev-list", "--reverse", baseSHA+"..HEAD")
	if err != nil {
		t.Fatal(err)
	}
	shas := strings.Fields(rebasedList)
	if len(shas) != 3 {
		t.Fatalf("expected 3 commits, got %v", shas)
	}
	c1SHA, c2SHA, c3SHA = shas[0], shas[1], shas[2]

	revMgr, err := review.NewManager(stateDir, []string{filepath.Dir(repoDir)}, nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	reg, err := revMgr.Register(ctx, repoDir, "feat/work", baseSHA)
	if err != nil {
		t.Fatal(err)
	}
	for i, sha := range []string{c1SHA, c2SHA, c3SHA} {
		if _, err := revMgr.Decide(ctx, reg.ID, "msg_op_"+string(rune('a'+i)), sha, "yes", 1, 0); err != nil {
			t.Fatalf("decide %s: %v", sha, err)
		}
	}

	var seenPrompt string
	var prepopulatedContent string
	updatedMsg := "feat: compute alpha value accurately\n\nAlpha currently returns 10.\nNote: Forest.Undo verifies prevRoots indirectly via leaf count.\n"

	editMgr, err := NewManager(Config{
		StateDir:       stateDir,
		Reviews:        revMgr,
		DefaultBackend: "agy",
		Runner: funcRunner{fn: func(ctx context.Context, req RunRequest) (RunResult, error) {
			seenPrompt = req.Prompt
			msgPath := filepath.Join(req.Workdir, ".revue-commit-msg")
			raw, err := os.ReadFile(msgPath)
			if err != nil {
				return RunResult{}, err
			}
			prepopulatedContent = string(raw)
			if err := os.WriteFile(msgPath, []byte(updatedMsg), 0600); err != nil {
				return RunResult{}, err
			}
			return RunResult{Summary: "Updated commit message to clarify prevRoots behavior."}, nil
		}},
	})
	if err != nil {
		t.Fatal(err)
	}

	started, err := editMgr.StartEdit(ctx, reg.ID, StartEditRequest{
		CommitSHA:       c1SHA,
		ExpectedHeadSHA: c3SHA,
		FilePath:        review.CommitMessageFilePath,
		Line:            4,
		NewLine:         4,
		Side:            review.CommitMessageSide,
		LineText:        "Furthermore, Forest.Undo does not verify prevRoots.",
		Instruction:     "Clarify that prevRoots is checked indirectly via leaf count and tighten subject.",
	})
	if err != nil {
		t.Fatalf("StartEdit: %v", err)
	}

	done := waitForJobTerminal(t, editMgr, reg.ID, started.ID)
	if done.Status != "succeeded" {
		t.Fatalf("expected succeeded, got %s (err=%s)", done.Status, done.Error)
	}
	if done.RebasedCommits != 2 {
		t.Fatalf("expected 2 rebased descendants, got %d", done.RebasedCommits)
	}
	if done.DiffStat != "commit message updated" {
		t.Fatalf("expected commit message updated diffStat, got %q", done.DiffStat)
	}
	if !strings.Contains(prepopulatedContent, "Forest.Undo does not verify prevRoots") {
		t.Fatalf("expected prepopulated .revue-commit-msg, got %q", prepopulatedContent)
	}
	if !strings.Contains(seenPrompt, "Commit message line 4 (body)") || !strings.Contains(seenPrompt, ".revue-commit-msg") {
		t.Fatalf("unexpected commit-message prompt:\n%s", seenPrompt)
	}

	// Ensure temporary .revue-commit-msg was NOT committed to the tree.
	treeFiles, err := gitRun(ctx, repoDir, nil, "ls-tree", "-r", "--name-only", done.NewCommitSHA)
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(treeFiles, ".revue-commit-msg") {
		t.Fatalf("temporary .revue-commit-msg leaked into committed tree:\n%s", treeFiles)
	}

	// Verify commit 1 has new message, unchanged tree, and original author/date.
	newMeta, err := readCommitMeta(ctx, repoDir, done.NewCommitSHA)
	if err != nil {
		t.Fatal(err)
	}
	if normalizeCommitMessage(newMeta.Body) != normalizeCommitMessage(updatedMsg) {
		t.Fatalf("expected updated commit message %q, got %q", updatedMsg, newMeta.Body)
	}
	if newMeta.AuthorName != "Alice Dev" || newMeta.AuthorEmail != "alice@example.com" || newMeta.AuthorDate != "2026-01-02T03:04:05Z" {
		t.Fatalf("author/date not preserved: %+v", newMeta)
	}

	// Verify commit 1 became undecided while descendants 2 & 3 kept yes approval.
	detail, err := revMgr.LoadReview(ctx, reg.ID)
	if err != nil {
		t.Fatal(err)
	}
	if detail.Commits[0].Decision != "undecided" || detail.Commits[1].Decision != "yes" || detail.Commits[2].Decision != "yes" {
		t.Fatalf("unexpected decisions after message edit: [%s, %s, %s]",
			detail.Commits[0].Decision, detail.Commits[1].Decision, detail.Commits[2].Decision)
	}

	// Interdiff should classify this cleanly as message_only.
	cmp, err := revMgr.CompareReview(ctx, reg.ID, done.OldHeadSHA, false)
	if err != nil {
		t.Fatalf("CompareReview: %v", err)
	}
	if cmp.Summary.MessageOnly != 1 {
		t.Fatalf("expected 1 message_only commit in interdiff, got %+v", cmp.Summary)
	}

	// 1-tap Revert restores exact old HEAD and original commit message.
	reverted, err := editMgr.RevertJob(ctx, reg.ID, done.ID)
	if err != nil {
		t.Fatalf("RevertJob: %v", err)
	}
	if reverted.Status != "reverted" {
		t.Fatalf("expected reverted, got %+v", reverted)
	}
	restoredMeta, err := readCommitMeta(ctx, repoDir, c1SHA)
	if err != nil {
		t.Fatal(err)
	}
	if normalizeCommitMessage(restoredMeta.Body) != normalizeCommitMessage(origMsg) {
		t.Fatalf("expected original message restored, got %q", restoredMeta.Body)
	}
	headNow, _ := gitRun(ctx, repoDir, nil, "rev-parse", "HEAD")
	if strings.TrimSpace(headNow) != c3SHA {
		t.Fatalf("expected HEAD %s after revert, got %s", c3SHA, strings.TrimSpace(headNow))
	}
}

func TestAgentEditCombinedCodeAndCommitMessage(t *testing.T) {
	ctx := context.Background()
	repoDir, baseSHA, c1SHA, _, c3SHA := initTestRepo(t)
	stateDir := t.TempDir()

	revMgr, err := review.NewManager(stateDir, nil, nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	reg, err := revMgr.Register(ctx, repoDir, "feat/work", baseSHA)
	if err != nil {
		t.Fatal(err)
	}

	codeCmt, err := revMgr.CreateComment(ctx, reg.ID, review.CreateCommentInput{
		CommitSHA: c1SHA,
		FilePath:  "alpha.go",
		Line:      4,
		Body:      "Return 42 instead of 10",
	})
	if err != nil {
		t.Fatal(err)
	}
	msgCmt, err := revMgr.CreateComment(ctx, reg.ID, review.CreateCommentInput{
		CommitSHA: c1SHA,
		FilePath:  review.CommitMessageFilePath,
		Line:      1,
		Side:      review.CommitMessageSide,
		LineText:  "feat: compute alpha value",
		Body:      "Mention that Alpha returns 42",
	})
	if err != nil {
		t.Fatal(err)
	}

	editMgr, err := NewManager(Config{
		StateDir: stateDir,
		Reviews:  revMgr,
		Runner: funcRunner{fn: func(ctx context.Context, req RunRequest) (RunResult, error) {
			if err := os.WriteFile(filepath.Join(req.Workdir, "alpha.go"), []byte("package demo\n\nfunc Alpha() int {\n\treturn 42\n}\n"), 0644); err != nil {
				return RunResult{}, err
			}
			if err := os.WriteFile(filepath.Join(req.Workdir, ".revue-commit-msg"), []byte("feat: return 42 from Alpha\n"), 0600); err != nil {
				return RunResult{}, err
			}
			return RunResult{Summary: "Updated Alpha() and commit subject."}, nil
		}},
	})
	if err != nil {
		t.Fatal(err)
	}

	started, err := editMgr.StartEdit(ctx, reg.ID, StartEditRequest{
		CommitSHA:       c1SHA,
		ExpectedHeadSHA: c3SHA,
		CommentIDs:      []string{codeCmt.ID, msgCmt.ID},
	})
	if err != nil {
		t.Fatalf("StartEdit: %v", err)
	}
	done := waitForJobTerminal(t, editMgr, reg.ID, started.ID)
	if done.Status != "succeeded" {
		t.Fatalf("expected succeeded, got %+v", done)
	}
	if !strings.Contains(done.DiffStat, "commit message updated") || !strings.Contains(done.DiffStat, "alpha.go") {
		t.Fatalf("expected combined diffStat, got %q", done.DiffStat)
	}
	meta, err := readCommitMeta(ctx, repoDir, done.NewCommitSHA)
	if err != nil {
		t.Fatal(err)
	}
	if meta.Subject != "feat: return 42 from Alpha" {
		t.Fatalf("expected updated subject, got %q", meta.Subject)
	}
	alphaContent, err := os.ReadFile(filepath.Join(repoDir, "alpha.go"))
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(alphaContent), "return 42") {
		t.Fatalf("expected alpha.go updated, got %s", string(alphaContent))
	}
}

func TestAgentDirectGitAmendCommitMessageFallback(t *testing.T) {
	ctx := context.Background()
	repoDir, baseSHA, c1SHA, _, c3SHA := initTestRepo(t)
	stateDir := t.TempDir()

	revMgr, err := review.NewManager(stateDir, nil, nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	reg, err := revMgr.Register(ctx, repoDir, "feat/work", baseSHA)
	if err != nil {
		t.Fatal(err)
	}

	editMgr, err := NewManager(Config{
		StateDir: stateDir,
		Reviews:  revMgr,
		Runner: funcRunner{fn: func(ctx context.Context, req RunRequest) (RunResult, error) {
			// Simulate an agent ignoring .revue-commit-msg and running git commit --amend directly with wrong author env.
			wrongEnv := []string{
				"GIT_AUTHOR_NAME=Bot",
				"GIT_AUTHOR_EMAIL=bot@local",
				"GIT_AUTHOR_DATE=2026-12-08T00:00:00Z",
				"GIT_COMMITTER_NAME=Bot",
				"GIT_COMMITTER_EMAIL=bot@local",
			}
			if _, err := gitRun(ctx, req.Workdir, wrongEnv, "-c", "commit.gpgsign=false", "commit", "--amend", "-m", "feat: directly amended subject"); err != nil {
				return RunResult{}, err
			}
			return RunResult{Summary: "Amended directly."}, nil
		}},
	})
	if err != nil {
		t.Fatal(err)
	}

	started, err := editMgr.StartEdit(ctx, reg.ID, StartEditRequest{
		CommitSHA:       c1SHA,
		ExpectedHeadSHA: c3SHA,
		FilePath:        review.CommitMessageFilePath,
		Line:            1,
		Side:            review.CommitMessageSide,
		Instruction:     "Rewrite subject",
	})
	if err != nil {
		t.Fatal(err)
	}
	done := waitForJobTerminal(t, editMgr, reg.ID, started.ID)
	if done.Status != "succeeded" {
		t.Fatalf("expected succeeded, got %+v", done)
	}
	meta, err := readCommitMeta(ctx, repoDir, done.NewCommitSHA)
	if err != nil {
		t.Fatal(err)
	}
	if meta.Subject != "feat: directly amended subject" {
		t.Fatalf("expected directly amended subject, got %q", meta.Subject)
	}
	// Original author/date must still be preserved!
	if meta.AuthorName != "Alice Dev" || meta.AuthorEmail != "alice@example.com" || meta.AuthorDate != "2026-01-02T03:04:05Z" {
		t.Fatalf("expected original author/date preserved, got %+v", meta)
	}
}

func TestDirectEditCommitMessageRebasesRemapsCommentsAndReverts(t *testing.T) {
	ctx := context.Background()
	repoDir, baseSHA, c1SHA, c2SHA, c3SHA := initTestRepo(t)
	stateDir := t.TempDir()

	revMgr, err := review.NewManager(stateDir, []string{filepath.Dir(repoDir)}, nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	reg, err := revMgr.Register(ctx, repoDir, "feat/work", baseSHA)
	if err != nil {
		t.Fatal(err)
	}
	for i, sha := range []string{c1SHA, c2SHA, c3SHA} {
		if _, err := revMgr.Decide(ctx, reg.ID, "direct_op_"+string(rune('a'+i)), sha, "yes", 1, 0); err != nil {
			t.Fatalf("decide %s: %v", sha, err)
		}
	}

	// Queue an open code comment on c1 before directly editing c1's commit message.
	queuedCmt, err := revMgr.CreateComment(ctx, reg.ID, review.CreateCommentInput{
		CommitSHA: c1SHA,
		FilePath:  "alpha.go",
		Line:      4,
		Body:      "Keep this queued note attached after message edit",
	})
	if err != nil {
		t.Fatal(err)
	}

	editMgr, err := NewManager(Config{
		StateDir: stateDir,
		Reviews:  revMgr,
	})
	if err != nil {
		t.Fatal(err)
	}

	// Unchanged message must be rejected cleanly.
	if _, err := editMgr.EditCommitMessage(ctx, reg.ID, EditCommitMessageRequest{
		CommitSHA:       c1SHA,
		ExpectedHeadSHA: c3SHA,
		Message:         "feat: compute alpha value",
	}); !errors.Is(err, ErrNoMessageChanges) {
		t.Fatalf("expected ErrNoMessageChanges, got %v", err)
	}

	// Empty message must be rejected cleanly.
	if _, err := editMgr.EditCommitMessage(ctx, reg.ID, EditCommitMessageRequest{
		CommitSHA:       c1SHA,
		ExpectedHeadSHA: c3SHA,
		Message:         "   \n\t ",
	}); !errors.Is(err, ErrEmptyCommitMessage) {
		t.Fatalf("expected ErrEmptyCommitMessage, got %v", err)
	}

	// Apply direct commit message edit on c1.
	newMessage := "feat: compute alpha constant\n\nExplain why alpha is initialized to 10 before tuning."
	job, err := editMgr.EditCommitMessage(ctx, reg.ID, EditCommitMessageRequest{
		CommitSHA:       c1SHA,
		ExpectedHeadSHA: c3SHA,
		Message:         newMessage,
	})
	if err != nil {
		t.Fatalf("EditCommitMessage: %v", err)
	}
	if job.Backend != "direct" || job.Status != "succeeded" || !job.Revertible || job.RebasedCommits != 2 {
		t.Fatalf("unexpected direct edit job: %+v", job)
	}

	meta, err := readCommitMeta(ctx, repoDir, job.NewCommitSHA)
	if err != nil {
		t.Fatal(err)
	}
	if normalizeCommitMessage(meta.Body) != normalizeCommitMessage(newMessage) {
		t.Fatalf("expected message %q, got %q", newMessage, meta.Body)
	}
	if meta.AuthorName != "Alice Dev" || meta.AuthorDate != "2026-01-02T03:04:05Z" {
		t.Fatalf("author/date lost on direct message edit: %+v", meta)
	}

	// Queued comment on c1 should be remapped to the new amended commit SHA and stay open!
	remapped, err := revMgr.ListComments(ctx, reg.ID, job.NewCommitSHA)
	if err != nil {
		t.Fatal(err)
	}
	if len(remapped) != 1 || remapped[0].ID != queuedCmt.ID || remapped[0].Status != "open" {
		t.Fatalf("expected queued comment remapped to new commit, got %+v", remapped)
	}

	// Revert restores HEAD, original commit message, and remaps queued comment back to c1SHA.
	reverted, err := editMgr.RevertJob(ctx, reg.ID, job.ID)
	if err != nil {
		t.Fatalf("RevertJob: %v", err)
	}
	if reverted.Status != "reverted" {
		t.Fatalf("expected reverted, got %+v", reverted)
	}
	headNow, _ := gitRun(ctx, repoDir, nil, "rev-parse", "HEAD")
	if strings.TrimSpace(headNow) != c3SHA {
		t.Fatalf("expected HEAD %s after revert, got %s", c3SHA, strings.TrimSpace(headNow))
	}
	restoredComments, err := revMgr.ListComments(ctx, reg.ID, c1SHA)
	if err != nil {
		t.Fatal(err)
	}
	if len(restoredComments) != 1 || restoredComments[0].CommitSHA != c1SHA {
		t.Fatalf("expected queued comment restored to c1SHA, got %+v", restoredComments)
	}
}



