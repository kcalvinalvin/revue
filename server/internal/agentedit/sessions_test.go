package agentedit

import (
	"context"
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"
	"unicode/utf8"

	"github.com/kcalvinalvin/revue/server/internal/review"
)

type sessionMockRunner struct {
	fn func(ctx context.Context, req RunRequest) (RunResult, error)
}

func (m sessionMockRunner) Run(ctx context.Context, req RunRequest) (RunResult, error) {
	return m.fn(ctx, req)
}

func initSessionTestRepo(t *testing.T, dir string) string {
	t.Helper()
	if err := os.MkdirAll(dir, 0755); err != nil {
		t.Fatal(err)
	}
	runGit := func(args ...string) string {
		cmd := exec.Command("git", append([]string{"-C", dir}, args...)...)
		cmd.Env = append(os.Environ(),
			"GIT_CONFIG_NOSYSTEM=1",
			"GIT_CONFIG_GLOBAL=/dev/null",
			"GIT_AUTHOR_NAME=Tester",
			"GIT_AUTHOR_EMAIL=tester@example.com",
			"GIT_COMMITTER_NAME=Tester",
			"GIT_COMMITTER_EMAIL=tester@example.com",
		)
		out, err := cmd.CombinedOutput()
		if err != nil {
			t.Fatalf("git %v: %v\n%s", args, err, string(out))
		}
		return strings.TrimSpace(string(out))
	}
	runGit("init", "-b", "main")
	if err := os.WriteFile(filepath.Join(dir, "README.md"), []byte("# demo\n"), 0644); err != nil {
		t.Fatal(err)
	}
	runGit("add", "README.md")
	runGit("commit", "-m", "initial commit")
	return runGit("rev-parse", "HEAD")
}

func waitForSessionCondition(t *testing.T, mgr *Manager, sessionID string, cond func(WorkSession) bool) WorkSession {
	t.Helper()
	deadline := time.Now().Add(8 * time.Second)
	for time.Now().Before(deadline) {
		s, err := mgr.GetWorkSession(sessionID)
		if err == nil && cond(s) {
			return s
		}
		time.Sleep(25 * time.Millisecond)
	}
	s, _ := mgr.GetWorkSession(sessionID)
	t.Fatalf("timed out waiting for session %s condition; last state: status=%s stage=%s err=%q turns=%d", sessionID, s.Status, s.Stage, s.Error, len(s.Turns))
	return s
}

func TestWorkSessionFIFOQueueReorderEditAndAutoReviewRegistration(t *testing.T) {
	scanRoot := t.TempDir()
	// Create an L2 nested repo (e.g. utreexod/utreexod) to verify depth-2 discovery.
	repoDir := filepath.Join(scanRoot, "utreexod", "utreexod")
	initSessionTestRepo(t, repoDir)

	stateDir := t.TempDir()
	revMgr, err := review.NewManager(stateDir, []string{scanRoot}, nil, nil)
	if err != nil {
		t.Fatal(err)
	}

	repos, err := revMgr.ListRepos(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	if len(repos) != 1 || repos[0].DisplayName != "utreexod/utreexod" || repos[0].DefaultBaseRef != "main" {
		t.Fatalf("unexpected discovered repos: %+v", repos)
	}

	var (
		mu         sync.Mutex
		runOrder   []string
		release1Ch = make(chan struct{})
		started1Ch = make(chan struct{})
		started1   bool
	)

	mgr, err := NewManager(Config{
		StateDir:       stateDir,
		Reviews:        revMgr,
		DefaultBackend: "agy",
		Runner: sessionMockRunner{fn: func(ctx context.Context, req RunRequest) (RunResult, error) {
			mu.Lock()
			isFirst := !started1
			if isFirst {
				started1 = true
			}
			mu.Unlock()

			if isFirst {
				close(started1Ch)
				select {
				case <-release1Ch:
				case <-ctx.Done():
					return RunResult{}, ctx.Err()
				}
			}

			var label string
			switch {
			case strings.Contains(req.Prompt, "Feature One"):
				label = "one"
			case strings.Contains(req.Prompt, "Feature Two"):
				label = "two"
			case strings.Contains(req.Prompt, "Feature Three Edited"):
				label = "three-edited"
			default:
				label = "other"
			}
			mu.Lock()
			runOrder = append(runOrder, label)
			mu.Unlock()

			// Write a file without manually committing to verify fallback auto-commit + review registration.
			fname := filepath.Join(req.Workdir, label+".txt")
			if err := os.WriteFile(fname, []byte("built "+label+"\n"), 0644); err != nil {
				return RunResult{}, err
			}
			return RunResult{
				Summary:  "Implemented " + label,
				Response: "### Done\nImplemented **" + label + "**.",
			}, nil
		}},
	})
	if err != nil {
		t.Fatal(err)
	}
	defer mgr.Shutdown(context.Background())

	s1, err := mgr.CreateWorkSession(context.Background(), CreateWorkSessionRequest{
		RepoPath: repoDir,
		Prompt:   "Feature One: add rate limiter",
	})
	if err != nil {
		t.Fatal(err)
	}
	if s1.Status != "running" {
		t.Fatalf("expected s1 running immediately, got %s", s1.Status)
	}
	<-started1Ch

	// Queue s2 and s3 behind s1.
	s2, err := mgr.CreateWorkSession(context.Background(), CreateWorkSessionRequest{
		RepoPath: repoDir,
		Prompt:   "Feature Two: add metrics",
		Branch:   "feat/metrics",
	})
	if err != nil {
		t.Fatal(err)
	}
	s3, err := mgr.CreateWorkSession(context.Background(), CreateWorkSessionRequest{
		RepoPath: repoDir,
		Prompt:   "Feature Three: initial draft",
	})
	if err != nil {
		t.Fatal(err)
	}
	if s2.Status != "queued" || s2.QueuePosition != 1 {
		t.Fatalf("expected s2 queued at #1, got status=%s pos=%d", s2.Status, s2.QueuePosition)
	}
	if s3.Status != "queued" || s3.QueuePosition != 2 {
		t.Fatalf("expected s3 queued at #2, got status=%s pos=%d", s3.Status, s3.QueuePosition)
	}

	// Edit s3 prompt and backend while queued.
	editedPrompt := "Feature Three Edited: add caching"
	editedBackend := "claude"
	s3Updated, err := mgr.UpdateQueuedWorkSession(context.Background(), s3.ID, UpdateWorkSessionRequest{
		Prompt:  &editedPrompt,
		Backend: &editedBackend,
	})
	if err != nil {
		t.Fatal(err)
	}
	if s3Updated.Backend != "claude" || s3Updated.Turns[0].Prompt != editedPrompt {
		t.Fatalf("unexpected edited session: %+v", s3Updated)
	}

	// Reorder s3 before s2 so execution order becomes s1 -> s3 -> s2.
	reordered, err := mgr.ReorderQueuedWorkSessions(ReorderWorkSessionsRequest{
		SessionID:       s3.ID,
		BeforeSessionID: s2.ID,
	})
	if err != nil {
		t.Fatal(err)
	}
	posByID := map[string]int{}
	for _, s := range reordered.Sessions {
		posByID[s.ID] = s.QueuePosition
	}
	if posByID[s3.ID] != 1 || posByID[s2.ID] != 2 {
		t.Fatalf("expected s3=#1, s2=#2 after reorder, got %+v", posByID)
	}

	// Release s1 and verify s3 then s2 drain automatically in order.
	close(release1Ch)

	s1Done := waitForSessionCondition(t, mgr, s1.ID, func(s WorkSession) bool { return s.Status == "completed" })
	s3Done := waitForSessionCondition(t, mgr, s3.ID, func(s WorkSession) bool { return s.Status == "completed" })
	s2Done := waitForSessionCondition(t, mgr, s2.ID, func(s WorkSession) bool { return s.Status == "completed" })

	mu.Lock()
	gotOrder := append([]string(nil), runOrder...)
	mu.Unlock()
	if strings.Join(gotOrder, ",") != "one,three-edited,two" {
		t.Fatalf("expected execution order one,three-edited,two; got %v", gotOrder)
	}

	// Verify s2 used requested branch name, auto-committed, and registered cleanly in review.Manager with real RepoName.
	if s2Done.Branch != "feat/metrics" || s2Done.CommitCount != 1 || s2Done.ReviewID == "" {
		t.Fatalf("unexpected completed s2: branch=%q commits=%d reviewId=%q", s2Done.Branch, s2Done.CommitCount, s2Done.ReviewID)
	}
	detail, err := revMgr.LoadReview(context.Background(), s2Done.ReviewID)
	if err != nil {
		t.Fatalf("LoadReview for completed session failed: %v", err)
	}
	if detail.RepoName != "utreexod" || detail.Branch != "feat/metrics" || len(detail.Commits) != 1 {
		t.Fatalf("unexpected review detail: repo=%q branch=%q commits=%d", detail.RepoName, detail.Branch, len(detail.Commits))
	}

	// Verify s1 and s3 also produced commits in isolated worktrees without touching main repo working tree.
	if s1Done.CommitCount != 1 || s3Done.CommitCount != 1 {
		t.Fatalf("expected 1 commit on s1 and s3, got %d and %d", s1Done.CommitCount, s3Done.CommitCount)
	}
	if _, err := os.Stat(filepath.Join(repoDir, "one.txt")); !os.IsNotExist(err) {
		t.Fatalf("expected main checkout untouched, but one.txt exists there")
	}

	// Verify settle & delete with removeWorktree=true unregisters review.
	settled, err := mgr.SetWorkSessionSettled(s2Done.ID, true)
	if err != nil || !settled.Settled {
		t.Fatalf("expected settled=true, got err=%v settled=%v", err, settled.Settled)
	}
	if err := mgr.DeleteWorkSession(s2Done.ID, true); err != nil {
		t.Fatal(err)
	}
	if _, err := revMgr.ResolveReview(context.Background(), s2Done.ReviewID); err == nil {
		t.Fatalf("expected deleted session review to be unregistered")
	}
}

func TestWorkSessionInThreadTurnQueuePauseAndPromote(t *testing.T) {
	scanRoot := t.TempDir()
	repoDir := filepath.Join(scanRoot, "demo")
	initSessionTestRepo(t, repoDir)

	stateDir := t.TempDir()
	revMgr, err := review.NewManager(stateDir, []string{scanRoot}, nil, nil)
	if err != nil {
		t.Fatal(err)
	}

	var (
		mu         sync.Mutex
		turnLog    []string
		started1   = make(chan struct{})
		release1   = make(chan struct{})
		firstClaim bool
	)

	mgr, err := NewManager(Config{
		StateDir:       stateDir,
		Reviews:        revMgr,
		DefaultBackend: "agy",
		Runner: sessionMockRunner{fn: func(ctx context.Context, req RunRequest) (RunResult, error) {
			mu.Lock()
			isFirst := !firstClaim
			if isFirst {
				firstClaim = true
			}
			mu.Unlock()

			if isFirst {
				close(started1)
				<-release1
			}
			curReq := req.Prompt
			if idx := strings.LastIndex(curReq, "Current Request:"); idx >= 0 {
				curReq = curReq[idx:]
			}
			var tag string
			switch {
			case strings.Contains(curReq, "Turn 1"):
				tag = "t1"
			case strings.Contains(curReq, "Turn 2"):
				tag = "t2"
			case strings.Contains(curReq, "Turn 3 Edited"):
				if !strings.Contains(req.Prompt, "Completed t1") {
					t.Errorf("expected Turn 3 prompt to include Turn 1 summary context")
				}
				tag = "t3e"
			default:
				tag = "other"
			}
			mu.Lock()
			turnLog = append(turnLog, tag)
			mu.Unlock()
			if err := os.WriteFile(filepath.Join(req.Workdir, tag+".txt"), []byte(tag+"\n"), 0644); err != nil {
				return RunResult{}, err
			}
			return RunResult{Summary: "Completed " + tag, Response: "Done " + tag}, nil
		}},
	})
	if err != nil {
		t.Fatal(err)
	}
	defer mgr.Shutdown(context.Background())

	// Pause top-level queue first: newly queued session stays queued until promoted.
	st, err := mgr.SetWorkQueuePaused(true)
	if err != nil || !st.QueuePaused {
		t.Fatalf("expected paused=true, got err=%v paused=%v", err, st.QueuePaused)
	}

	sess, err := mgr.CreateWorkSession(context.Background(), CreateWorkSessionRequest{
		RepoPath: repoDir,
		Prompt:   "Turn 1: scaffold",
	})
	if err != nil {
		t.Fatal(err)
	}
	if sess.Status != "queued" {
		t.Fatalf("expected session queued while queue paused, got %s", sess.Status)
	}

	// Promote immediately via StartQueuedWorkSession!
	sess, err = mgr.StartQueuedWorkSession(sess.ID)
	if err != nil {
		t.Fatal(err)
	}
	if sess.Status != "running" {
		t.Fatalf("expected session running after promote, got %s", sess.Status)
	}
	<-started1

	// Queue Turn 2 and Turn 3 while Turn 1 is still running.
	sess, err = mgr.AddWorkSessionTurn(context.Background(), sess.ID, AddWorkSessionTurnRequest{
		Prompt: "Turn 2: add helpers",
	})
	if err != nil {
		t.Fatal(err)
	}
	t2ID := sess.Turns[len(sess.Turns)-1].ID
	sess, err = mgr.AddWorkSessionTurn(context.Background(), sess.ID, AddWorkSessionTurnRequest{
		Prompt: "Turn 3: initial",
	})
	if err != nil {
		t.Fatal(err)
	}
	t3ID := sess.Turns[len(sess.Turns)-1].ID

	// Edit Turn 3 and move it ahead of Turn 2, then cancel Turn 2.
	p3 := "Turn 3 Edited: add tests"
	if _, err := mgr.UpdateQueuedWorkSessionTurn(sess.ID, t3ID, UpdateWorkSessionTurnRequest{Prompt: &p3}); err != nil {
		t.Fatal(err)
	}
	if _, err := mgr.ReorderWorkSessionTurns(sess.ID, ReorderWorkSessionTurnsRequest{
		TurnID:       t3ID,
		BeforeTurnID: t2ID,
	}); err != nil {
		t.Fatal(err)
	}
	if _, err := mgr.CancelWorkSessionTurn(sess.ID, t2ID); err != nil {
		t.Fatal(err)
	}

	close(release1)
	done := waitForSessionCondition(t, mgr, sess.ID, func(s WorkSession) bool { return s.Status == "completed" })

	mu.Lock()
	gotTurns := append([]string(nil), turnLog...)
	mu.Unlock()
	if strings.Join(gotTurns, ",") != "t1,t3e" {
		t.Fatalf("expected turn execution t1,t3e; got %v", gotTurns)
	}
	if done.CommitCount != 2 {
		t.Fatalf("expected 2 commits from 2 turns, got %d", done.CommitCount)
	}
}

func TestWorkSessionLocalMutexWithCommitEditsUpdateLockAndTurnCancel(t *testing.T) {
	scanRoot := t.TempDir()
	repoDir := filepath.Join(scanRoot, "local-mutex")
	initSessionTestRepo(t, repoDir)

	// Add a commit on a feature branch so we can register it for in-review edits.
	runGit := func(args ...string) string {
		t.Helper()
		cmd := exec.Command("git", append([]string{"-C", repoDir}, args...)...)
		cmd.Env = append(os.Environ(),
			"GIT_CONFIG_NOSYSTEM=1",
			"GIT_CONFIG_GLOBAL=/dev/null",
			"GIT_AUTHOR_NAME=Tester",
			"GIT_AUTHOR_EMAIL=tester@example.com",
			"GIT_COMMITTER_NAME=Tester",
			"GIT_COMMITTER_EMAIL=tester@example.com",
		)
		out, err := cmd.CombinedOutput()
		if err != nil {
			t.Fatalf("git %v: %v\n%s", args, err, string(out))
		}
		return strings.TrimSpace(string(out))
	}
	runGit("checkout", "-b", "feat/base")
	if err := os.WriteFile(filepath.Join(repoDir, "app.txt"), []byte("v1\n"), 0644); err != nil {
		t.Fatal(err)
	}
	runGit("add", "app.txt")
	runGit("commit", "-m", "feat: base commit")

	stateDir := t.TempDir()
	revMgr, err := review.NewManager(stateDir, []string{scanRoot}, nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	reg, err := revMgr.Register(context.Background(), repoDir, "feat/base", "main")
	if err != nil {
		t.Fatal(err)
	}

	var (
		mu          sync.Mutex
		inFlight    int
		maxInFlight int
		session1Hit = make(chan struct{})
		releaseS1   = make(chan struct{})
		editHit     = make(chan struct{})
		releaseEdit = make(chan struct{})
		releaseS1Once   sync.Once
		releaseEditOnce sync.Once
	)
	unblockS1 := func() { releaseS1Once.Do(func() { close(releaseS1) }) }
	unblockEdit := func() { releaseEditOnce.Do(func() { close(releaseEdit) }) }

	mgr, err := NewManager(Config{
		StateDir:       stateDir,
		Reviews:        revMgr,
		DefaultBackend: "agy",
		Runner: sessionMockRunner{fn: func(ctx context.Context, req RunRequest) (RunResult, error) {
			mu.Lock()
			inFlight++
			if inFlight > maxInFlight {
				maxInFlight = inFlight
			}
			mu.Unlock()
			defer func() {
				mu.Lock()
				inFlight--
				mu.Unlock()
			}()

			if strings.Contains(req.Prompt, "Local Turn One") {
				close(session1Hit)
				select {
				case <-releaseS1:
				case <-ctx.Done():
					return RunResult{}, ctx.Err()
				}
				if err := os.WriteFile(filepath.Join(req.Workdir, "local1.txt"), []byte("l1\n"), 0644); err != nil {
					return RunResult{}, err
				}
				return RunResult{Summary: "Local turn 1 done", Response: "Done local 1"}, nil
			}
			if strings.Contains(req.Prompt, "Reviewer change request") {
				close(editHit)
				select {
				case <-releaseEdit:
				case <-ctx.Done():
					return RunResult{}, ctx.Err()
				}
				if err := os.WriteFile(filepath.Join(req.Workdir, "app.txt"), []byte("v2\n"), 0644); err != nil {
					return RunResult{}, err
				}
				return RunResult{Summary: "Applied edit"}, nil
			}
			if err := os.WriteFile(filepath.Join(req.Workdir, "local2.txt"), []byte("l2\n"), 0644); err != nil {
				return RunResult{}, err
			}
			return RunResult{Summary: "Local turn 2 done", Response: "Done local 2"}, nil
		}},
	})
	if err != nil {
		t.Fatal(err)
	}
	defer mgr.Shutdown(context.Background())
	defer unblockS1()
	defer unblockEdit()

	// 1. Start a local WorkSession on repoDir.
	sess, err := mgr.CreateWorkSession(context.Background(), CreateWorkSessionRequest{
		RepoPath:      repoDir,
		WorkspaceMode: WorkspaceModeLocal,
		BaseRef:       "main",
		Prompt:        "Local Turn One: implement feature",
		StartMode:     "now",
	})
	if err != nil {
		t.Fatal(err)
	}
	<-session1Hit

	// 2. While local WorkSession is running, StartEdit on the same checkout MUST queue (not run concurrently!).
	editJob, err := mgr.StartEdit(context.Background(), reg.ID, StartEditRequest{
		FilePath:    "app.txt",
		Line:        1,
		Side:        "new",
		Instruction: "update app.txt to v2",
	})
	if err != nil {
		t.Fatalf("StartEdit failed: %v", err)
	}
	if editJob.Status != "queued" {
		t.Fatalf("expected edit job queued behind running local WorkSession, got %s", editJob.Status)
	}

	// Release local session Turn 1 -> edit job must automatically wake up!
	unblockS1()
	sessDone := waitForSessionCondition(t, mgr, sess.ID, func(s WorkSession) bool { return s.Status == "completed" })
	if sessDone.CommitCount < 2 {
		t.Fatalf("expected >= 2 commits from main..HEAD, got %d", sessDone.CommitCount)
	}
	<-editHit

	// 3. While the edit job is running on repoDir, send Turn 2 to the local session -> MUST queue!
	requeued, err := mgr.AddWorkSessionTurn(context.Background(), sess.ID, AddWorkSessionTurnRequest{
		Prompt: "Local Turn Two: original prompt",
	})
	if err != nil {
		t.Fatal(err)
	}
	if requeued.Status != "queued" || len(requeued.Turns) != 2 || requeued.Turns[1].Status != "queued" {
		t.Fatalf("expected re-queued session with queued Turn 2, got status=%s turns=%+v", requeued.Status, requeued.Turns)
	}
	turn2ID := requeued.Turns[1].ID

	// 4. Attempting to mutate branch/workspaceMode on an already-started re-queued session MUST return ErrSessionWorkspaceLocked.
	newBranch := "feat/other"
	if _, err := mgr.UpdateQueuedWorkSession(context.Background(), sess.ID, UpdateWorkSessionRequest{
		Branch: &newBranch,
	}); !errors.Is(err, ErrSessionWorkspaceLocked) {
		t.Fatalf("expected ErrSessionWorkspaceLocked when mutating started session branch, got %v", err)
	}

	// Editing the queued Turn 2 prompt via UpdateQueuedWorkSession MUST update Turn 2 (not silently no-op on Turn 0).
	editedT2 := "Local Turn Two: updated prompt"
	updatedSess, err := mgr.UpdateQueuedWorkSession(context.Background(), sess.ID, UpdateWorkSessionRequest{
		Prompt: &editedT2,
	})
	if err != nil {
		t.Fatalf("UpdateQueuedWorkSession prompt on re-queued session failed: %v", err)
	}
	if updatedSess.Turns[1].Prompt != editedT2 {
		t.Fatalf("expected Turn 2 prompt updated to %q, got %q", editedT2, updatedSess.Turns[1].Prompt)
	}

	// 5. Cancelling the ONLY remaining queued turn on a re-queued multi-turn session MUST restore status to "completed" (not strand in "queued").
	restored, err := mgr.CancelWorkSessionTurn(sess.ID, turn2ID)
	if err != nil {
		t.Fatalf("CancelWorkSessionTurn failed: %v", err)
	}
	if restored.Status != "completed" || restored.QueuePosition != 0 || len(restored.Turns) != 1 {
		t.Fatalf("expected session restored to completed after cancelling Turn 2, got status=%s pos=%d turns=%d", restored.Status, restored.QueuePosition, len(restored.Turns))
	}

	unblockEdit()
	deadline := time.Now().Add(8 * time.Second)
	for time.Now().Before(deadline) {
		j, jErr := mgr.GetJob(context.Background(), reg.ID, editJob.ID)
		if jErr == nil && j.Status == "succeeded" {
			break
		}
		time.Sleep(25 * time.Millisecond)
	}
	finalJob, err := mgr.GetJob(context.Background(), reg.ID, editJob.ID)
	if err != nil || finalJob.Status != "succeeded" {
		t.Fatalf("expected queued edit job to succeed after local session finished, got status=%s err=%v jobErr=%q", finalJob.Status, err, finalJob.Error)
	}

	mu.Lock()
	gotMax := maxInFlight
	mu.Unlock()
	if gotMax != 1 {
		t.Fatalf("expected mutual exclusion (maxInFlight == 1) on local checkout, got %d", gotMax)
	}
}

func TestWorkSessionReorderedTurnContextUTF8TitleBaseSHAAndGPGSign(t *testing.T) {
	scanRoot := t.TempDir()
	repoDir := filepath.Join(scanRoot, "utf8-gpg-demo")
	initSessionTestRepo(t, repoDir)

	runGit := func(args ...string) {
		t.Helper()
		cmd := exec.Command("git", append([]string{"-C", repoDir}, args...)...)
		cmd.Env = append(os.Environ(),
			"GIT_CONFIG_NOSYSTEM=1",
			"GIT_CONFIG_GLOBAL=/dev/null",
			"GIT_AUTHOR_NAME=Tester",
			"GIT_AUTHOR_EMAIL=tester@example.com",
			"GIT_COMMITTER_NAME=Tester",
			"GIT_COMMITTER_EMAIL=tester@example.com",
		)
		if out, err := cmd.CombinedOutput(); err != nil {
			t.Fatalf("git %v: %v\n%s", args, err, string(out))
		}
	}
	// Simulate a user repo with commit.gpgsign=true and a broken gpg binary; fallback auto-commit MUST still succeed!
	runGit("config", "commit.gpgsign", "true")
	runGit("config", "gpg.program", "/nonexistent/gpg-should-not-run")

	stateDir := t.TempDir()
	revMgr, err := review.NewManager(stateDir, []string{scanRoot}, nil, nil)
	if err != nil {
		t.Fatal(err)
	}

	var (
		mu          sync.Mutex
		order       []string
		t2SawT3     bool
		t1Started     = make(chan struct{})
		releaseT1     = make(chan struct{})
		t1Once        sync.Once
		releaseT1Once sync.Once
	)
	unblockT1 := func() { releaseT1Once.Do(func() { close(releaseT1) }) }

	mgr, err := NewManager(Config{
		StateDir:       stateDir,
		Reviews:        revMgr,
		DefaultBackend: "agy",
		Runner: sessionMockRunner{fn: func(ctx context.Context, req RunRequest) (RunResult, error) {
			curReq := req.Prompt
			if idx := strings.LastIndex(curReq, "Current Request:"); idx >= 0 {
				curReq = curReq[idx:]
			}
			var name string
			switch {
			case strings.Contains(curReq, "한글 기능"):
				t1Once.Do(func() { close(t1Started) })
				select {
				case <-releaseT1:
				case <-ctx.Done():
					return RunResult{}, ctx.Err()
				}
				name = "t1"
			case strings.Contains(curReq, "Second queued turn"):
				name = "t2"
				mu.Lock()
				t2SawT3 = strings.Contains(req.Prompt, "Summary from T3")
				mu.Unlock()
			case strings.Contains(curReq, "Third queued turn"):
				name = "t3"
			default:
				name = "other"
			}
			mu.Lock()
			order = append(order, name)
			mu.Unlock()
			if err := os.WriteFile(filepath.Join(req.Workdir, name+".txt"), []byte(name+"\n"), 0644); err != nil {
				return RunResult{}, err
			}
			if name == "t3" {
				return RunResult{Summary: "Summary from T3", Response: "Done T3"}, nil
			}
			return RunResult{Summary: "Summary from " + name, Response: "Done " + name}, nil
		}},
	})
	if err != nil {
		t.Fatal(err)
	}
	defer mgr.Shutdown(context.Background())
	defer unblockT1()

	koreanLongPrompt := "한글 기능 구현 요청입니다: 작업 큐에서 멀티바이트 UTF-8 문자열을 자를 때 깨지지 않고 안전하게 제목이 생성되어야 합니다 그리고 매우 긴 프롬프트를 테스트합니다"
	sess, err := mgr.CreateWorkSession(context.Background(), CreateWorkSessionRequest{
		RepoPath: repoDir,
		Prompt:   koreanLongPrompt,
	})
	if err != nil {
		t.Fatal(err)
	}
	if !utf8.ValidString(sess.Title) {
		t.Fatalf("expected valid UTF-8 session title, got invalid bytes: %q", sess.Title)
	}
	<-t1Started

	// Queue Turn 2 and Turn 3, then reorder Turn 3 BEFORE Turn 2 so execution is T1 -> T3 -> T2.
	sess, err = mgr.AddWorkSessionTurn(context.Background(), sess.ID, AddWorkSessionTurnRequest{Prompt: "Second queued turn"})
	if err != nil {
		t.Fatal(err)
	}
	t2ID := sess.Turns[len(sess.Turns)-1].ID
	sess, err = mgr.AddWorkSessionTurn(context.Background(), sess.ID, AddWorkSessionTurnRequest{Prompt: "Third queued turn"})
	if err != nil {
		t.Fatal(err)
	}
	t3ID := sess.Turns[len(sess.Turns)-1].ID
	if _, err := mgr.ReorderWorkSessionTurns(sess.ID, ReorderWorkSessionTurnsRequest{
		TurnID:       t3ID,
		BeforeTurnID: t2ID,
	}); err != nil {
		t.Fatal(err)
	}

	// Advance parent repo's `main` branch while worktree session is running!
	// Turn 2 and Turn 3 MUST preserve the original BaseSHA from Turn 1 so CommitCount == 3.
	if err := os.WriteFile(filepath.Join(repoDir, "parent-advance.txt"), []byte("parent\n"), 0644); err != nil {
		t.Fatal(err)
	}
	runGit("add", "parent-advance.txt")
	runGit("-c", "commit.gpgsign=false", "commit", "-m", "parent main advances")

	unblockT1()
	done := waitForSessionCondition(t, mgr, sess.ID, func(s WorkSession) bool { return s.Status == "completed" })

	mu.Lock()
	gotOrder := append([]string(nil), order...)
	sawT3 := t2SawT3
	mu.Unlock()

	if strings.Join(gotOrder, ",") != "t1,t3,t2" {
		t.Fatalf("expected execution order t1,t3,t2; got %v", gotOrder)
	}
	if !sawT3 {
		t.Fatalf("expected reordered Turn 2 prompt to include earlier executed Turn 3 summary")
	}
	if done.CommitCount != 3 {
		t.Fatalf("expected 3 commits preserved against original BaseSHA even after parent main moved, got %d", done.CommitCount)
	}
}
