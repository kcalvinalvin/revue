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

func waitForQuestionTerminal(t *testing.T, mgr *Manager, reviewID, questionID string) Question {
	t.Helper()
	deadline := time.Now().Add(15 * time.Second)
	for time.Now().Before(deadline) {
		q, err := mgr.GetQuestion(context.Background(), reviewID, questionID)
		if err != nil {
			t.Fatalf("GetQuestion: %v", err)
		}
		if q.Status != "running" && q.Status != "queued" {
			return q
		}
		time.Sleep(25 * time.Millisecond)
	}
	t.Fatalf("timed out waiting for question %s", questionID)
	return Question{}
}

func TestQuestionReadOnlyFullResponseAndFollowUp(t *testing.T) {
	ctx := context.Background()
	repoDir, baseSHA, c1SHA, _, c3SHA := initTestRepo(t)
	stateDir := t.TempDir()

	// Dirty the checked-out worktree on purpose: read-only questions MUST still succeed!
	dirtyBeta := "// dirty local uncommitted work\n"
	if err := os.WriteFile(filepath.Join(repoDir, "beta.go"), []byte(dirtyBeta), 0644); err != nil {
		t.Fatal(err)
	}

	revMgr, err := review.NewManager(stateDir, []string{filepath.Dir(repoDir)}, nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	reg, err := revMgr.Register(ctx, repoDir, "feat/work", baseSHA)
	if err != nil {
		t.Fatal(err)
	}

	longAnswer := "Explanation: " + strings.Repeat("alpha returns 10 in commit 1 before later changes. ", 40)
	var prompts []string
	var readOnlyFlags []bool
	callCount := 0

	mgr, err := NewManager(Config{
		StateDir:       stateDir,
		Reviews:        revMgr,
		DefaultBackend: "agy",
		Runner: funcRunner{fn: func(ctx context.Context, req RunRequest) (RunResult, error) {
			callCount++
			prompts = append(prompts, req.Prompt)
			readOnlyFlags = append(readOnlyFlags, req.ReadOnly)
			if req.OnProgress != nil {
				req.OnProgress("inspecting alpha.go")
			}
			// Verify isolated worktree is checked out at c1SHA (gamma.go doesn't exist yet).
			if _, err := os.Stat(filepath.Join(req.Workdir, "gamma.go")); !os.IsNotExist(err) {
				return RunResult{}, errors.New("expected read-only worktree at c1SHA")
			}
			// Even if a misbehaving agent writes inside the disposable worktree, the real repo must NEVER change.
			_ = os.WriteFile(filepath.Join(req.Workdir, "alpha.go"), []byte("MUTATED IN ISOLATED WORKTREE"), 0644)
			if callCount == 1 {
				return RunResult{
					Summary:  truncateText(longAnswer, 1200),
					Response: longAnswer,
				}, nil
			}
			return RunResult{
				Summary:  "Follow-up confirmed.",
				Response: "Yes, changing return 10 to 42 only affects Alpha().",
			}, nil
		}},
	})
	if err != nil {
		t.Fatal(err)
	}

	started, err := mgr.StartQuestion(ctx, reg.ID, StartQuestionRequest{
		CommitSHA: c1SHA,
		FilePath:  "alpha.go",
		Line:      4,
		NewLine:   4,
		Side:      "new",
		LineText:  "\treturn 10 // bug: should be 42",
		TokenText: "Alpha",
		Question:  "Why does Alpha return 10 here?",
	})
	if err != nil {
		t.Fatalf("StartQuestion on dirty worktree: %v", err)
	}
	if started.Status != "running" || len(started.Turns) != 1 {
		t.Fatalf("unexpected initial question: %+v", started)
	}

	done := waitForQuestionTerminal(t, mgr, reg.ID, started.ID)
	if done.Status != "succeeded" {
		t.Fatalf("expected succeeded, got %+v", done)
	}
	if done.Answer != strings.TrimSpace(longAnswer) {
		t.Fatalf("expected full untruncated answer (len %d), got len %d", len(strings.TrimSpace(longAnswer)), len(done.Answer))
	}
	if len(done.Turns) != 1 || done.Turns[0].Answer != done.Answer {
		t.Fatalf("expected turn 1 answer to match: %+v", done.Turns)
	}
	if len(readOnlyFlags) != 1 || !readOnlyFlags[0] {
		t.Fatalf("expected ReadOnly=true on runner request")
	}
	if !strings.Contains(prompts[0], "STRICT READ-ONLY MODE") || !strings.Contains(prompts[0], "Why does Alpha return 10 here?") {
		t.Fatalf("unexpected prompt: %s", prompts[0])
	}

	// Verify real repo HEAD, alpha.go, and dirty beta.go were completely untouched, and NO LineComment was created.
	headNow, _ := gitRun(ctx, repoDir, nil, "rev-parse", "HEAD")
	if strings.TrimSpace(headNow) != c3SHA {
		t.Fatalf("expected HEAD unchanged at %s, got %s", c3SHA, strings.TrimSpace(headNow))
	}
	betaNow, _ := os.ReadFile(filepath.Join(repoDir, "beta.go"))
	if string(betaNow) != dirtyBeta {
		t.Fatalf("expected dirty beta.go untouched, got %q", string(betaNow))
	}
	alphaNow, _ := os.ReadFile(filepath.Join(repoDir, "alpha.go"))
	if strings.Contains(string(alphaNow), "MUTATED") {
		t.Fatalf("isolated worktree mutation leaked into real repo!")
	}
	comments, err := revMgr.ListComments(ctx, reg.ID, "")
	if err != nil {
		t.Fatal(err)
	}
	if len(comments) != 0 {
		t.Fatalf("expected 0 queued line comments after asking question, got %d", len(comments))
	}

	// Ask a follow-up question in the same thread.
	followed, err := mgr.AskFollowUp(ctx, reg.ID, done.ID, FollowUpQuestionRequest{
		Question: "Would changing it to 42 break anything else?",
	})
	if err != nil {
		t.Fatalf("AskFollowUp: %v", err)
	}
	if len(followed.Turns) != 2 || followed.Status != "running" {
		t.Fatalf("unexpected follow-up state: %+v", followed)
	}
	done2 := waitForQuestionTerminal(t, mgr, reg.ID, done.ID)
	if done2.Status != "succeeded" || len(done2.Turns) != 2 {
		t.Fatalf("expected 2 succeeded turns, got %+v", done2)
	}
	if !strings.Contains(prompts[1], "Previous conversation in this thread:") ||
		!strings.Contains(prompts[1], "Why does Alpha return 10 here?") ||
		!strings.Contains(prompts[1], "Would changing it to 42 break anything else?") {
		t.Fatalf("follow-up prompt missing conversation context:\n%s", prompts[1])
	}
	if done2.Answer != "Yes, changing return 10 to 42 only affects Alpha()." {
		t.Fatalf("unexpected follow-up answer: %q", done2.Answer)
	}

	// Delete finished question works.
	if err := mgr.DeleteQuestion(ctx, reg.ID, done2.ID); err != nil {
		t.Fatalf("DeleteQuestion: %v", err)
	}
	list, err := mgr.ListQuestions(ctx, reg.ID, "")
	if err != nil {
		t.Fatal(err)
	}
	if len(list) != 0 {
		t.Fatalf("expected 0 questions after delete, got %d", len(list))
	}
}

func TestQuestionCommitLevelAndCommitMessageAndCancelFollowUp(t *testing.T) {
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

	blockFollowUp := make(chan struct{})
	var seenPrompts []string
	call := 0
	mgr, err := NewManager(Config{
		StateDir: stateDir,
		Reviews:  revMgr,
		Runner: funcRunner{fn: func(ctx context.Context, req RunRequest) (RunResult, error) {
			call++
			seenPrompts = append(seenPrompts, req.Prompt)
			if call == 1 {
				return RunResult{Response: "Commit 1 changes Alpha() from 1 to 10."}, nil
			}
			if call == 2 {
				close(blockFollowUp)
				<-ctx.Done()
				return RunResult{}, ctx.Err()
			}
			return RunResult{Response: "Commit message accurately describes the change."}, nil
		}},
	})
	if err != nil {
		t.Fatal(err)
	}

	// 1. Whole-commit question (empty FilePath).
	qCommit, err := mgr.StartQuestion(ctx, reg.ID, StartQuestionRequest{
		CommitSHA: c1SHA,
		Question:  "Summarize this commit.",
	})
	if err != nil {
		t.Fatalf("StartQuestion commit-level: %v", err)
	}
	if !qCommit.IsCommitLevel() || qCommit.Side != QuestionSideCommit {
		t.Fatalf("expected commit-level anchor, got side=%q path=%q", qCommit.Side, qCommit.FilePath)
	}
	done1 := waitForQuestionTerminal(t, mgr, reg.ID, qCommit.ID)
	if done1.Status != "succeeded" {
		t.Fatalf("expected succeeded, got %+v", done1)
	}
	if !strings.Contains(seenPrompts[0], "Focus: Whole commit") || !strings.Contains(seenPrompts[0], "Commit diff:") {
		t.Fatalf("expected commit diff in whole-commit prompt:\n%s", seenPrompts[0])
	}

	// 2. Follow-up that gets cancelled — prior answer MUST be preserved and DeleteQuestion must refuse while running.
	_, err = mgr.AskFollowUp(ctx, reg.ID, done1.ID, FollowUpQuestionRequest{
		Question: "Slow follow-up",
	})
	if err != nil {
		t.Fatalf("AskFollowUp: %v", err)
	}
	<-blockFollowUp

	if _, err := mgr.AskFollowUp(ctx, reg.ID, done1.ID, FollowUpQuestionRequest{Question: "overlap"}); !errors.Is(err, ErrQuestionRunning) {
		t.Fatalf("expected ErrQuestionRunning on overlapping follow-up, got %v", err)
	}
	if err := mgr.DeleteQuestion(ctx, reg.ID, done1.ID); !errors.Is(err, ErrQuestionRunning) {
		t.Fatalf("expected ErrQuestionRunning when deleting active question, got %v", err)
	}

	if _, err := mgr.CancelQuestion(ctx, reg.ID, done1.ID); err != nil {
		t.Fatalf("CancelQuestion: %v", err)
	}
	cancelled := waitForQuestionTerminal(t, mgr, reg.ID, done1.ID)
	if cancelled.Status != "cancelled" {
		t.Fatalf("expected cancelled status, got %+v", cancelled)
	}
	if cancelled.Turns[0].Status != "succeeded" || cancelled.Turns[0].Answer != "Commit 1 changes Alpha() from 1 to 10." {
		t.Fatalf("expected turn 1 answer preserved after turn 2 cancellation: %+v", cancelled.Turns[0])
	}
	if cancelled.Answer != "Commit 1 changes Alpha() from 1 to 10." {
		t.Fatalf("expected top-level last valid answer preserved, got %q", cancelled.Answer)
	}

	// 3. Commit-message anchored question.
	qMsg, err := mgr.StartQuestion(ctx, reg.ID, StartQuestionRequest{
		CommitSHA: c1SHA,
		FilePath:  review.CommitMessageFilePath,
		Side:      review.CommitMessageSide,
		Line:      1,
		LineText:  "feat: compute alpha value",
		Question:  "Does this subject match the diff?",
	})
	if err != nil {
		t.Fatalf("StartQuestion commit-msg: %v", err)
	}
	if !qMsg.IsCommitMessage() {
		t.Fatalf("expected IsCommitMessage=true")
	}
	doneMsg := waitForQuestionTerminal(t, mgr, reg.ID, qMsg.ID)
	if doneMsg.Status != "succeeded" {
		t.Fatalf("expected commit-message question succeeded, got %+v", doneMsg)
	}
	if !strings.Contains(seenPrompts[2], "Focus: Commit message line 1 (subject)") {
		t.Fatalf("unexpected commit-message prompt:\n%s", seenPrompts[2])
	}
}

func TestQuestionInputHardeningSymlinkIsolationAndPromptCap(t *testing.T) {
	ctx := context.Background()
	repoDir, baseSHA, c1SHA, _, _ := initTestRepo(t)
	stateDir := t.TempDir()

	// Create an outside secret file and commit a symlink pointing to it inside the repo.
	outsideFile := filepath.Join(t.TempDir(), "outside-secret.txt")
	if err := os.WriteFile(outsideFile, []byte("TOP_SECRET_OUTSIDE_DATA\n"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(outsideFile, filepath.Join(repoDir, "escape.txt")); err != nil {
		t.Fatal(err)
	}
	env := []string{
		"GIT_AUTHOR_NAME=Alice Dev",
		"GIT_AUTHOR_EMAIL=alice@example.com",
		"GIT_COMMITTER_NAME=Alice Dev",
		"GIT_COMMITTER_EMAIL=alice@example.com",
	}
	if _, err := gitRun(ctx, repoDir, env, "add", "escape.txt"); err != nil {
		t.Fatal(err)
	}
	if _, err := gitRun(ctx, repoDir, env, "commit", "-m", "add symlink"); err != nil {
		t.Fatal(err)
	}
	symSHA, err := gitRun(ctx, repoDir, nil, "rev-parse", "HEAD")
	if err != nil {
		t.Fatal(err)
	}
	symSHA = strings.TrimSpace(symSHA)

	revMgr, err := review.NewManager(stateDir, nil, nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	reg, err := revMgr.Register(ctx, repoDir, "feat/work", baseSHA)
	if err != nil {
		t.Fatal(err)
	}

	var lastPrompt string
	mgr, err := NewManager(Config{
		StateDir: stateDir,
		Reviews:  revMgr,
		Runner: funcRunner{fn: func(ctx context.Context, req RunRequest) (RunResult, error) {
			lastPrompt = req.Prompt
			return RunResult{Response: "Answer ok."}, nil
		}},
	})
	if err != nil {
		t.Fatal(err)
	}

	// 1. Flag-like CommitSHA must be rejected.
	if _, err := mgr.StartQuestion(ctx, reg.ID, StartQuestionRequest{
		CommitSHA: "--default=HEAD",
		Question:  "test",
	}); err == nil {
		t.Fatalf("expected flag-like CommitSHA to be rejected")
	}

	// 2. Path traversal and NUL bytes must be rejected.
	for _, badPath := range []string{"../outside.go", "/etc/passwd", "foo\x00bar.go"} {
		if _, err := mgr.StartQuestion(ctx, reg.ID, StartQuestionRequest{
			CommitSHA: c1SHA,
			FilePath:  badPath,
			Line:      1,
			Question:  "test",
		}); err == nil {
			t.Fatalf("expected bad path %q to be rejected", badPath)
		}
	}

	// 3. A real file literally named COMMIT_MSG with side="new" stays a code-file anchor.
	fp, side, ln, err := normalizeQuestionAnchor("COMMIT_MSG", "new", 5, 0, 5)
	if err != nil || fp != "COMMIT_MSG" || side != "new" || ln != 5 {
		t.Fatalf("unexpected normalizeQuestionAnchor for COMMIT_MSG+new: %q %q %d %v", fp, side, ln, err)
	}

	// 4. Symlink file context read must NEVER leak external file contents into prompt.
	started, err := mgr.StartQuestion(ctx, reg.ID, StartQuestionRequest{
		CommitSHA: symSHA,
		FilePath:  "escape.txt",
		Line:      1,
		Side:      "new",
		Question:  "What is in escape.txt?",
	})
	if err != nil {
		t.Fatalf("StartQuestion symlink: %v", err)
	}
	done := waitForQuestionTerminal(t, mgr, reg.ID, started.ID)
	if done.Status != "succeeded" {
		t.Fatalf("expected succeeded, got %+v", done)
	}
	if strings.Contains(lastPrompt, "TOP_SECRET_OUTSIDE_DATA") {
		t.Fatalf("symlink target contents leaked into prompt!")
	}
}
