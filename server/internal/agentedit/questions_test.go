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

	// Overlapping follow-up queues cleanly instead of failing, and cancelling it removes it from the queue;
	// DeleteQuestion still refuses while the thread is active.
	queuedQ, err := mgr.AskFollowUp(ctx, reg.ID, done1.ID, FollowUpQuestionRequest{Question: "queued follow-up"})
	if err != nil {
		t.Fatalf("expected overlapping follow-up to queue cleanly, got %v", err)
	}
	if len(queuedQ.Turns) != 3 || queuedQ.Turns[2].Status != "queued" {
		t.Fatalf("expected turn 3 queued, got %+v", queuedQ.Turns)
	}
	if err := mgr.DeleteQuestion(ctx, reg.ID, done1.ID); !errors.Is(err, ErrQuestionRunning) {
		t.Fatalf("expected ErrQuestionRunning when deleting active question, got %v", err)
	}
	// Cancel the queued turn cleanly before cancelling the running turn so turn 3 does not run.
	afterCancelQueued, err := mgr.CancelQuestionTurn(ctx, reg.ID, done1.ID, queuedQ.Turns[2].ID)
	if err != nil {
		t.Fatalf("CancelQuestionTurn: %v", err)
	}
	if len(afterCancelQueued.Turns) != 2 {
		t.Fatalf("expected queued turn removed cleanly, got %d turns", len(afterCancelQueued.Turns))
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

func TestStartFixFromQuestionWholeCommitContextRemapFollowUpAndRevert(t *testing.T) {
	ctx := context.Background()
	repoDir, baseSHA, c1SHA, _, c3SHA := initTestRepo(t)
	stateDir := t.TempDir()

	revMgr, err := review.NewManager(stateDir, []string{filepath.Dir(repoDir)}, nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	reg, err := revMgr.Register(ctx, repoDir, "feat/work", baseSHA)
	if err != nil {
		t.Fatal(err)
	}

	// Ensure CreateComment still rejects empty filePath when side is empty, while accepting side="commit".
	if _, err := revMgr.CreateComment(ctx, reg.ID, review.CreateCommentInput{
		CommitSHA: c1SHA,
		Body:      "missing file path",
	}); err == nil {
		t.Fatalf("expected CreateComment with empty filePath and empty side to fail")
	}

	var (
		prompts    []string
		readOnlys  []bool
		fixAttempt int
		qAttempt   int
	)

	mgr, err := NewManager(Config{
		StateDir:       stateDir,
		Reviews:        revMgr,
		DefaultBackend: "agy",
		Runner: funcRunner{fn: func(ctx context.Context, req RunRequest) (RunResult, error) {
			prompts = append(prompts, req.Prompt)
			readOnlys = append(readOnlys, req.ReadOnly)
			if req.ReadOnly {
				qAttempt++
				switch qAttempt {
				case 1:
					return RunResult{Response: "Bug found: Alpha() returns 10 instead of 42."}, nil
				case 2:
					return RunResult{Response: "Yes, changing Alpha() to return 42 fixes the commit cleanly."}, nil
				default:
					// Turn 3 happens AFTER Fix 1 landed; verify the worktree already has return 42!
					raw, err := os.ReadFile(filepath.Join(req.Workdir, "alpha.go"))
					if err != nil {
						return RunResult{}, err
					}
					if !strings.Contains(string(raw), "return 42") {
						return RunResult{}, errors.New("expected post-fix follow-up worktree to contain return 42")
					}
					return RunResult{Response: "Confirmed: Alpha() now returns 42, though adding a doc comment would help."}, nil
				}
			}

			fixAttempt++
			if fixAttempt == 1 {
				updated := "package demo\n\nfunc Alpha() int {\n\treturn 42\n}\n"
				if err := os.WriteFile(filepath.Join(req.Workdir, "alpha.go"), []byte(updated), 0644); err != nil {
					return RunResult{}, err
				}
				return RunResult{Summary: "Updated Alpha() to return 42."}, nil
			}
			updated := "package demo\n\n// Alpha returns the canonical answer.\nfunc Alpha() int {\n\treturn 42\n}\n"
			if err := os.WriteFile(filepath.Join(req.Workdir, "alpha.go"), []byte(updated), 0644); err != nil {
				return RunResult{}, err
			}
			return RunResult{Summary: "Added doc comment to Alpha()."}, nil
		}},
	})
	if err != nil {
		t.Fatal(err)
	}

	// 1. Start whole-commit read-only Q&A on c1SHA + 1 follow-up turn.
	q, err := mgr.StartQuestion(ctx, reg.ID, StartQuestionRequest{
		CommitSHA: c1SHA,
		Question:  "Are there any bugs in this commit?",
	})
	if err != nil {
		t.Fatalf("StartQuestion: %v", err)
	}
	q = waitForQuestionTerminal(t, mgr, reg.ID, q.ID)
	if q.Status != "succeeded" || !q.IsCommitLevel() {
		t.Fatalf("unexpected Q1 result: %+v", q)
	}

	q, err = mgr.AskFollowUp(ctx, reg.ID, q.ID, FollowUpQuestionRequest{
		Question: "Should Alpha() return 42?",
	})
	if err != nil {
		t.Fatalf("AskFollowUp: %v", err)
	}
	q = waitForQuestionTerminal(t, mgr, reg.ID, q.ID)
	if q.Status != "succeeded" || len(q.Turns) != 2 {
		t.Fatalf("unexpected Q2 result: %+v", q)
	}

	// 2. Redirect the whole-commit read-only Q&A into a write-and-fix edit job.
	fixJob1, err := mgr.StartFixFromQuestion(ctx, reg.ID, q.ID, FixFromQuestionRequest{
		ExpectedHeadSHA: c3SHA,
		Instruction:     "Fix Alpha() to return 42.",
	})
	if err != nil {
		t.Fatalf("StartFixFromQuestion: %v", err)
	}
	if fixJob1.SourceQuestionID != q.ID {
		t.Fatalf("expected SourceQuestionID=%q, got %q", q.ID, fixJob1.SourceQuestionID)
	}
	if len(fixJob1.QuestionContext) != 2 {
		t.Fatalf("expected 2 QuestionContext turns, got %d", len(fixJob1.QuestionContext))
	}
	if len(fixJob1.Comments) != 1 || !fixJob1.Comments[0].IsCommitLevel() {
		t.Fatalf("expected commit-level comment on fix job, got %+v", fixJob1.Comments)
	}

	fixJob1 = waitForJobTerminal(t, mgr, reg.ID, fixJob1.ID)
	if fixJob1.Status != "succeeded" || fixJob1.NewCommitSHA == "" || fixJob1.RebasedCommits != 2 {
		t.Fatalf("unexpected fixJob1 terminal state: %+v", fixJob1)
	}
	if readOnlys[2] {
		t.Fatalf("expected ReadOnly=false for fix job run")
	}
	fixPrompt1 := prompts[2]
	if !strings.Contains(fixPrompt1, "Prior read-only Q&A discussion") ||
		!strings.Contains(fixPrompt1, "Bug found: Alpha() returns 10 instead of 42.") ||
		!strings.Contains(fixPrompt1, "Scope: Whole commit") ||
		!strings.Contains(fixPrompt1, "Fix Alpha() to return 42.") {
		t.Fatalf("fix prompt missing Q&A context or scope:\n%s", fixPrompt1)
	}

	// Verify question was linked to fixJob1 AND remapped to the new amended commit SHA.
	qAfterFix1, err := mgr.GetQuestion(ctx, reg.ID, q.ID)
	if err != nil {
		t.Fatalf("GetQuestion after fix 1: %v", err)
	}
	if len(qAfterFix1.EditJobIDs) != 1 || qAfterFix1.EditJobIDs[0] != fixJob1.ID {
		t.Fatalf("expected EditJobIDs=[%s], got %+v", fixJob1.ID, qAfterFix1.EditJobIDs)
	}
	if qAfterFix1.TargetSHA != fixJob1.NewCommitSHA {
		t.Fatalf("expected question TargetSHA remapped to %s, got %s", fixJob1.NewCommitSHA, qAfterFix1.TargetSHA)
	}

	// 3. Ask a follow-up question in the same thread AFTER the fix landed.
	qFollow, err := mgr.AskFollowUp(ctx, reg.ID, q.ID, FollowUpQuestionRequest{
		Question: "Did the fix land cleanly and is anything missing?",
	})
	if err != nil {
		t.Fatalf("post-fix AskFollowUp: %v", err)
	}
	qFollow = waitForQuestionTerminal(t, mgr, reg.ID, qFollow.ID)
	if qFollow.Status != "succeeded" {
		t.Fatalf("expected post-fix follow-up succeeded, got %+v", qFollow)
	}
	if !strings.Contains(prompts[3], "Fix(es) already applied from this thread") ||
		!strings.Contains(prompts[3], "Updated Alpha() to return 42.") {
		t.Fatalf("post-fix follow-up prompt missing prior fix summary:\n%s", prompts[3])
	}

	// 4. Escalate a second fix with empty instruction (uses default fallback) and verify PriorFixes context.
	fixJob2, err := mgr.StartFixFromQuestion(ctx, reg.ID, q.ID, FixFromQuestionRequest{
		ExpectedHeadSHA: fixJob1.NewHeadSHA,
	})
	if err != nil {
		t.Fatalf("second StartFixFromQuestion: %v", err)
	}
	fixJob2 = waitForJobTerminal(t, mgr, reg.ID, fixJob2.ID)
	if fixJob2.Status != "succeeded" {
		t.Fatalf("expected fixJob2 succeeded, got %+v", fixJob2)
	}
	if !strings.Contains(prompts[4], "Earlier fix(es) already applied from this thread") ||
		!strings.Contains(prompts[4], "Fix the issue identified in the Q&A discussion above.") {
		t.Fatalf("second fix prompt missing prior fixes or fallback instruction:\n%s", prompts[4])
	}

	qAfterFix2, err := mgr.GetQuestion(ctx, reg.ID, q.ID)
	if err != nil {
		t.Fatal(err)
	}
	if qAfterFix2.TargetSHA != fixJob2.NewCommitSHA || len(qAfterFix2.EditJobIDs) != 2 {
		t.Fatalf("unexpected question state after fix 2: %+v", qAfterFix2)
	}

	// 5. Revert fix 2 and verify question TargetSHA is remapped back to fixJob1.NewCommitSHA.
	if _, err := mgr.RevertJob(ctx, reg.ID, fixJob2.ID); err != nil {
		t.Fatalf("RevertJob: %v", err)
	}
	qAfterRevert, err := mgr.GetQuestion(ctx, reg.ID, q.ID)
	if err != nil {
		t.Fatal(err)
	}
	if qAfterRevert.TargetSHA != fixJob1.NewCommitSHA {
		t.Fatalf("expected question TargetSHA remapped back to %s after revert, got %s", fixJob1.NewCommitSHA, qAfterRevert.TargetSHA)
	}

	// 6. Reject flag-like CommitSHA in both StartEdit and StartFixFromQuestion.
	if _, err := mgr.StartEdit(ctx, reg.ID, StartEditRequest{
		CommitSHA:   "--default=HEAD",
		FilePath:    "alpha.go",
		Line:        1,
		Side:        "new",
		Instruction: "bad sha",
	}); err == nil {
		t.Fatalf("expected StartEdit to reject flag-like CommitSHA")
	}
	if _, err := mgr.StartFixFromQuestion(ctx, reg.ID, q.ID, FixFromQuestionRequest{
		CommitSHA:   "--default=HEAD",
		Instruction: "bad sha",
	}); err == nil {
		t.Fatalf("expected StartFixFromQuestion to reject flag-like CommitSHA")
	}
}

func TestRebasedDescendantQuestionsAndCommentsRemappedOnAmendAndRevert(t *testing.T) {
	ctx := context.Background()
	repoDir, baseSHA, c1SHA, _, c3SHA := initTestRepo(t)
	stateDir := t.TempDir()

	revMgr, err := review.NewManager(stateDir, []string{filepath.Dir(repoDir)}, nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	reg, err := revMgr.Register(ctx, repoDir, "feat/work", baseSHA)
	if err != nil {
		t.Fatal(err)
	}

	mgr, err := NewManager(Config{
		StateDir: stateDir,
		Reviews:  revMgr,
		Runner: funcRunner{fn: func(ctx context.Context, req RunRequest) (RunResult, error) {
			if req.ReadOnly {
				return RunResult{Response: "Looks fine."}, nil
			}
			updated := "package demo\n\nfunc Alpha() int {\n\treturn 42\n}\n"
			if err := os.WriteFile(filepath.Join(req.Workdir, "alpha.go"), []byte(updated), 0644); err != nil {
				return RunResult{}, err
			}
			return RunResult{Summary: "Updated Alpha()."}, nil
		}},
	})
	if err != nil {
		t.Fatal(err)
	}

	// Create a Q&A and an open comment on descendant commit c3SHA.
	q3, err := mgr.StartQuestion(ctx, reg.ID, StartQuestionRequest{
		CommitSHA: c3SHA,
		Question:  "Explain gamma commit.",
	})
	if err != nil {
		t.Fatalf("StartQuestion on c3: %v", err)
	}
	q3 = waitForQuestionTerminal(t, mgr, reg.ID, q3.ID)
	cmt3, err := revMgr.CreateComment(ctx, reg.ID, review.CreateCommentInput{
		CommitSHA: c3SHA,
		FilePath:  "gamma.go",
		Line:      1,
		Side:      "new",
		Body:      "Note on gamma",
	})
	if err != nil {
		t.Fatalf("CreateComment on c3: %v", err)
	}

	// Edit earlier commit c1SHA, rebasing c2 and c3 -> newHeadSHA.
	job, err := mgr.StartEdit(ctx, reg.ID, StartEditRequest{
		CommitSHA:       c1SHA,
		ExpectedHeadSHA: c3SHA,
		FilePath:        "alpha.go",
		Line:            4,
		Side:            "new",
		Instruction:     "Return 42",
	})
	if err != nil {
		t.Fatalf("StartEdit on c1: %v", err)
	}
	job = waitForJobTerminal(t, mgr, reg.ID, job.ID)
	if job.Status != "succeeded" || job.RebasedCommits != 2 || job.NewHeadSHA == c3SHA {
		t.Fatalf("unexpected edit job: %+v", job)
	}

	// Descendant question q3 and open comment cmt3 must now point to rebased tip job.NewHeadSHA!
	q3After, err := mgr.GetQuestion(ctx, reg.ID, q3.ID)
	if err != nil {
		t.Fatal(err)
	}
	if q3After.TargetSHA != job.NewHeadSHA {
		t.Fatalf("expected descendant q3 remapped to %s, got %s", job.NewHeadSHA, q3After.TargetSHA)
	}
	commentsAfter, err := revMgr.ListComments(ctx, reg.ID, "")
	if err != nil {
		t.Fatal(err)
	}
	var foundCmt3 review.LineComment
	for _, c := range commentsAfter {
		if c.ID == cmt3.ID {
			foundCmt3 = c
		}
	}
	if foundCmt3.CommitSHA != job.NewHeadSHA {
		t.Fatalf("expected descendant comment remapped to %s, got %s", job.NewHeadSHA, foundCmt3.CommitSHA)
	}

	// Reverting the edit must remap descendant q3 and cmt3 back to original c3SHA!
	if _, err := mgr.RevertJob(ctx, reg.ID, job.ID); err != nil {
		t.Fatalf("RevertJob: %v", err)
	}
	q3Reverted, err := mgr.GetQuestion(ctx, reg.ID, q3.ID)
	if err != nil {
		t.Fatal(err)
	}
	if q3Reverted.TargetSHA != c3SHA {
		t.Fatalf("expected descendant q3 restored to %s after revert, got %s", c3SHA, q3Reverted.TargetSHA)
	}
	commentsReverted, err := revMgr.ListComments(ctx, reg.ID, "")
	if err != nil {
		t.Fatal(err)
	}
	for _, c := range commentsReverted {
		if c.ID == cmt3.ID && c.CommitSHA != c3SHA {
			t.Fatalf("expected descendant comment restored to %s after revert, got %s", c3SHA, c.CommitSHA)
		}
	}
}

func TestStartFixFromQuestionQueuesWhileQuestionRunning(t *testing.T) {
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

	startedRun := make(chan struct{})
	releaseRun := make(chan struct{})
	var fixPrompt string
	mgr, err := NewManager(Config{
		StateDir: stateDir,
		Reviews:  revMgr,
		Runner: funcRunner{fn: func(ctx context.Context, req RunRequest) (RunResult, error) {
			if req.ReadOnly {
				close(startedRun)
				<-releaseRun
				return RunResult{Response: "Alpha returns 10 instead of 42."}, nil
			}
			fixPrompt = req.Prompt
			if err := os.WriteFile(filepath.Join(req.Workdir, "alpha.go"), []byte("package demo\n\nfunc Alpha() int {\n\treturn 42\n}\n"), 0644); err != nil {
				return RunResult{}, err
			}
			return RunResult{Summary: "Updated Alpha to return 42."}, nil
		}},
	})
	if err != nil {
		t.Fatal(err)
	}

	q, err := mgr.StartQuestion(ctx, reg.ID, StartQuestionRequest{
		CommitSHA: c1SHA,
		Question:  "Still thinking...",
	})
	if err != nil {
		t.Fatal(err)
	}
	<-startedRun

	queuedFix, err := mgr.StartFixFromQuestion(ctx, reg.ID, q.ID, FixFromQuestionRequest{
		Instruction: "Fix once answer is ready",
	})
	if err != nil {
		t.Fatalf("expected fix to queue while question runs, got %v", err)
	}
	if queuedFix.Status != "queued" || queuedFix.QueuePosition != 1 {
		t.Fatalf("expected queued fix at position 1, got status=%q pos=%d", queuedFix.Status, queuedFix.QueuePosition)
	}

	close(releaseRun)
	doneQ := waitForQuestionTerminal(t, mgr, reg.ID, q.ID)
	if doneQ.Status != "succeeded" {
		t.Fatalf("expected question succeeded, got %+v", doneQ)
	}
	doneFix := waitForJobTerminal(t, mgr, reg.ID, queuedFix.ID)
	if doneFix.Status != "succeeded" {
		t.Fatalf("expected queued fix to run and succeed after question finished, got %+v", doneFix)
	}
	if !strings.Contains(fixPrompt, "Alpha returns 10 instead of 42.") {
		t.Fatalf("expected queued fix prompt to pick up freshly completed Q&A answer, got:\n%s", fixPrompt)
	}
}
