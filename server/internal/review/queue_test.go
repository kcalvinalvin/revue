package review

import (
	"context"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
)

func TestApplyReviewQueueMatchesMobileCoreSemantics(t *testing.T) {
	revSentOld := ReviewSummary{
		ID:          "rev_sent_old",
		RepoName:    "btcd-pr-2709",
		RepoPath:    "/repos/btcd-pr-2709",
		Branch:      "pr-2709",
		BaseRef:     "master",
		HeadSHA:     "aaaa1111bbbb2222cccc3333dddd4444eeee5555",
		ShortHead:   "aaaa1111",
		CommitCount: 1,
		Pending:     1,
		Registered:  true,
		UpdatedAt:   "2026-12-08T07:09:51Z",
	}
	revSentNew := ReviewSummary{
		ID:          "rev_sent_new",
		RepoName:    "btcd-tip-bridge",
		RepoPath:    "/repos/btcd-tip-bridge",
		Branch:      "2026-12-09-tip-bridge",
		BaseRef:     "master",
		HeadSHA:     "bbbb1111cccc2222dddd3333eeee4444ffff5555",
		ShortHead:   "bbbb1111",
		CommitCount: 5,
		Approved:    2,
		Pending:     3,
		Registered:  true,
		UpdatedAt:   "2026-12-10T07:51:59Z",
	}
	revLocalActive := ReviewSummary{
		ID:           "rev_local_active",
		RepoName:     "utreexo-l0",
		RepoPath:     "/repos/utreexo-l0",
		Branch:       "2026-12-06-l0-slices",
		BaseRef:      "main",
		HeadSHA:      "cccc1111",
		ShortHead:    "cccc1111",
		CommitCount:  8,
		Pending:      8,
		Registered:   false,
		UpdatedAt:    "2026-12-09T18:04:10Z",
		RunningEdits: 1,
	}
	revLocalIdle := ReviewSummary{
		ID:          "rev_local_idle",
		RepoName:    "bips",
		RepoPath:    "/repos/bips",
		Branch:      "master",
		BaseRef:     "master",
		HeadSHA:     "dddd1111",
		ShortHead:   "dddd1111",
		CommitCount: 0,
		Registered:  false,
		UpdatedAt:   "2026-11-01T10:00:00Z",
	}
	revPushed := ReviewSummary{
		ID:            "rev_pushed",
		RepoName:      "revue",
		RepoPath:      "/repos/revue",
		Branch:        "feat/split",
		BaseRef:       "main",
		HeadSHA:       "eeee1111",
		ShortHead:     "eeee1111",
		CommitCount:   2,
		Approved:      2,
		Registered:    false,
		UpdatedAt:     "2026-12-11T09:00:00Z",
		LastPushedSHA: "eeee1111",
	}

	all := []ReviewSummary{revSentOld, revSentNew, revLocalActive, revLocalIdle, revPushed}
	state := EmptyReviewQueueState()

	ordered := ApplyReviewQueue(all, state)
	gotIDs := extractIDs(ordered)
	// Queue: [rev_sent_new (#1), rev_sent_old (#2)]
	// Active: [rev_local_active (running agent), rev_pushed]
	// Idle: [rev_local_idle]
	wantIDs := []string{"rev_sent_new", "rev_sent_old", "rev_local_active", "rev_pushed", "rev_local_idle"}
	if !reflect.DeepEqual(gotIDs, wantIDs) {
		t.Fatalf("initial order = %v, want %v", gotIDs, wantIDs)
	}
	if ordered[0].QueuePosition != 1 || ordered[1].QueuePosition != 2 || ordered[2].QueuePosition != 0 {
		t.Fatalf("unexpected queue positions: %+v", ordered)
	}

	// Pin local active branch at top of queue, then move down by +1.
	mutateEnqueue(&state, "rev_local_active", false, true, []string{"rev_sent_new", "rev_sent_old"})
	afterPin := ApplyReviewQueue(all, state)
	if got := queuedIDs(afterPin); !reflect.DeepEqual(got, []string{"rev_local_active", "rev_sent_new", "rev_sent_old"}) {
		t.Fatalf("after pin queued = %v", got)
	}
	if !mutateMove(&state, "rev_local_active", 1, queuedIDs(afterPin)) {
		t.Fatalf("expected move down to succeed")
	}
	afterMove := ApplyReviewQueue(all, state)
	if got := queuedIDs(afterMove); !reflect.DeepEqual(got, []string{"rev_sent_new", "rev_local_active", "rev_sent_old"}) {
		t.Fatalf("after move queued = %v", got)
	}

	// Settle rev_sent_new -> moves to Settled, leaves queue.
	mutateSettle(&state, revSentNew.ID, revSentNew.HeadSHA)
	afterSettle := ApplyReviewQueue(all, state)
	if got := queuedIDs(afterSettle); !reflect.DeepEqual(got, []string{"rev_local_active", "rev_sent_old"}) {
		t.Fatalf("after settle queued = %v", got)
	}
	last := afterSettle[len(afterSettle)-1]
	if last.ID != revSentNew.ID || !last.Settled || last.QueuePosition != 0 {
		t.Fatalf("expected settled rev_sent_new at end, got %+v", last)
	}

	// Auto-resurface when HEAD advances on settled review.
	revSentNewMoved := revSentNew
	revSentNewMoved.HeadSHA = "9999888877776666555544443333222211110000"
	if IsReviewSettled(revSentNewMoved, state) || !IsReviewInQueue(revSentNewMoved, state) {
		t.Fatalf("expected settled review to auto-resurface on HEAD change")
	}

	// Auto-resurface when agent starts running even before HEAD advances.
	revSentNewAsking := revSentNew
	revSentNewAsking.RunningQuestions = 1
	if IsReviewSettled(revSentNewAsking, state) || !IsReviewInQueue(revSentNewAsking, state) {
		t.Fatalf("expected settled review to auto-resurface on running agent")
	}

	// Dequeue registered rev_sent_old -> out of queue, not settled.
	mutateDequeue(&state, revSentOld.ID, true)
	if IsReviewInQueue(revSentOld, state) || IsReviewSettled(revSentOld, state) {
		t.Fatalf("expected dequeued registered review to be out of queue and not settled")
	}

	// Reopen rev_sent_new at #1 without leaving a stale pin.
	mutateReopen(&state, revSentNew.ID, true, true, []string{"rev_local_active"})
	if containsID(state.PinnedIDs, revSentNew.ID) {
		t.Fatalf("expected registered reopen not to add to pinnedIds")
	}
	afterReopen := ApplyReviewQueue(all, state)
	if got := queuedIDs(afterReopen); !reflect.DeepEqual(got, []string{"rev_sent_new", "rev_local_active"}) {
		t.Fatalf("after reopen queued = %v", got)
	}
}

func TestCompareReviewRecencyTimezonesAndDeterministicTieBreak(t *testing.T) {
	// 2026-12-18T14:10:07+09:00 == 2026-12-18T05:10:07Z, which is AFTER 2026-12-18T03:56:04Z
	// and BEFORE 2026-12-18T07:52:36Z.
	a := ReviewSummary{ID: "a", RepoName: "repo-a", Registered: true, UpdatedAt: "2026-12-18T03:56:04Z"}
	b := ReviewSummary{ID: "b", RepoName: "repo-b", Registered: true, UpdatedAt: "2026-12-18T14:10:07+09:00"}
	c := ReviewSummary{ID: "c", RepoName: "repo-c", Registered: true, UpdatedAt: "2026-12-18T07:52:36Z"}

	got := ApplyReviewQueue([]ReviewSummary{a, b, c}, EmptyReviewQueueState())
	if ids := queuedIDs(got); !reflect.DeepEqual(ids, []string{"c", "b", "a"}) {
		t.Fatalf("timezone-aware recency order = %v, want [c b a]", ids)
	}

	// Case-insensitive repo name tie-break when timestamps match.
	d1 := ReviewSummary{ID: "1", RepoName: "utreexo-proof", Branch: "main", Registered: true, UpdatedAt: "2026-12-16T08:45:39Z"}
	d2 := ReviewSummary{ID: "2", RepoName: "Utreexod-proof", Branch: "main", Registered: true, UpdatedAt: "2026-12-16T08:45:39Z"}
	got2 := ApplyReviewQueue([]ReviewSummary{d2, d1}, EmptyReviewQueueState())
	if ids := queuedIDs(got2); !reflect.DeepEqual(ids, []string{"1", "2"}) {
		t.Fatalf("case-insensitive tie-break = %v, want [1 2]", ids)
	}
}

func TestManagerQueuePersistenceMigrationAndRegisterUnregister(t *testing.T) {
	ctx := context.Background()
	scanRoot := t.TempDir()
	stateDir := t.TempDir()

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

	makeRepo := func(name string) (string, string) {
		dir := filepath.Join(scanRoot, name)
		if err := os.MkdirAll(dir, 0755); err != nil {
			t.Fatal(err)
		}
		runGit(dir, "init", "-b", "main")
		_ = os.WriteFile(filepath.Join(dir, "f.go"), []byte("package f\n"), 0644)
		runGit(dir, "add", ".")
		runGit(dir, "commit", "-m", "base")
		base := runGit(dir, "rev-parse", "HEAD")
		runGit(dir, "checkout", "-b", "feat")
		_ = os.WriteFile(filepath.Join(dir, "f.go"), []byte("package f\n// change\n"), 0644)
		runGit(dir, "add", ".")
		runGit(dir, "commit", "-m", "feat commit")
		return dir, base
	}

	repoA, baseA := makeRepo("alpha")
	repoB, baseB := makeRepo("beta")

	mgr, err := NewManager(stateDir, []string{scanRoot}, nil, nil)
	if err != nil {
		t.Fatal(err)
	}

	// Registering on an uninitialized queue leaves Version == 0 so iPad migration still runs.
	regA, err := mgr.Register(ctx, repoA, "feat", baseA)
	if err != nil {
		t.Fatal(err)
	}
	regB, err := mgr.Register(ctx, repoB, "feat", baseB)
	if err != nil {
		t.Fatal(err)
	}
	st0, err := mgr.QueueState()
	if err != nil {
		t.Fatal(err)
	}
	if st0.Version != 0 {
		t.Fatalf("expected Version == 0 before any explicit queue mutation, got %d", st0.Version)
	}

	// One-time migration succeeds when Version == 0, then refuses to overwrite once Version > 0.
	migrated, applied, err := mgr.SaveQueueState(ReviewQueueState{
		OrderedIDs: []string{regA.ID, regB.ID},
	}, true)
	if err != nil || !applied || migrated.Version != 1 {
		t.Fatalf("first migration failed: applied=%v st=%+v err=%v", applied, migrated, err)
	}
	second, applied2, err := mgr.SaveQueueState(ReviewQueueState{
		OrderedIDs: []string{regB.ID, regA.ID},
	}, true)
	if err != nil || applied2 || second.Version != 1 || !reflect.DeepEqual(second.OrderedIDs, []string{regA.ID, regB.ID}) {
		t.Fatalf("expected second onlyIfUninitialized to be ignored: applied=%v st=%+v err=%v", applied2, second, err)
	}

	// ListReviews honors persisted order (#1 = alpha, #2 = beta).
	list, err := mgr.ListReviews(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if got := queuedIDs(list); !reflect.DeepEqual(got, []string{regA.ID, regB.ID}) {
		t.Fatalf("ListReviews queued = %v, want [%s %s]", got, regA.ID, regB.ID)
	}

	// ApplyQueueAction move_to_top with empty CurrentQueueIDs resolves current queue on server.
	stAfterTop, changed, err := mgr.ApplyQueueAction(ctx, ReviewQueueActionRequest{
		Action:   "move_to_top",
		ReviewID: regB.ID,
	}, nil)
	if err != nil || !changed {
		t.Fatalf("move_to_top failed: changed=%v err=%v", changed, err)
	}
	if stAfterTop.Version != 2 || !reflect.DeepEqual(stAfterTop.OrderedIDs, []string{regB.ID, regA.ID}) {
		t.Fatalf("unexpected state after move_to_top: %+v", stAfterTop)
	}

	// No-op move (moving #1 up) returns changed=false and does not bump Version.
	stNoop, changedNoop, err := mgr.ApplyQueueAction(ctx, ReviewQueueActionRequest{
		Action:   "move",
		ReviewID: regB.ID,
		Delta:    -1,
	}, nil)
	if err != nil || changedNoop || stNoop.Version != 2 {
		t.Fatalf("expected no-op move not to bump version: changed=%v st=%+v err=%v", changedNoop, stNoop, err)
	}

	// Unknown/typo'd review IDs fail cleanly with ErrReviewNotFound instead of polluting state.
	if _, _, err := mgr.ApplyQueueAction(ctx, ReviewQueueActionRequest{Action: "settle", ReviewID: "rev_missing"}, nil); err != ErrReviewNotFound {
		t.Fatalf("expected ErrReviewNotFound on settle unknown id, got %v", err)
	}
	if _, _, err := mgr.ApplyQueueAction(ctx, ReviewQueueActionRequest{Action: "enqueue", ReviewID: "rev_missing"}, nil); err != ErrReviewNotFound {
		t.Fatalf("expected ErrReviewNotFound on enqueue unknown id, got %v", err)
	}
	if _, _, err := mgr.ApplyQueueAction(ctx, ReviewQueueActionRequest{Action: "move_to_top", ReviewID: "rev_missing"}, nil); err != ErrReviewNotFound {
		t.Fatalf("expected ErrReviewNotFound on move_to_top unknown id, got %v", err)
	}

	// move_to_top on an unregistered local repo promotes & pins it at #1.
	repoC, _ := makeRepo("gamma")
	idC := StableReviewID(repoC, "feat")
	stPinTop, changedPin, err := mgr.ApplyQueueAction(ctx, ReviewQueueActionRequest{
		Action:   "move_to_top",
		ReviewID: idC,
	}, nil)
	if err != nil || !changedPin || !containsID(stPinTop.PinnedIDs, idC) {
		t.Fatalf("expected move_to_top on unregistered repo to pin it: changed=%v st=%+v err=%v", changedPin, stPinTop, err)
	}
	listAfterPinTop, err := mgr.ListReviews(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if got := queuedIDs(listAfterPinTop); !reflect.DeepEqual(got, []string{idC, regB.ID, regA.ID}) {
		t.Fatalf("after move_to_top unregistered repo, queued = %v, want [%s %s %s]", got, idC, regB.ID, regA.ID)
	}
	// Remove pinned local repo so subsequent checks focus on regA/regB.
	if _, _, err := mgr.ApplyQueueAction(ctx, ReviewQueueActionRequest{Action: "dequeue", ReviewID: idC}, nil); err != nil {
		t.Fatal(err)
	}

	// Settle regB without supplying HeadSHA -> server resolves HEAD SHA automatically.
	stAfterSettle, changedSettle, err := mgr.ApplyQueueAction(ctx, ReviewQueueActionRequest{
		Action:   "settle",
		ReviewID: regB.ID,
	}, nil)
	if err != nil || !changedSettle {
		t.Fatalf("settle failed: changed=%v err=%v", changedSettle, err)
	}
	if stAfterSettle.SettledHeadByID[regB.ID] == "" {
		t.Fatalf("expected server to resolve headSha on settle, got %+v", stAfterSettle)
	}
	listAfterSettle, err := mgr.ListReviews(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if got := queuedIDs(listAfterSettle); !reflect.DeepEqual(got, []string{regA.ID}) {
		t.Fatalf("after settle queued = %v, want [%s]", got, regA.ID)
	}

	// Re-registering settled regB (`revue send`) automatically resurfaces it back into the queue.
	if _, err := mgr.Register(ctx, repoB, "feat", baseB); err != nil {
		t.Fatal(err)
	}
	listAfterResend, err := mgr.ListReviews(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if got := queuedIDs(listAfterResend); !reflect.DeepEqual(got, []string{regA.ID, regB.ID}) {
		t.Fatalf("after resend queued = %v, want [%s %s]", got, regA.ID, regB.ID)
	}

	// Unregistering regA cleans tracking from review_queue.json.
	if err := mgr.Unregister(regA.ID); err != nil {
		t.Fatal(err)
	}
	// Reload in a fresh Manager instance to verify disk persistence.
	mgr2, err := NewManager(stateDir, []string{scanRoot}, nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	reloaded, err := mgr2.QueueState()
	if err != nil {
		t.Fatal(err)
	}
	if containsID(reloaded.OrderedIDs, regA.ID) {
		t.Fatalf("expected unregistered %s removed from persisted orderedIds, got %+v", regA.ID, reloaded)
	}
}

func extractIDs(reviews []ReviewSummary) []string {
	out := make([]string, len(reviews))
	for i, r := range reviews {
		out[i] = r.ID
	}
	return out
}

func queuedIDs(reviews []ReviewSummary) []string {
	var out []string
	for _, r := range reviews {
		if r.QueuePosition > 0 {
			out = append(out, r.ID)
		}
	}
	return out
}
