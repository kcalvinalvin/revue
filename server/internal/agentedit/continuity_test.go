package agentedit

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/kcalvinalvin/revue/server/internal/review"
)

// TestDetachedWorkerHelper acts as the `revued -run-worker <runDir>` subprocess during go test,
// letting continuity tests exercise the real OS process detachment, signal handling, and reattach paths.
func TestDetachedWorkerHelper(t *testing.T) {
	if os.Getenv("REVUE_TEST_DETACHED_WORKER") != "1" {
		return
	}
	var runDir string
	for i := 0; i < len(os.Args)-1; i++ {
		if os.Args[i] == "--revue-worker-dir" {
			runDir = os.Args[i+1]
			break
		}
	}
	if runDir == "" {
		fmt.Fprintln(os.Stderr, "missing --revue-worker-dir argument")
		os.Exit(2)
	}
	if err := RunWorker(runDir); err != nil {
		fmt.Fprintf(os.Stderr, "RunWorker failed: %v\n", err)
		os.Exit(1)
	}
	os.Exit(0)
}

func newTestDetachedRunner(t *testing.T, stateDir string) *DetachedRunner {
	t.Helper()
	t.Setenv("REVUE_TEST_DETACHED_WORKER", "1")
	exe, err := os.Executable()
	if err != nil {
		t.Fatalf("os.Executable: %v", err)
	}
	useSystemd := false
	return &DetachedRunner{
		StateDir:         stateDir,
		WorkerExecutable: exe,
		WorkerArgsPrefix: []string{"-test.run=^TestDetachedWorkerHelper$", "--", "--revue-worker-dir"},
		UseSystemdRun:    &useSystemd,
	}
}

func installFakeAgy(t *testing.T, scriptBody string) {
	t.Helper()
	binDir := t.TempDir()
	scriptPath := filepath.Join(binDir, "agy")
	content := "#!/bin/sh\nset -eu\n" + scriptBody + "\n"
	if err := os.WriteFile(scriptPath, []byte(content), 0755); err != nil {
		t.Fatalf("write fake agy: %v", err)
	}
	t.Setenv("PATH", binDir+string(os.PathListSeparator)+os.Getenv("PATH"))
}

func waitForFile(t *testing.T, path string, timeout time.Duration) {
	t.Helper()
	deadline := time.Now().Add(timeout)
	for time.Now().Before(deadline) {
		if fileExists(path) {
			return
		}
		time.Sleep(25 * time.Millisecond)
	}
	t.Fatalf("timed out waiting for file %s", path)
}

func TestDetachedQuestionSurvivesRevuedRestart(t *testing.T) {
	ctx := context.Background()
	repoDir, baseSHA, c1SHA, _, _ := initTestRepo(t)
	stateDir := t.TempDir()
	gateDir := t.TempDir()
	startedFlag := filepath.Join(gateDir, "started")
	releaseFlag := filepath.Join(gateDir, "release")

	installFakeAgy(t, fmt.Sprintf(`
printf '{"event":"init"}\n'
printf '{"event":"step_update","step_update":{"step_index":0,"step_type":"tool"}}\n'
touch %q
while [ ! -f %q ]; do
  sleep 0.05
done
printf '{"event":"step_update","step_update":{"step_index":1,"step_type":"agent_response","text_delta":"Checked alpha.go. "}}\n'
printf '{"event":"result","result":{"status":"SUCCESS","response":"Checked alpha.go. Yes, this logic is sound."}}\n'
`, startedFlag, releaseFlag))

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

	started, err := mgr1.StartQuestion(ctx, reg.ID, StartQuestionRequest{
		CommitSHA: c1SHA,
		FilePath:  "alpha.go",
		Line:      4,
		Side:      "new",
		Question:  "Can you sanity check if this is correct?",
	})
	if err != nil {
		t.Fatalf("StartQuestion: %v", err)
	}

	waitForFile(t, startedFlag, 10*time.Second)

	// Wait briefly until mgr1 records live progress from stdout.log.
	deadline := time.Now().Add(5 * time.Second)
	for time.Now().Before(deadline) {
		cur, _ := mgr1.GetQuestion(ctx, reg.ID, started.ID)
		if cur.Turns[0].RunID != "" && len(cur.Progress) >= 3 {
			break
		}
		time.Sleep(30 * time.Millisecond)
	}
	if counts := mgr1.ActiveCountsByReview(); counts[reg.ID].RunningQuestions != 1 {
		t.Fatalf("expected 1 active question before restart, got %+v", counts)
	}

	// Simulate revued shutting down cleanly while agy is STILL running!
	shutdownCtx, shutdownCancel := context.WithTimeout(ctx, 5*time.Second)
	mgr1.Shutdown(shutdownCtx)
	shutdownCancel()

	// Spin up a brand-new Manager pointing at the same stateDir (simulating revued starting back up).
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

	// Immediately after restart, question must STILL be running (never failed with "interrupted by revued restart")!
	afterRestart, err := mgr2.GetQuestion(ctx, reg.ID, started.ID)
	if err != nil {
		t.Fatalf("GetQuestion after restart: %v", err)
	}
	if afterRestart.Status != "running" {
		t.Fatalf("expected question to stay running across restart, got status=%q err=%q", afterRestart.Status, afterRestart.Error)
	}
	if counts := mgr2.ActiveCountsByReview(); counts[reg.ID].RunningQuestions != 1 {
		t.Fatalf("expected 1 active question immediately after restart, got %+v", counts)
	}

	// Release the detached agent so it finishes after revued came back up.
	if err := os.WriteFile(releaseFlag, []byte("go"), 0600); err != nil {
		t.Fatal(err)
	}

	done := waitForQuestionTerminal(t, mgr2, reg.ID, started.ID)
	if done.Status != "succeeded" {
		t.Fatalf("expected succeeded after restart reattach, got status=%q err=%q progress=%v", done.Status, done.Error, done.Progress)
	}
	if done.Answer != "Checked alpha.go. Yes, this logic is sound." {
		t.Fatalf("unexpected answer after restart reattach: %q", done.Answer)
	}
	if done.Turns[0].RunID != "" {
		if fileExists(filepath.Join(stateDir, "agent-runs", done.Turns[0].RunID)) {
			t.Fatalf("expected agent-runs dir to be cleaned up after completion")
		}
	}
	if fileExists(filepath.Join(stateDir, "question-worktrees", done.Turns[0].ID)) {
		t.Fatalf("expected question worktree to be cleaned up after completion")
	}
}

func TestDetachedQuestionFinishesWhileRevuedIsDown(t *testing.T) {
	ctx := context.Background()
	repoDir, baseSHA, c1SHA, _, _ := initTestRepo(t)
	stateDir := t.TempDir()
	gateDir := t.TempDir()
	startedFlag := filepath.Join(gateDir, "started")
	releaseFlag := filepath.Join(gateDir, "release")

	installFakeAgy(t, fmt.Sprintf(`
printf '{"event":"init"}\n'
touch %q
while [ ! -f %q ]; do
  sleep 0.05
done
printf '{"event":"result","result":{"status":"SUCCESS","response":"Finished while revued was offline!"}}\n'
`, startedFlag, releaseFlag))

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

	started, err := mgr1.StartQuestion(ctx, reg.ID, StartQuestionRequest{
		CommitSHA: c1SHA,
		Question:  "Summarize commit 1.",
	})
	if err != nil {
		t.Fatal(err)
	}
	waitForFile(t, startedFlag, 10*time.Second)

	cur, err := mgr1.GetQuestion(ctx, reg.ID, started.ID)
	if err != nil || cur.Turns[0].RunID == "" {
		t.Fatalf("expected RunID persisted, got %+v err=%v", cur, err)
	}
	runID := cur.Turns[0].RunID

	// Shut down mgr1 completely.
	shutdownCtx, shutdownCancel := context.WithTimeout(ctx, 5*time.Second)
	mgr1.Shutdown(shutdownCtx)
	shutdownCancel()

	// Let the detached agent finish completely WHILE NO revued IS RUNNING!
	if err := os.WriteFile(releaseFlag, []byte("go"), 0600); err != nil {
		t.Fatal(err)
	}
	waitForFile(t, filepath.Join(stateDir, "agent-runs", runID, "result.json"), 10*time.Second)

	// Start mgr2 and verify it immediately finalizes the already-completed run!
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

	done := waitForQuestionTerminal(t, mgr2, reg.ID, started.ID)
	if done.Status != "succeeded" {
		t.Fatalf("expected succeeded after offline completion, got %+v", done)
	}
	if done.Answer != "Finished while revued was offline!" {
		t.Fatalf("unexpected answer: %q", done.Answer)
	}
}

func TestDetachedEditJobSurvivesRevuedRestartAndRebases(t *testing.T) {
	ctx := context.Background()
	repoDir, baseSHA, c1SHA, _, c3SHA := initTestRepo(t)
	stateDir := t.TempDir()
	gateDir := t.TempDir()
	startedFlag := filepath.Join(gateDir, "started")
	releaseFlag := filepath.Join(gateDir, "release")

	installFakeAgy(t, fmt.Sprintf(`
printf '{"event":"init"}\n'
touch %q
while [ ! -f %q ]; do
  sleep 0.05
done
cat > alpha.go <<'EOF'
package sample

func Alpha() int {
	return 42
}
EOF
printf '{"event":"result","result":{"status":"SUCCESS","response":"Updated Alpha to return 42."}}\n'
`, startedFlag, releaseFlag))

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

	started, err := mgr1.StartEdit(ctx, reg.ID, StartEditRequest{
		CommitSHA:       c1SHA,
		ExpectedHeadSHA: c3SHA,
		FilePath:        "alpha.go",
		Line:            4,
		NewLine:         4,
		Side:            "new",
		Instruction:     "Change Alpha() to return 42",
	})
	if err != nil {
		t.Fatalf("StartEdit: %v", err)
	}
	waitForFile(t, startedFlag, 10*time.Second)

	// Shut down mgr1 while edit agent is running.
	shutdownCtx, shutdownCancel := context.WithTimeout(ctx, 5*time.Second)
	mgr1.Shutdown(shutdownCtx)
	shutdownCancel()

	// Start mgr2 and confirm edit lock is re-acquired and job is still running.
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

	if counts := mgr2.ActiveCountsByReview(); counts[reg.ID].RunningEdits != 1 {
		t.Fatalf("expected 1 active edit after restart, got %+v", counts)
	}
	if _, err := mgr2.EditCommitMessage(ctx, reg.ID, EditCommitMessageRequest{
		CommitSHA: c1SHA,
		Message:   "direct edit while running",
	}); !errors.Is(err, ErrEditInProgress) {
		t.Fatalf("expected ErrEditInProgress for direct commit message edit while reattached edit runs, got %v", err)
	}
	queuedAfterRestart, err := mgr2.StartEdit(ctx, reg.ID, StartEditRequest{
		CommitSHA:   c1SHA,
		FilePath:    "alpha.go",
		Line:        4,
		Side:        "new",
		Instruction: "queued edit while reattached edit runs",
	})
	if err != nil {
		t.Fatalf("expected second edit to queue cleanly while reattached edit runs, got %v", err)
	}
	if queuedAfterRestart.Status != "queued" || queuedAfterRestart.QueuePosition != 1 {
		t.Fatalf("expected queued job at position 1, got status=%q pos=%d", queuedAfterRestart.Status, queuedAfterRestart.QueuePosition)
	}
	// Cancel the queued edit so this test validates only the original reattached job's commit rewrite.
	if cancelledQ, err := mgr2.CancelJob(ctx, reg.ID, queuedAfterRestart.ID); err != nil || cancelledQ.Status != "cancelled" {
		t.Fatalf("CancelJob queued: err=%v job=%+v", err, cancelledQ)
	}

	// Let the detached agent finish editing alpha.go.
	if err := os.WriteFile(releaseFlag, []byte("go"), 0600); err != nil {
		t.Fatal(err)
	}

	done := waitForJobTerminal(t, mgr2, reg.ID, started.ID)
	if done.Status != "succeeded" {
		t.Fatalf("expected succeeded after restart reattach, got status=%q err=%q progress=%v", done.Status, done.Error, done.Progress)
	}
	if done.RebasedCommits != 2 {
		t.Fatalf("expected 2 rebased descendants, got %d", done.RebasedCommits)
	}
	if !done.Revertible {
		t.Fatalf("expected reattached succeeded job to be revertible")
	}
	alphaContent, err := os.ReadFile(filepath.Join(repoDir, "alpha.go"))
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(alphaContent), "return 42") {
		t.Fatalf("expected alpha.go updated on branch, got:\n%s", string(alphaContent))
	}
}

func TestDetachedEditJobFinishesWhileRevuedIsDown(t *testing.T) {
	ctx := context.Background()
	repoDir, baseSHA, c1SHA, _, c3SHA := initTestRepo(t)
	stateDir := t.TempDir()
	gateDir := t.TempDir()
	startedFlag := filepath.Join(gateDir, "started")
	releaseFlag := filepath.Join(gateDir, "release")

	installFakeAgy(t, fmt.Sprintf(`
printf '{"event":"init"}\n'
touch %q
while [ ! -f %q ]; do
  sleep 0.05
done
cat > alpha.go <<'EOF'
package sample

func Alpha() int {
	return 99
}
EOF
printf '{"event":"result","result":{"status":"SUCCESS","response":"Updated Alpha to 99 while offline."}}\n'
`, startedFlag, releaseFlag))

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

	started, err := mgr1.StartEdit(ctx, reg.ID, StartEditRequest{
		CommitSHA:       c1SHA,
		ExpectedHeadSHA: c3SHA,
		FilePath:        "alpha.go",
		Line:            4,
		Side:            "new",
		Instruction:     "Change Alpha() to 99",
	})
	if err != nil {
		t.Fatal(err)
	}
	waitForFile(t, startedFlag, 10*time.Second)

	cur, err := mgr1.GetJob(ctx, reg.ID, started.ID)
	if err != nil || cur.RunID == "" {
		t.Fatalf("expected RunID persisted on edit job, got %+v err=%v", cur, err)
	}

	// Shut down mgr1 BEFORE agent finishes.
	shutdownCtx, shutdownCancel := context.WithTimeout(ctx, 5*time.Second)
	mgr1.Shutdown(shutdownCtx)
	shutdownCancel()

	// Release agent while revued is offline and wait for worker result.json.
	if err := os.WriteFile(releaseFlag, []byte("go"), 0600); err != nil {
		t.Fatal(err)
	}
	waitForFile(t, filepath.Join(stateDir, "agent-runs", cur.RunID, "result.json"), 10*time.Second)

	// Start mgr2 — it must apply the completed edit, rebase descendants, and succeed!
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

	done := waitForJobTerminal(t, mgr2, reg.ID, started.ID)
	if done.Status != "succeeded" || done.RebasedCommits != 2 {
		t.Fatalf("expected succeeded with 2 rebased commits, got %+v", done)
	}
	alphaContent, err := os.ReadFile(filepath.Join(repoDir, "alpha.go"))
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(alphaContent), "return 99") {
		t.Fatalf("expected alpha.go updated to 99, got:\n%s", string(alphaContent))
	}
}

func TestDetachedCancelAfterRevuedRestart(t *testing.T) {
	ctx := context.Background()
	repoDir, baseSHA, c1SHA, _, _ := initTestRepo(t)
	stateDir := t.TempDir()
	gateDir := t.TempDir()
	startedFlag := filepath.Join(gateDir, "started")

	installFakeAgy(t, fmt.Sprintf(`
printf '{"event":"init"}\n'
touch %q
sleep 60
`, startedFlag))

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

	started, err := mgr1.StartQuestion(ctx, reg.ID, StartQuestionRequest{
		CommitSHA: c1SHA,
		Question:  "Long running question to cancel after restart",
	})
	if err != nil {
		t.Fatal(err)
	}
	waitForFile(t, startedFlag, 10*time.Second)

	shutdownCtx, shutdownCancel := context.WithTimeout(ctx, 5*time.Second)
	mgr1.Shutdown(shutdownCtx)
	shutdownCancel()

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

	if _, err := mgr2.CancelQuestion(ctx, reg.ID, started.ID); err != nil {
		t.Fatalf("CancelQuestion after restart: %v", err)
	}
	done := waitForQuestionTerminal(t, mgr2, reg.ID, started.ID)
	if done.Status != "cancelled" {
		t.Fatalf("expected cancelled after restart cancel, got status=%q err=%q", done.Status, done.Error)
	}
}

func TestDetachedQuestionResumesIfInterruptedBeforeWorkerLaunch(t *testing.T) {
	ctx := context.Background()
	repoDir, baseSHA, c1SHA, _, _ := initTestRepo(t)
	stateDir := t.TempDir()

	installFakeAgy(t, `
printf '{"event":"init"}\n'
printf '{"event":"result","result":{"status":"SUCCESS","response":"Auto-resumed cleanly from preparing state."}}\n'
`)

	revMgr, err := review.NewManager(stateDir, []string{filepath.Dir(repoDir)}, nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	reg, err := revMgr.Register(ctx, repoDir, "feat/work", baseSHA)
	if err != nil {
		t.Fatal(err)
	}

	// Simulate a crash right after saving Question in "preparing" state (before RunID was assigned).
	seedMgr := &Manager{stateDir: stateDir, reviews: revMgr}
	now := time.Now().UTC().Format(time.RFC3339)
	q := Question{
		ID:             "ask_preworker01",
		ReviewID:       reg.ID,
		RepoPath:       filepath.Clean(repoDir),
		Branch:         reg.Branch,
		Backend:        "agy",
		TargetSHA:      c1SHA,
		TargetShortSHA: shortSHA(c1SHA),
		TargetSubject:  "feat: compute alpha value",
		Side:           QuestionSideCommit,
		Question:       "Resume me automatically",
		Turns: []QuestionTurn{
			{
				ID:        "turn_preworker01",
				Question:  "Resume me automatically",
				Backend:   "agy",
				Status:    "running",
				Stage:     "preparing",
				CreatedAt: now,
			},
		},
		Status:    "running",
		Stage:     "preparing",
		CreatedAt: now,
		UpdatedAt: now,
	}
	if err := seedMgr.saveQuestion(filepath.Clean(repoDir), q); err != nil {
		t.Fatal(err)
	}

	mgr, err := NewManager(Config{
		StateDir:       stateDir,
		Reviews:        revMgr,
		DetachedRunner: newTestDetachedRunner(t, stateDir),
		DefaultBackend: "agy",
		Timeout:        30 * time.Second,
	})
	if err != nil {
		t.Fatal(err)
	}
	defer func() {
		sc, cancel := context.WithTimeout(ctx, 5*time.Second)
		mgr.Shutdown(sc)
		cancel()
	}()

	done := waitForQuestionTerminal(t, mgr, reg.ID, q.ID)
	if done.Status != "succeeded" {
		t.Fatalf("expected auto-resumed question to succeed, got %+v", done)
	}
	if done.Answer != "Auto-resumed cleanly from preparing state." {
		t.Fatalf("unexpected auto-resumed answer: %q", done.Answer)
	}
}

func TestDetachedDeadWorkerSalvageAndCleanFailure(t *testing.T) {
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

	seedMgr := &Manager{stateDir: stateDir, reviews: revMgr}
	now := time.Now().UTC().Format(time.RFC3339)

	// Case 1: Worker vanished after agy wrote a complete SUCCESS result line, before result.json.
	salvageRunDir := filepath.Join(stateDir, "agent-runs", "run_salvage01")
	if err := os.MkdirAll(salvageRunDir, 0700); err != nil {
		t.Fatal(err)
	}
	salvageSpec := WorkerSpec{
		RunID:      "run_salvage01",
		Kind:       "question",
		Backend:    "agy",
		Workdir:    filepath.Join(stateDir, "question-worktrees", "turn_salvage01"),
		ReadOnly:   true,
		PromptPath: filepath.Join(salvageRunDir, "prompt.txt"),
		StdoutPath: filepath.Join(salvageRunDir, "stdout.log"),
		StderrPath: filepath.Join(salvageRunDir, "stderr.log"),
		StatePath:  filepath.Join(salvageRunDir, "state.json"),
		ResultPath: filepath.Join(salvageRunDir, "result.json"),
		CreatedAt:  now,
	}
	if err := writeJSONAtomic(filepath.Join(salvageRunDir, "spec.json"), salvageSpec); err != nil {
		t.Fatal(err)
	}
	if err := writeJSONAtomic(salvageSpec.StatePath, WorkerState{
		WorkerPID:       99999999,
		WorkerStartTime: "1",
		StartedAt:       now,
	}); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(salvageSpec.StdoutPath, []byte(`{"event":"init"}`+"\n"+`{"event":"result","result":{"status":"SUCCESS","response":"Salvaged complete answer!"}}`+"\n"), 0600); err != nil {
		t.Fatal(err)
	}

	// Case 2: Worker vanished mid-flight with no result event (e.g. OOM / host reboot).
	deadRunDir := filepath.Join(stateDir, "agent-runs", "run_dead02")
	if err := os.MkdirAll(deadRunDir, 0700); err != nil {
		t.Fatal(err)
	}
	deadSpec := WorkerSpec{
		RunID:      "run_dead02",
		Kind:       "question",
		Backend:    "agy",
		Workdir:    filepath.Join(stateDir, "question-worktrees", "turn_dead02"),
		ReadOnly:   true,
		PromptPath: filepath.Join(deadRunDir, "prompt.txt"),
		StdoutPath: filepath.Join(deadRunDir, "stdout.log"),
		StderrPath: filepath.Join(deadRunDir, "stderr.log"),
		StatePath:  filepath.Join(deadRunDir, "state.json"),
		ResultPath: filepath.Join(deadRunDir, "result.json"),
		CreatedAt:  now,
	}
	if err := writeJSONAtomic(filepath.Join(deadRunDir, "spec.json"), deadSpec); err != nil {
		t.Fatal(err)
	}
	if err := writeJSONAtomic(deadSpec.StatePath, WorkerState{
		WorkerPID:       99999998,
		WorkerStartTime: "1",
		StartedAt:       now,
	}); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(deadSpec.StdoutPath, []byte(`{"event":"init"}`+"\n"), 0600); err != nil {
		t.Fatal(err)
	}

	for _, tc := range []struct {
		qID, turnID, runID string
	}{
		{"ask_salvage01", "turn_salvage01", "run_salvage01"},
		{"ask_dead02", "turn_dead02", "run_dead02"},
	} {
		q := Question{
			ID:             tc.qID,
			ReviewID:       reg.ID,
			RepoPath:       filepath.Clean(repoDir),
			Branch:         reg.Branch,
			Backend:        "agy",
			TargetSHA:      c1SHA,
			TargetShortSHA: shortSHA(c1SHA),
			TargetSubject:  "feat: compute alpha value",
			Side:           QuestionSideCommit,
			Question:       "Check worker death recovery",
			Turns: []QuestionTurn{
				{
					ID:        tc.turnID,
					Question:  "Check worker death recovery",
					Backend:   "agy",
					Status:    "running",
					Stage:     "agent",
					RunID:     tc.runID,
					CreatedAt: now,
				},
			},
			Status:    "running",
			Stage:     "agent",
			CreatedAt: now,
			UpdatedAt: now,
		}
		if err := seedMgr.saveQuestion(filepath.Clean(repoDir), q); err != nil {
			t.Fatal(err)
		}
	}

	mgr, err := NewManager(Config{
		StateDir:       stateDir,
		Reviews:        revMgr,
		DetachedRunner: newTestDetachedRunner(t, stateDir),
		DefaultBackend: "agy",
		Timeout:        30 * time.Second,
	})
	if err != nil {
		t.Fatal(err)
	}
	defer func() {
		sc, cancel := context.WithTimeout(ctx, 5*time.Second)
		mgr.Shutdown(sc)
		cancel()
	}()

	salvaged := waitForQuestionTerminal(t, mgr, reg.ID, "ask_salvage01")
	if salvaged.Status != "succeeded" || salvaged.Answer != "Salvaged complete answer!" {
		t.Fatalf("expected salvaged success, got %+v", salvaged)
	}
	dead := waitForQuestionTerminal(t, mgr, reg.ID, "ask_dead02")
	if dead.Status != "failed" || !strings.Contains(dead.Error, "exited unexpectedly") {
		t.Fatalf("expected clean unexpected-exit failure, got %+v", dead)
	}
}

func TestDetachedEditReconcilesAlreadyAppliedBranchAfterHardCrash(t *testing.T) {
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

	// Simulate a hard SIGKILL right AFTER applyBranchHead wrote BackupRef pointing to c2SHA
	// and moved refs/heads/feat/work to c3SHA, BEFORE Job JSON was updated from "running" to "succeeded".
	backupRef := "refs/revue/backups/" + reg.ID + "/job_hardcrash01"
	if _, err := gitRun(ctx, repoDir, nil, "update-ref", backupRef, c2SHA); err != nil {
		t.Fatal(err)
	}

	seedMgr := &Manager{stateDir: stateDir, reviews: revMgr}
	now := time.Now().UTC().Format(time.RFC3339)
	job := Job{
		ID:             "job_hardcrash01",
		ReviewID:       reg.ID,
		RepoPath:       filepath.Clean(repoDir),
		Branch:         reg.Branch,
		Backend:        "agy",
		TargetSHA:      c1SHA,
		TargetShortSHA: shortSHA(c1SHA),
		OldHeadSHA:     c2SHA,
		BackupRef:      backupRef,
		Status:         "running",
		Stage:          "applying",
		CreatedAt:      now,
		UpdatedAt:      now,
	}
	if err := seedMgr.saveJob(filepath.Clean(repoDir), job); err != nil {
		t.Fatal(err)
	}

	mgr, err := NewManager(Config{
		StateDir:       stateDir,
		Reviews:        revMgr,
		DetachedRunner: newTestDetachedRunner(t, stateDir),
		DefaultBackend: "agy",
		Timeout:        30 * time.Second,
	})
	if err != nil {
		t.Fatal(err)
	}
	defer func() {
		sc, cancel := context.WithTimeout(ctx, 5*time.Second)
		mgr.Shutdown(sc)
		cancel()
	}()

	got, err := mgr.GetJob(ctx, reg.ID, job.ID)
	if err != nil {
		t.Fatalf("GetJob: %v", err)
	}
	if got.Status != "succeeded" || got.NewHeadSHA != c3SHA || !got.Revertible {
		t.Fatalf("expected already-applied job reconciled as succeeded at %s, got %+v", c3SHA, got)
	}
}

func TestDetachedImmediateCancelBeforeStateFileStillCancelsPromptly(t *testing.T) {
	ctx := context.Background()
	repoDir, baseSHA, c1SHA, _, _ := initTestRepo(t)
	stateDir := t.TempDir()

	installFakeAgy(t, `
printf '{"event":"init"}\n'
sleep 30
`)

	revMgr, err := review.NewManager(stateDir, []string{filepath.Dir(repoDir)}, nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	reg, err := revMgr.Register(ctx, repoDir, "feat/work", baseSHA)
	if err != nil {
		t.Fatal(err)
	}

	mgr, err := NewManager(Config{
		StateDir:       stateDir,
		Reviews:        revMgr,
		DetachedRunner: newTestDetachedRunner(t, stateDir),
		DefaultBackend: "agy",
		Timeout:        30 * time.Second,
	})
	if err != nil {
		t.Fatal(err)
	}
	defer func() {
		sc, cancel := context.WithTimeout(ctx, 5*time.Second)
		mgr.Shutdown(sc)
		cancel()
	}()

	started, err := mgr.StartQuestion(ctx, reg.ID, StartQuestionRequest{
		CommitSHA: c1SHA,
		Question:  "Cancel immediately",
	})
	if err != nil {
		t.Fatal(err)
	}
	startTime := time.Now()
	if _, err := mgr.CancelQuestion(ctx, reg.ID, started.ID); err != nil {
		t.Fatalf("CancelQuestion: %v", err)
	}
	done := waitForQuestionTerminal(t, mgr, reg.ID, started.ID)
	if done.Status != "cancelled" {
		t.Fatalf("expected cancelled, got %+v", done)
	}
	if elapsed := time.Since(startTime); elapsed > 4*time.Second {
		t.Fatalf("expected prompt cancel (<4s, not 6s SIGKILL fallback), took %v", elapsed)
	}
}

