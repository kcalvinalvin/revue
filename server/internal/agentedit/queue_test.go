package agentedit

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/kcalvinalvin/revue/server/internal/review"
)

func TestEditQueueFIFOChainingRemapEditReorderCancel(t *testing.T) {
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

	edit1Started := make(chan struct{})
	releaseEdit1 := make(chan struct{})

	var (
		runMu       sync.Mutex
		runOrder    []string
		runBackends []string
		runPrompts  []string
		runCount    int
	)

	mgr, err := NewManager(Config{
		StateDir:       stateDir,
		Reviews:        revMgr,
		DefaultBackend: "agy",
		Runner: funcRunner{fn: func(ctx context.Context, req RunRequest) (RunResult, error) {
			runMu.Lock()
			runCount++
			idx := runCount
			runBackends = append(runBackends, req.Backend)
			runPrompts = append(runPrompts, req.Prompt)
			runMu.Unlock()

			if idx == 1 {
				close(edit1Started)
				<-releaseEdit1
				updated := "package demo\n\nfunc Alpha() int {\n\treturn 42\n}\n"
				if err := os.WriteFile(filepath.Join(req.Workdir, "alpha.go"), []byte(updated), 0644); err != nil {
					return RunResult{}, err
				}
				runMu.Lock()
				runOrder = append(runOrder, "edit1")
				runMu.Unlock()
				return RunResult{Summary: "Updated Alpha to return 42."}, nil
			}
			// Second executed edit (edit3 moved ahead of edit2, and edit2 cancelled) runs on remapped c1'!
			curAlpha, err := os.ReadFile(filepath.Join(req.Workdir, "alpha.go"))
			if err != nil {
				return RunResult{}, err
			}
			if !strings.Contains(string(curAlpha), "return 42") {
				return RunResult{}, fmt.Errorf("expected queued edit on c1 to see prior edit's return 42, got:\n%s", string(curAlpha))
			}
			updated := "package demo\n\n// Alpha returns the answer.\nfunc Alpha() int {\n\treturn 42\n}\n"
			if err := os.WriteFile(filepath.Join(req.Workdir, "alpha.go"), []byte(updated), 0644); err != nil {
				return RunResult{}, err
			}
			runMu.Lock()
			runOrder = append(runOrder, "edit3")
			runMu.Unlock()
			return RunResult{Summary: "Added doc comment on Alpha."}, nil
		}},
	})
	if err != nil {
		t.Fatal(err)
	}

	// Start edit 1 on c1.
	job1, err := mgr.StartEdit(ctx, reg.ID, StartEditRequest{
		CommitSHA:       c1SHA,
		ExpectedHeadSHA: c3SHA,
		FilePath:        "alpha.go",
		Line:            4,
		Side:            "new",
		Instruction:     "Change Alpha return value to 42",
	})
	if err != nil {
		t.Fatalf("StartEdit job1: %v", err)
	}
	if job1.Status != "running" {
		t.Fatalf("expected job1 running, got %q", job1.Status)
	}
	<-edit1Started

	// Queue edit 2 on c2 while edit 1 is running.
	job2, err := mgr.StartEdit(ctx, reg.ID, StartEditRequest{
		CommitSHA:       c2SHA,
		ExpectedHeadSHA: c3SHA,
		FilePath:        "beta.go",
		Line:            4,
		Side:            "new",
		Instruction:     "Update Beta return value",
	})
	if err != nil {
		t.Fatalf("StartEdit job2: %v", err)
	}
	if job2.Status != "queued" || job2.QueuePosition != 1 {
		t.Fatalf("expected job2 queued at position 1, got status=%q pos=%d", job2.Status, job2.QueuePosition)
	}

	// Queue edit 3 on c1 behind edit 2.
	job3, err := mgr.StartEdit(ctx, reg.ID, StartEditRequest{
		CommitSHA:       c1SHA,
		ExpectedHeadSHA: c3SHA,
		FilePath:        "alpha.go",
		Line:            3,
		Side:            "new",
		Instruction:     "Initial draft instruction for Alpha",
	})
	if err != nil {
		t.Fatalf("StartEdit job3: %v", err)
	}
	if job3.Status != "queued" || job3.QueuePosition != 2 {
		t.Fatalf("expected job3 queued at position 2, got status=%q pos=%d", job3.Status, job3.QueuePosition)
	}

	// Check ActiveCountsByReview reports 1 running + 2 queued.
	counts := mgr.ActiveCountsByReview()[reg.ID]
	if counts.RunningEdits != 1 || counts.QueuedEdits != 2 {
		t.Fatalf("unexpected active/queued counts: %+v", counts)
	}

	// Deleting a queued comment must be refused, and double-batching it must return ErrCommentInUse.
	if err := revMgr.DeleteComment(ctx, reg.ID, job2.CommentIDs[0]); !errors.Is(err, review.ErrCommentRunning) {
		t.Fatalf("expected ErrCommentRunning when deleting queued comment, got %v", err)
	}
	if _, err := mgr.StartEdit(ctx, reg.ID, StartEditRequest{
		CommitSHA:  c2SHA,
		CommentIDs: job2.CommentIDs,
	}); !errors.Is(err, ErrCommentInUse) {
		t.Fatalf("expected ErrCommentInUse when double-batching queued comment, got %v", err)
	}

	// Edit queued job 3's instruction and backend before it starts.
	edited3, err := mgr.EditQueuedJob(ctx, reg.ID, job3.ID, UpdateQueuedEditRequest{
		Instruction: "Add a doc comment to Alpha()",
		Backend:     "claude",
	})
	if err != nil {
		t.Fatalf("EditQueuedJob: %v", err)
	}
	if edited3.Backend != "claude" || edited3.Comments[0].Body != "Add a doc comment to Alpha()" {
		t.Fatalf("unexpected edited job3: %+v", edited3)
	}
	// Editing a running job must fail with ErrNotQueued.
	if _, err := mgr.EditQueuedJob(ctx, reg.ID, job1.ID, UpdateQueuedEditRequest{Instruction: "too late"}); !errors.Is(err, ErrNotQueued) {
		t.Fatalf("expected ErrNotQueued editing running job, got %v", err)
	}

	// Reorder job3 ahead of job2.
	reorderedJobs, err := mgr.ReorderQueuedJobs(ctx, reg.ID, ReorderQueuedEditsRequest{
		JobID:       job3.ID,
		BeforeJobID: job2.ID,
	})
	if err != nil {
		t.Fatalf("ReorderQueuedJobs: %v", err)
	}
	posByID := make(map[string]int)
	for _, j := range reorderedJobs {
		posByID[j.ID] = j.QueuePosition
	}
	if posByID[job3.ID] != 1 || posByID[job2.ID] != 2 {
		t.Fatalf("expected job3 at pos 1 and job2 at pos 2 after reorder, got %v", posByID)
	}

	// Cancel queued job 2 without disturbing running job 1!
	cancelled2, err := mgr.CancelJob(ctx, reg.ID, job2.ID)
	if err != nil {
		t.Fatalf("CancelJob queued job2: %v", err)
	}
	if cancelled2.Status != "cancelled" {
		t.Fatalf("expected job2 cancelled immediately, got %q", cancelled2.Status)
	}
	// Reopened comment from cancelled queued job2 should now be deletable / status open.
	cmts2, _ := revMgr.GetCommentsByIDs(ctx, reg.ID, job2.CommentIDs)
	if len(cmts2) != 1 || cmts2[0].Status != "open" {
		t.Fatalf("expected cancelled queued job2 comment reopened, got %+v", cmts2)
	}

	// Release job1 -> job1 finishes, remaps c1 -> c1', then job3 automatically runs on c1'!
	close(releaseEdit1)
	done1 := waitForJobTerminal(t, mgr, reg.ID, job1.ID)
	if done1.Status != "succeeded" {
		t.Fatalf("expected job1 succeeded, got %+v", done1)
	}
	done3 := waitForJobTerminal(t, mgr, reg.ID, job3.ID)
	if done3.Status != "succeeded" {
		t.Fatalf("expected job3 succeeded, got %+v", done3)
	}
	if done3.TargetSHA != done1.NewCommitSHA {
		t.Fatalf("expected job3 to run against job1's amended commit %s, got %s", done1.NewCommitSHA, done3.TargetSHA)
	}
	if done3.OldHeadSHA != done1.NewHeadSHA {
		t.Fatalf("expected job3 OldHeadSHA to be job1's NewHeadSHA %s, got %s", done1.NewHeadSHA, done3.OldHeadSHA)
	}
	if done3.RebasedCommits != 2 {
		t.Fatalf("expected job3 to rebase 2 descendants cleanly, got %d", done3.RebasedCommits)
	}

	runMu.Lock()
	gotOrder := append([]string(nil), runOrder...)
	gotBackends := append([]string(nil), runBackends...)
	gotPrompts := append([]string(nil), runPrompts...)
	runMu.Unlock()

	if len(gotOrder) != 2 || gotOrder[0] != "edit1" || gotOrder[1] != "edit3" {
		t.Fatalf("unexpected run order: %v", gotOrder)
	}
	if gotBackends[1] != "claude" {
		t.Fatalf("expected edited backend claude on job3, got %q", gotBackends[1])
	}
	if !strings.Contains(gotPrompts[1], "Add a doc comment to Alpha()") {
		t.Fatalf("expected edited instruction in job3 prompt, got:\n%s", gotPrompts[1])
	}

	alphaNow, err := os.ReadFile(filepath.Join(repoDir, "alpha.go"))
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(alphaNow), "// Alpha returns the answer.") || !strings.Contains(string(alphaNow), "return 42") {
		t.Fatalf("expected both chained edits in alpha.go, got:\n%s", string(alphaNow))
	}
	if countsAfter := mgr.ActiveCountsByReview()[reg.ID]; countsAfter.RunningEdits != 0 || countsAfter.QueuedEdits != 0 {
		t.Fatalf("expected zero running/queued edits after queue drained, got %+v", countsAfter)
	}
}

func TestQuestionQueueMixedAskFixAskOrderingEditAndReorder(t *testing.T) {
	ctx := context.Background()
	repoDir, baseSHA, c1SHA, _, _ := initTestRepo(t)
	stateDir := t.TempDir()

	revMgr, err := review.NewManager(stateDir, []string{filepath.Dir(repoDir)}, nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	reg, err := revMgr.Register(ctx, repoDir, "feat/work", baseSHA)
	if err != nil {
		t.Fatal(err)
	}

	q1Started := make(chan struct{})
	releaseQ1 := make(chan struct{})

	var (
		mu       sync.Mutex
		events   []string
		prompts  []string
		q3SawFix bool
	)

	mgr, err := NewManager(Config{
		StateDir:       stateDir,
		Reviews:        revMgr,
		DefaultBackend: "agy",
		Runner: funcRunner{fn: func(ctx context.Context, req RunRequest) (RunResult, error) {
			mu.Lock()
			prompts = append(prompts, req.Prompt)
			mu.Unlock()

			if req.ReadOnly {
				switch {
				case strings.Contains(req.Prompt, "Follow-up question from reviewer:\nQuestion Three Post-Fix"):
					raw, _ := os.ReadFile(filepath.Join(req.Workdir, "alpha.go"))
					mu.Lock()
					q3SawFix = strings.Contains(string(raw), "return 42")
					events = append(events, "Q3")
					mu.Unlock()
					return RunResult{Response: "Answer Three: Verified Alpha now returns 42."}, nil
				case strings.Contains(req.Prompt, "Follow-up question from reviewer:\nQuestion Two Edited"):
					mu.Lock()
					events = append(events, "Q2")
					mu.Unlock()
					return RunResult{Response: "Answer Two: No callers break if Alpha returns 42."}, nil
				case strings.Contains(req.Prompt, "Reviewer question:\nQuestion One"):
					close(q1Started)
					<-releaseQ1
					mu.Lock()
					events = append(events, "Q1")
					mu.Unlock()
					return RunResult{Response: "Answer One: Alpha returns 10 instead of 42."}, nil
				default:
					return RunResult{Response: "Generic answer."}, nil
				}
			}

			// Write fix!
			if err := os.WriteFile(filepath.Join(req.Workdir, "alpha.go"), []byte("package demo\n\nfunc Alpha() int {\n\treturn 42\n}\n"), 0644); err != nil {
				return RunResult{}, err
			}
			mu.Lock()
			events = append(events, "FIX1")
			mu.Unlock()
			return RunResult{Summary: "Updated Alpha to return 42."}, nil
		}},
	})
	if err != nil {
		t.Fatal(err)
	}

	// 1. Start Q1 (blocks).
	q, err := mgr.StartQuestion(ctx, reg.ID, StartQuestionRequest{
		CommitSHA: c1SHA,
		FilePath:  "alpha.go",
		Line:      4,
		Side:      "new",
		Question:  "Question One: why 10?",
	})
	if err != nil {
		t.Fatalf("StartQuestion: %v", err)
	}
	<-q1Started

	// 2. While Q1 is running, queue FIX1 (empty instruction -> waits for Q1 answer!), then queue Q2 (Ask), then queue Q3 (Ask).
	fixJob, err := mgr.StartFixFromQuestion(ctx, reg.ID, q.ID, FixFromQuestionRequest{})
	if err != nil {
		t.Fatalf("StartFixFromQuestion while running: %v", err)
	}
	if fixJob.Status != "queued" {
		t.Fatalf("expected fixJob queued, got %q", fixJob.Status)
	}

	qAfter2, err := mgr.AskFollowUp(ctx, reg.ID, q.ID, FollowUpQuestionRequest{
		Question: "Question Two Draft",
	})
	if err != nil {
		t.Fatalf("AskFollowUp Q2: %v", err)
	}
	turn2ID := qAfter2.Turns[1].ID

	qAfter3, err := mgr.AskFollowUp(ctx, reg.ID, q.ID, FollowUpQuestionRequest{
		Question: "Question Three Post-Fix: verify the change",
	})
	if err != nil {
		t.Fatalf("AskFollowUp Q3: %v", err)
	}
	if len(qAfter3.Turns) != 3 {
		t.Fatalf("expected 3 turns, got %d", len(qAfter3.Turns))
	}

	counts := mgr.ActiveCountsByReview()[reg.ID]
	if counts.RunningQuestions != 1 || counts.QueuedQuestions != 2 || counts.QueuedEdits != 1 {
		t.Fatalf("unexpected active/queued counts: %+v", counts)
	}

	// 3. Edit queued Q2 text before it runs.
	editedQ, err := mgr.EditQueuedQuestionTurn(ctx, reg.ID, q.ID, turn2ID, UpdateQueuedTurnRequest{
		Question: "Question Two Edited: check callers",
	})
	if err != nil {
		t.Fatalf("EditQueuedQuestionTurn: %v", err)
	}
	if editedQ.Turns[1].Question != "Question Two Edited: check callers" {
		t.Fatalf("expected updated Q2 text, got %q", editedQ.Turns[1].Question)
	}

	// 4. Reorder Q2 BEFORE FIX1 so execution order becomes: Q1 -> Q2 -> FIX1 -> Q3!
	reordRes, err := mgr.ReorderQuestionQueue(ctx, reg.ID, q.ID, ReorderQuestionQueueRequest{
		ItemKind:   "turn",
		ItemID:     turn2ID,
		BeforeKind: "edit",
		BeforeID:   fixJob.ID,
	})
	if err != nil {
		t.Fatalf("ReorderQuestionQueue: %v", err)
	}
	if len(reordRes.Question.Turns) != 3 {
		t.Fatalf("unexpected turns after reorder: %+v", reordRes.Question.Turns)
	}

	// 5. Release Q1 and wait for FIX1 and the entire question thread to finish!
	close(releaseQ1)
	doneFix := waitForJobTerminal(t, mgr, reg.ID, fixJob.ID)
	if doneFix.Status != "succeeded" {
		t.Fatalf("expected FIX1 succeeded, got %+v", doneFix)
	}
	doneQ := waitForQuestionTerminal(t, mgr, reg.ID, q.ID)
	if doneQ.Status != "succeeded" {
		t.Fatalf("expected question thread succeeded, got %+v", doneQ)
	}

	mu.Lock()
	gotEvents := append([]string(nil), events...)
	gotPrompts := append([]string(nil), prompts...)
	sawFix := q3SawFix
	mu.Unlock()

	expectedOrder := []string{"Q1", "Q2", "FIX1", "Q3"}
	if strings.Join(gotEvents, ",") != strings.Join(expectedOrder, ",") {
		t.Fatalf("expected execution order %v, got %v", expectedOrder, gotEvents)
	}
	// FIX1 (index 2) must carry BOTH Q1 and Q2 answers!
	if !strings.Contains(gotPrompts[2], "Answer One: Alpha returns 10 instead of 42.") ||
		!strings.Contains(gotPrompts[2], "Answer Two: No callers break if Alpha returns 42.") {
		t.Fatalf("expected FIX1 prompt to include both Q1 and Q2 answers, got:\n%s", gotPrompts[2])
	}
	// Q3 (index 3) must run AFTER FIX1, see return 42 in its worktree, and include FIX1 in PriorFixes!
	if !sawFix {
		t.Fatalf("expected Q3 read-only worktree to be checked out at post-FIX1 commit containing return 42")
	}
	if !strings.Contains(gotPrompts[3], "Updated Alpha to return 42.") {
		t.Fatalf("expected Q3 prompt to include prior applied fix summary, got:\n%s", gotPrompts[3])
	}
}

func TestQueuedEmptyInstructionFixFailsWhenPriorQuestionFails(t *testing.T) {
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

	qStarted := make(chan struct{})
	releaseQ := make(chan struct{})
	fixCalled := false

	mgr, err := NewManager(Config{
		StateDir: stateDir,
		Reviews:  revMgr,
		Runner: funcRunner{fn: func(ctx context.Context, req RunRequest) (RunResult, error) {
			if req.ReadOnly {
				close(qStarted)
				<-releaseQ
				return RunResult{}, errors.New("backend unavailable")
			}
			fixCalled = true
			return RunResult{Summary: "should not run"}, nil
		}},
	})
	if err != nil {
		t.Fatal(err)
	}

	q, err := mgr.StartQuestion(ctx, reg.ID, StartQuestionRequest{
		CommitSHA: c1SHA,
		Question:  "Will fail",
	})
	if err != nil {
		t.Fatal(err)
	}
	<-qStarted

	fixJob, err := mgr.StartFixFromQuestion(ctx, reg.ID, q.ID, FixFromQuestionRequest{})
	if err != nil {
		t.Fatalf("StartFixFromQuestion empty instruction while running: %v", err)
	}
	if fixJob.Status != "queued" {
		t.Fatalf("expected queued, got %q", fixJob.Status)
	}

	close(releaseQ)
	_ = waitForQuestionTerminal(t, mgr, reg.ID, q.ID)
	doneFix := waitForJobTerminal(t, mgr, reg.ID, fixJob.ID)
	if doneFix.Status != "failed" || !strings.Contains(doneFix.Error, "did not produce an answer") {
		t.Fatalf("expected queued empty-instruction fix to fail cleanly when Q&A failed, got %+v", doneFix)
	}
	if fixCalled {
		t.Fatalf("expected write agent NOT to be invoked without diagnosis or explicit instruction")
	}
}

func TestQueuedEditsAndQuestionsSurviveRevuedRestart(t *testing.T) {
	ctx := context.Background()
	repoDir, baseSHA, c1SHA, c2SHA, c3SHA := initTestRepo(t)
	stateDir := t.TempDir()
	gateDir := t.TempDir()
	startedFlag := filepath.Join(gateDir, "started")
	releaseFlag := filepath.Join(gateDir, "release")

	// Fake agy script:
	// - First invocation touches startedFlag and waits for releaseFlag; then edits alpha.go (or answers Q1).
	// - Subsequent invocations complete immediately and edit beta.go (or answer Q2).
	installFakeAgy(t, fmt.Sprintf(`
prompt=""
for arg in "$@"; do
  case "$arg" in
    --print=*) prompt="${arg#--print=}" ;;
  esac
done
printf '{"event":"init"}\n'
case "$prompt" in
  *"STRICT READ-ONLY MODE"*)
    if printf '%%s' "$prompt" | grep -q "Q2 queued across restart"; then
      printf '{"event":"result","result":{"status":"SUCCESS","response":"Q2 ran after restart."}}\n'
    else
      touch %q
      while [ ! -f %q ]; do sleep 0.05; done
      printf '{"event":"result","result":{"status":"SUCCESS","response":"Q1 survived restart."}}\n'
    fi
    ;;
  *"Edit alpha"*)
    touch %q
    while [ ! -f %q ]; do sleep 0.05; done
    cat > alpha.go <<'EOF'
package demo

func Alpha() int {
	return 42
}
EOF
    printf '{"event":"result","result":{"status":"SUCCESS","response":"Updated alpha to 42."}}\n'
    ;;
  *"Edit beta"*)
    cat > beta.go <<'EOF'
package demo

func Beta() int {
	return 200
}
EOF
    printf '{"event":"result","result":{"status":"SUCCESS","response":"Updated beta to 200."}}\n'
    ;;
esac
`, startedFlag+".q", releaseFlag+".q", startedFlag+".e", releaseFlag+".e"))

	revMgr1, err := review.NewManager(stateDir, []string{filepath.Dir(repoDir)}, nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	reg, err := revMgr1.Register(ctx, repoDir, "feat/work", baseSHA)
	if err != nil {
		t.Fatal(err)
	}

	mgr1, err := NewManager(Config{
		StateDir:       stateDir,
		Reviews:        revMgr1,
		DetachedRunner: newTestDetachedRunner(t, stateDir),
		DefaultBackend: "agy",
		Timeout:        30 * time.Second,
	})
	if err != nil {
		t.Fatal(err)
	}

	// Start Edit #1 on c1 and Question Turn #1, then queue Edit #2 on c2 and Question Turn #2!
	job1, err := mgr1.StartEdit(ctx, reg.ID, StartEditRequest{
		CommitSHA:       c1SHA,
		ExpectedHeadSHA: c3SHA,
		FilePath:        "alpha.go",
		Line:            4,
		Side:            "new",
		Instruction:     "Edit alpha to 42",
	})
	if err != nil {
		t.Fatalf("StartEdit job1: %v", err)
	}
	q1, err := mgr1.StartQuestion(ctx, reg.ID, StartQuestionRequest{
		CommitSHA: c1SHA,
		Question:  "Q1 restart check",
	})
	if err != nil {
		t.Fatalf("StartQuestion q1: %v", err)
	}

	waitForFile(t, startedFlag+".e", 10*time.Second)
	waitForFile(t, startedFlag+".q", 10*time.Second)

	job2, err := mgr1.StartEdit(ctx, reg.ID, StartEditRequest{
		CommitSHA:       c2SHA,
		ExpectedHeadSHA: c3SHA,
		FilePath:        "beta.go",
		Line:            4,
		Side:            "new",
		Instruction:     "Edit beta to 200",
	})
	if err != nil {
		t.Fatalf("StartEdit job2: %v", err)
	}
	if job2.Status != "queued" {
		t.Fatalf("expected job2 queued, got %q", job2.Status)
	}
	qWithQueued, err := mgr1.AskFollowUp(ctx, reg.ID, q1.ID, FollowUpQuestionRequest{
		Question: "Q2 queued across restart",
	})
	if err != nil {
		t.Fatalf("AskFollowUp q2: %v", err)
	}
	if len(qWithQueued.Turns) != 2 || qWithQueued.Turns[1].Status != "queued" {
		t.Fatalf("expected Q2 queued, got %+v", qWithQueued.Turns)
	}

	// Gracefully shut down revued mgr1 while job1+q1 are running and job2+q2 are queued!
	shutCtx, shutCancel := context.WithTimeout(ctx, 5*time.Second)
	mgr1.Shutdown(shutCtx)
	shutCancel()

	// Boot a brand-new revued mgr2 against the same stateDir.
	revMgr2, err := review.NewManager(stateDir, []string{filepath.Dir(repoDir)}, nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	mgr2, err := NewManager(Config{
		StateDir:       stateDir,
		Reviews:        revMgr2,
		DetachedRunner: newTestDetachedRunner(t, stateDir),
		DefaultBackend: "agy",
		Timeout:        30 * time.Second,
	})
	if err != nil {
		t.Fatal(err)
	}
	defer func() {
		sc, cancel := context.WithTimeout(ctx, 5*time.Second)
		mgr2.Shutdown(sc)
		cancel()
	}()

	counts := mgr2.ActiveCountsByReview()[reg.ID]
	if counts.RunningEdits != 1 || counts.QueuedEdits != 1 || counts.RunningQuestions != 1 || counts.QueuedQuestions != 1 {
		t.Fatalf("expected 1 running + 1 queued for both edits and questions after restart, got %+v", counts)
	}

	// Release both running workers -> both should complete AND automatically drain job2 and Q2!
	if err := os.WriteFile(releaseFlag+".e", []byte("go"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(releaseFlag+".q", []byte("go"), 0600); err != nil {
		t.Fatal(err)
	}

	doneJob1 := waitForJobTerminal(t, mgr2, reg.ID, job1.ID)
	doneJob2 := waitForJobTerminal(t, mgr2, reg.ID, job2.ID)
	doneQ := waitForQuestionTerminal(t, mgr2, reg.ID, q1.ID)

	if doneJob1.Status != "succeeded" || doneJob2.Status != "succeeded" {
		t.Fatalf("expected both jobs succeeded across restart: job1=%+v job2=%+v", doneJob1, doneJob2)
	}
	if doneQ.Status != "succeeded" || len(doneQ.Turns) != 2 || doneQ.Turns[1].Answer != "Q2 ran after restart." {
		t.Fatalf("expected both Q&A turns succeeded across restart: %+v", doneQ)
	}

	alphaBytes, _ := os.ReadFile(filepath.Join(repoDir, "alpha.go"))
	betaBytes, _ := os.ReadFile(filepath.Join(repoDir, "beta.go"))
	if !strings.Contains(string(alphaBytes), "return 42") || !strings.Contains(string(betaBytes), "return 200") {
		t.Fatalf("expected both alpha=42 and beta=200 on branch after queued drain:\nalpha:\n%s\nbeta:\n%s", alphaBytes, betaBytes)
	}
}

func TestStartEditResolvesRebasedDescendantCommitAndRejectsDuplicateComment(t *testing.T) {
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

	releaseBlock := make(chan struct{})
	blockStarted := make(chan struct{})
	runner := funcRunner{
		fn: func(ctx context.Context, req RunRequest) (RunResult, error) {
			switch {
			case strings.Contains(req.Prompt, "Rewrite alpha first"):
				err := os.WriteFile(filepath.Join(req.Workdir, "alpha.go"), []byte("package demo\n\nfunc Alpha() int {\n\treturn 11\n}\n"), 0644)
				return RunResult{Summary: "alpha=11"}, err
			case strings.Contains(req.Prompt, "Rewrite beta via pre-rebase SHA"):
				err := os.WriteFile(filepath.Join(req.Workdir, "beta.go"), []byte("package demo\n\nfunc Beta() int {\n\treturn 22\n}\n"), 0644)
				return RunResult{Summary: "beta=22"}, err
			case strings.Contains(req.Prompt, "Hold edit lane"):
				close(blockStarted)
				<-releaseBlock
				err := os.WriteFile(filepath.Join(req.Workdir, "alpha.go"), []byte("package demo\n\nfunc Alpha() int {\n\treturn 33\n}\n"), 0644)
				return RunResult{Summary: "alpha=33"}, err
			default:
				err := os.WriteFile(filepath.Join(req.Workdir, "gamma.go"), []byte("package demo\n\nfunc Gamma() int {\n\treturn 44\n}\n"), 0644)
				return RunResult{Summary: "gamma=44"}, err
			}
		},
	}

	mgr, err := NewManager(Config{
		StateDir:       stateDir,
		Reviews:        revMgr,
		Runner:         runner,
		DefaultBackend: "agy",
		Timeout:        30 * time.Second,
	})
	if err != nil {
		t.Fatal(err)
	}

	// 1. Edit c1 (which rebases descendant c2 -> c2' and moves HEAD c3 -> c3').
	job1, err := mgr.StartEdit(ctx, reg.ID, StartEditRequest{
		CommitSHA:       c1SHA,
		ExpectedHeadSHA: c3SHA,
		FilePath:        "alpha.go",
		Line:            4,
		Side:            "new",
		Instruction:     "Rewrite alpha first",
	})
	if err != nil {
		t.Fatalf("StartEdit job1: %v", err)
	}
	done1 := waitForJobTerminal(t, mgr, reg.ID, job1.ID)
	if done1.Status != "succeeded" {
		t.Fatalf("expected job1 succeeded, got %+v", done1)
	}

	// 2. Simulate an unrefreshed client submitting an inline edit against pre-rebase descendant c2SHA
	// with pre-edit ExpectedHeadSHA c3SHA — must resolve c2 -> c2' via CommitKey and succeed!
	job2, err := mgr.StartEdit(ctx, reg.ID, StartEditRequest{
		CommitSHA:       c2SHA,
		ExpectedHeadSHA: c3SHA,
		FilePath:        "beta.go",
		Line:            4,
		Side:            "new",
		Instruction:     "Rewrite beta via pre-rebase SHA",
	})
	if err != nil {
		t.Fatalf("expected rebased descendant inline edit to succeed, got err: %v", err)
	}
	done2 := waitForJobTerminal(t, mgr, reg.ID, job2.ID)
	if done2.Status != "succeeded" {
		t.Fatalf("expected job2 succeeded, got %+v", done2)
	}
	betaBytes, _ := os.ReadFile(filepath.Join(repoDir, "beta.go"))
	if !strings.Contains(string(betaBytes), "return 22") {
		t.Fatalf("expected beta=22 on branch, got:\n%s", betaBytes)
	}

	// 3. Verify duplicate CommentIDs cannot be enqueued twice (returns ErrCommentInUse).
	freshHeadOut, err := gitRun(ctx, repoDir, nil, "rev-parse", "HEAD")
	if err != nil {
		t.Fatalf("rev-parse HEAD: %v", err)
	}
	freshHead := strings.TrimSpace(freshHeadOut)
	cmt, err := revMgr.CreateComment(ctx, reg.ID, review.CreateCommentInput{
		CommitSHA: freshHead,
		FilePath:  "gamma.go",
		Line:      4,
		Side:      "new",
		Body:      "Saved gamma note",
	})
	if err != nil {
		t.Fatalf("CreateComment: %v", err)
	}

	blocker, err := mgr.StartEdit(ctx, reg.ID, StartEditRequest{
		CommitSHA:       freshHead,
		ExpectedHeadSHA: freshHead,
		FilePath:        "alpha.go",
		Line:            4,
		Side:            "new",
		Instruction:     "Hold edit lane",
	})
	if err != nil {
		t.Fatalf("StartEdit blocker: %v", err)
	}
	<-blockStarted

	queuedCmtJob, err := mgr.StartEdit(ctx, reg.ID, StartEditRequest{
		CommitSHA:       freshHead,
		ExpectedHeadSHA: freshHead,
		CommentIDs:      []string{cmt.ID},
	})
	if err != nil || queuedCmtJob.Status != "queued" {
		t.Fatalf("expected first comment edit queued, got job=%+v err=%v", queuedCmtJob, err)
	}
	if _, dupErr := mgr.StartEdit(ctx, reg.ID, StartEditRequest{
		CommitSHA:       freshHead,
		ExpectedHeadSHA: freshHead,
		CommentIDs:      []string{cmt.ID},
	}); !errors.Is(dupErr, ErrCommentInUse) {
		t.Fatalf("expected ErrCommentInUse for duplicate comment enqueue, got %v", dupErr)
	}

	close(releaseBlock)
	_ = waitForJobTerminal(t, mgr, reg.ID, blocker.ID)
	doneCmt := waitForJobTerminal(t, mgr, reg.ID, queuedCmtJob.ID)
	if doneCmt.Status != "succeeded" {
		t.Fatalf("expected queued comment edit to succeed, got %+v", doneCmt)
	}
}

func TestReorderQueuedJobsRejectsCrossReviewBeforeIDAndWakesAfterDirectEdit(t *testing.T) {
	ctx := context.Background()
	repoDir, baseSHA, c1SHA, _, c3SHA := initTestRepo(t)
	stateDir := t.TempDir()

	// Create a second branch in the same repo so two reviews share repoKey.
	if _, err := gitRun(ctx, repoDir, nil, "branch", "feat/other", c3SHA); err != nil {
		t.Fatalf("git branch feat/other: %v", err)
	}

	revMgr, err := review.NewManager(stateDir, []string{filepath.Dir(repoDir)}, nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	regA, err := revMgr.Register(ctx, repoDir, "feat/work", baseSHA)
	if err != nil {
		t.Fatal(err)
	}
	regB, err := revMgr.Register(ctx, repoDir, "feat/other", baseSHA)
	if err != nil {
		t.Fatal(err)
	}

	releaseFirst := make(chan struct{})
	firstStarted := make(chan struct{})
	runner := funcRunner{
		fn: func(ctx context.Context, req RunRequest) (RunResult, error) {
			if strings.Contains(req.Prompt, "Block A1") {
				close(firstStarted)
				<-releaseFirst
			}
			targetFile := "alpha.go"
			content := "package demo\n\nfunc Alpha() int {\n\treturn 77\n}\n"
			if strings.Contains(req.Prompt, "Queue A2") {
				targetFile = "beta.go"
				content = "package demo\n\nfunc Beta() int {\n\treturn 88\n}\n"
			} else if strings.Contains(req.Prompt, "Queue B1") {
				targetFile = "gamma.go"
				content = "package demo\n\nfunc Gamma() int {\n\treturn 99\n}\n"
			}
			err := os.WriteFile(filepath.Join(req.Workdir, targetFile), []byte(content), 0644)
			return RunResult{Summary: "ok"}, err
		},
	}

	mgr, err := NewManager(Config{
		StateDir:       stateDir,
		Reviews:        revMgr,
		Runner:         runner,
		DefaultBackend: "agy",
		Timeout:        30 * time.Second,
	})
	if err != nil {
		t.Fatal(err)
	}

	jobA1, err := mgr.StartEdit(ctx, regA.ID, StartEditRequest{
		CommitSHA:       c1SHA,
		ExpectedHeadSHA: c3SHA,
		FilePath:        "alpha.go",
		Line:            4,
		Side:            "new",
		Instruction:     "Block A1",
	})
	if err != nil {
		t.Fatalf("StartEdit jobA1: %v", err)
	}
	<-firstStarted

	jobA2, err := mgr.StartEdit(ctx, regA.ID, StartEditRequest{
		CommitSHA:       c3SHA,
		ExpectedHeadSHA: c3SHA,
		FilePath:        "beta.go",
		Line:            4,
		Side:            "new",
		Instruction:     "Queue A2",
	})
	if err != nil || jobA2.Status != "queued" {
		t.Fatalf("StartEdit jobA2: %+v err=%v", jobA2, err)
	}
	jobB1, err := mgr.StartEdit(ctx, regB.ID, StartEditRequest{
		CommitSHA:       c3SHA,
		ExpectedHeadSHA: c3SHA,
		FilePath:        "gamma.go",
		Line:            4,
		Side:            "new",
		Instruction:     "Queue B1",
	})
	if err != nil || jobB1.Status != "queued" {
		t.Fatalf("StartEdit jobB1: %+v err=%v", jobB1, err)
	}

	// Cross-review beforeJobId MUST fail with ErrNotQueued.
	if _, err := mgr.ReorderQueuedJobs(ctx, regA.ID, ReorderQueuedEditsRequest{
		JobID:       jobA2.ID,
		BeforeJobID: jobB1.ID,
	}); !errors.Is(err, ErrNotQueued) {
		t.Fatalf("expected ErrNotQueued for cross-review beforeJobId, got %v", err)
	}

	close(releaseFirst)
	_ = waitForJobTerminal(t, mgr, regA.ID, jobA1.ID)
	doneA2 := waitForJobTerminal(t, mgr, regA.ID, jobA2.ID)
	doneB1 := waitForJobTerminal(t, mgr, regB.ID, jobB1.ID)
	if doneA2.Status != "succeeded" || doneB1.Status != "succeeded" {
		t.Fatalf("expected both queued jobs across reviews to drain cleanly: A2=%+v B1=%+v", doneA2, doneB1)
	}

	// 2. Verify EditCommitMessage remaps a queued edit (blocked behind a Q&A turn) cleanly.
	qGate := make(chan struct{})
	qStarted := make(chan struct{})
	mgr2, err := NewManager(Config{
		StateDir:       t.TempDir(),
		Reviews:        revMgr,
		DefaultBackend: "agy",
		Timeout:        30 * time.Second,
		Runner: funcRunner{fn: func(ctx context.Context, req RunRequest) (RunResult, error) {
			if req.ReadOnly {
				close(qStarted)
				<-qGate
				return RunResult{Response: "Q done"}, nil
			}
			err := os.WriteFile(filepath.Join(req.Workdir, "gamma.go"), []byte("package demo\n\nfunc Gamma() int {\n\treturn 123\n}\n"), 0644)
			return RunResult{Summary: "gamma=123"}, err
		}},
	})
	if err != nil {
		t.Fatal(err)
	}
	headNow, _ := gitRun(ctx, repoDir, nil, "rev-parse", "refs/heads/feat/work")
	headNow = strings.TrimSpace(headNow)
	q, err := mgr2.StartQuestion(ctx, regA.ID, StartQuestionRequest{
		CommitSHA: headNow,
		Question:  "Hold thread for direct msg edit",
	})
	if err != nil {
		t.Fatalf("StartQuestion: %v", err)
	}
	<-qStarted

	queuedFix, err := mgr2.StartFixFromQuestion(ctx, regA.ID, q.ID, FixFromQuestionRequest{
		ExpectedHeadSHA: headNow,
		Instruction:     "Update gamma after Q",
	})
	if err != nil || queuedFix.Status != "queued" {
		t.Fatalf("expected queued fix behind Q, got job=%+v err=%v", queuedFix, err)
	}

	// Perform direct EditCommitMessage while queuedFix is waiting on Q -> must succeed and remap queuedFix!
	msgJob, err := mgr2.EditCommitMessage(ctx, regA.ID, EditCommitMessageRequest{
		CommitSHA:       headNow,
		ExpectedHeadSHA: headNow,
		Message:         "updated commit message subject\n\nwith body",
	})
	if err != nil || msgJob.Status != "succeeded" {
		t.Fatalf("EditCommitMessage: %+v err=%v", msgJob, err)
	}
	close(qGate)
	_ = waitForQuestionTerminal(t, mgr2, regA.ID, q.ID)
	doneQueuedFix := waitForJobTerminal(t, mgr2, regA.ID, queuedFix.ID)
	if doneQueuedFix.Status != "succeeded" {
		t.Fatalf("expected queued fix to succeed after EditCommitMessage remapped its target, got %+v", doneQueuedFix)
	}
}
