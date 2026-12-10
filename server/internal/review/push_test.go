package review

import (
	"context"
	"encoding/json"
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"

	"github.com/kcalvinalvin/revue/server/internal/outbound"
)

func runGitTest(t *testing.T, dir string, args ...string) string {
	t.Helper()
	cmd := exec.Command("git", append([]string{"-C", dir}, args...)...)
	cmd.Env = append(os.Environ(),
		"GIT_AUTHOR_NAME=Calvin Test",
		"GIT_AUTHOR_EMAIL=calvin@example.com",
		"GIT_COMMITTER_NAME=Calvin Test",
		"GIT_COMMITTER_EMAIL=calvin@example.com",
		"GIT_CONFIG_NOSYSTEM=1",
		"GIT_CONFIG_GLOBAL=/dev/null",
	)
	out, err := cmd.CombinedOutput()
	if err != nil {
		t.Fatalf("git %v in %s failed: %v\n%s", args, dir, err, string(out))
	}
	return strings.TrimSpace(string(out))
}

func TestParseGitHubRepo(t *testing.T) {
	cases := []struct {
		url   string
		owner string
		repo  string
		ok    bool
	}{
		{"git@github.com:kcalvinalvin/utreexod.git", "kcalvinalvin", "utreexod", true},
		{"git@github.com:allocz/btcd", "allocz", "btcd", true},
		{"https://github.com/utreexo/utreexod.git", "utreexo", "utreexod", true},
		{"https://github.com/utreexo/utreexod/", "utreexo", "utreexod", true},
		{"ssh://git@github.com/kcalvinalvin/revue.git", "kcalvinalvin", "revue", true},
		{"git@gitlab.com:user/repo.git", "", "", false},
		{"/tmp/local/bare.git", "", "", false},
		{"", "", "", false},
	}
	for _, tc := range cases {
		owner, repo, ok := ParseGitHubRepo(tc.url)
		if ok != tc.ok || owner != tc.owner || repo != tc.repo {
			t.Errorf("ParseGitHubRepo(%q) = (%q, %q, %v), want (%q, %q, %v)",
				tc.url, owner, repo, ok, tc.owner, tc.repo, tc.ok)
		}
	}
}

func TestSmartDefaultRemotePrefersMatchingForkOverOriginMainTracking(t *testing.T) {
	ctx := context.Background()
	tmp := t.TempDir()
	repo := filepath.Join(tmp, "utreexod-flatutreexo-pruned-fixes")
	if err := os.MkdirAll(repo, 0755); err != nil {
		t.Fatal(err)
	}
	runGitTest(t, repo, "init", "-b", "main")
	if err := os.WriteFile(filepath.Join(repo, "a.go"), []byte("package a\n"), 0644); err != nil {
		t.Fatal(err)
	}
	runGitTest(t, repo, "add", ".")
	runGitTest(t, repo, "commit", "-m", "initial")

	// Set up remotes mirroring Calvin's real utreexod worktree:
	// origin = utreexo/utreexod, calvin = kcalvinalvin/utreexod, btcd-calvin = kcalvinalvin/btcd, 4xv = 4xvgal/utreexod.
	runGitTest(t, repo, "remote", "add", "origin", "git@github.com:utreexo/utreexod.git")
	runGitTest(t, repo, "remote", "add", "calvin", "git@github.com:kcalvinalvin/utreexod.git")
	runGitTest(t, repo, "remote", "add", "btcd-calvin", "git@github.com:kcalvinalvin/btcd.git")
	runGitTest(t, repo, "remote", "add", "4xv", "git@github.com:4xvgal/utreexod.git")
	runGitTest(t, repo, "update-ref", "refs/remotes/origin/main", "HEAD")

	// Branch off origin/main (so branch.*.remote=origin, branch.*.merge=refs/heads/main).
	branch := "2026-12-08-fix-flatutreexo-pruned-bugs"
	runGitTest(t, repo, "checkout", "-b", branch, "--track", "origin/main")
	if err := os.WriteFile(filepath.Join(repo, "fix1.go"), []byte("package a\n// fix 1\n"), 0644); err != nil {
		t.Fatal(err)
	}
	runGitTest(t, repo, "add", ".")
	runGitTest(t, repo, "commit", "-m", "indexers: fix pruned flat undo sentinel collision")

	if err := os.WriteFile(filepath.Join(repo, "fix2.go"), []byte("package a\n// fix 2\n"), 0644); err != nil {
		t.Fatal(err)
	}
	runGitTest(t, repo, "add", ".")
	runGitTest(t, repo, "commit", "-m", "indexers: skip updateBlockTTLState on pruned flat index Init")

	stateDir := filepath.Join(tmp, "state")
	mgr, err := NewManager(stateDir, nil, nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	mgr.ghRunner = func(ctx context.Context, repoDir string, args ...string) ([]byte, error) {
		if len(args) >= 2 && args[0] == "auth" && args[1] == "status" {
			return []byte("github.com\n  ✓ Logged in to github.com account kcalvinalvin\n"), nil
		}
		if len(args) >= 2 && args[0] == "pr" && args[1] == "list" {
			return []byte("[]"), nil
		}
		return nil, errors.New("unexpected gh call")
	}

	reg, err := mgr.Register(ctx, repo, branch, "origin/main")
	if err != nil {
		t.Fatal(err)
	}

	status, err := mgr.GetPushStatus(ctx, reg.ID, PushStatusOptions{Refresh: false})
	if err != nil {
		t.Fatal(err)
	}

	if status.DefaultRemote != "calvin" {
		t.Fatalf("DefaultRemote = %q, want %q (remotes=%+v)", status.DefaultRemote, "calvin", status.Remotes)
	}
	if status.UpstreamRepo != "utreexo/utreexod" {
		t.Fatalf("UpstreamRepo = %q, want %q", status.UpstreamRepo, "utreexo/utreexod")
	}
	if status.UpstreamBaseBranch != "main" {
		t.Fatalf("UpstreamBaseBranch = %q, want %q", status.UpstreamBaseBranch, "main")
	}
	if status.CommitCount != 2 || status.Pending != 2 {
		t.Fatalf("commits=%d pending=%d, want 2/2", status.CommitCount, status.Pending)
	}
	if len(status.Remotes) == 0 || status.Remotes[0].Name != "calvin" || !status.Remotes[0].IsDefault {
		t.Fatalf("expected calvin first and default, got %+v", status.Remotes)
	}
	wantCompare := "https://github.com/utreexo/utreexod/compare/main...kcalvinalvin:utreexod:2026-12-08-fix-flatutreexo-pruned-bugs?expand=1"
	if status.Remotes[0].CompareURL != wantCompare {
		t.Fatalf("CompareURL = %q, want %q", status.Remotes[0].CompareURL, wantCompare)
	}
	if status.SuggestedPRTitle != "Fix flatutreexo pruned bugs" {
		t.Fatalf("SuggestedPRTitle = %q, want %q", status.SuggestedPRTitle, "Fix flatutreexo pruned bugs")
	}
	if !strings.Contains(status.SuggestedPRBody, "indexers: fix pruned flat undo sentinel collision") {
		t.Fatalf("SuggestedPRBody missing commit subject: %q", status.SuggestedPRBody)
	}
}

func TestPushLifecycleAgainstBareRemote(t *testing.T) {
	ctx := context.Background()
	tmp := t.TempDir()

	bareUpstream := filepath.Join(tmp, "upstream.git")
	bareFork := filepath.Join(tmp, "fork.git")
	work := filepath.Join(tmp, "work")
	if err := os.MkdirAll(bareUpstream, 0755); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(bareFork, 0755); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(work, 0755); err != nil {
		t.Fatal(err)
	}
	runGitTest(t, bareUpstream, "init", "--bare", "-b", "main")
	runGitTest(t, bareFork, "init", "--bare", "-b", "main")

	runGitTest(t, work, "init", "-b", "main")
	if err := os.WriteFile(filepath.Join(work, "base.txt"), []byte("base\n"), 0644); err != nil {
		t.Fatal(err)
	}
	runGitTest(t, work, "add", ".")
	runGitTest(t, work, "commit", "-m", "base commit")
	runGitTest(t, work, "remote", "add", "origin", bareUpstream)
	runGitTest(t, work, "remote", "add", "calvin", bareFork)
	runGitTest(t, work, "push", "-u", "origin", "main")

	branch := "2026-12-10-feature-push"
	runGitTest(t, work, "checkout", "-b", branch, "--track", "origin/main")
	if err := os.WriteFile(filepath.Join(work, "feat.txt"), []byte("v1\n"), 0644); err != nil {
		t.Fatal(err)
	}
	runGitTest(t, work, "add", ".")
	runGitTest(t, work, "commit", "-m", "feat: add v1")
	head1 := runGitTest(t, work, "rev-parse", "HEAD")

	stateDir := filepath.Join(tmp, "state")
	mgr, err := NewManager(stateDir, nil, nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	mgr.allowLocalRemotes = true
	mgr.ghRunner = func(ctx context.Context, repoDir string, args ...string) ([]byte, error) {
		return nil, errors.New("gh disabled in test")
	}

	reg, err := mgr.Register(ctx, work, branch, "origin/main")
	if err != nil {
		t.Fatal(err)
	}

	// 1. Legacy Push without approvals must fail with ErrNotAllApproved.
	if _, err := mgr.Push(ctx, reg.ID, head1); !errors.Is(err, ErrNotAllApproved) {
		t.Fatalf("legacy Push unapproved = %v, want ErrNotAllApproved", err)
	}

	// 2. Wrong ExpectedHeadSHA must fail with ErrHeadMoved.
	if _, err := mgr.PushWithOptions(ctx, reg.ID, PushOptions{
		ExpectedHeadSHA: "deadbeef",
		Remote:          "calvin",
		AllowUnapproved: true,
	}); !errors.Is(err, ErrHeadMoved) {
		t.Fatalf("Push with stale head = %v, want ErrHeadMoved", err)
	}

	// 3. Flag-injection remote branch name must fail with ErrInvalidBranchName.
	if _, err := mgr.PushWithOptions(ctx, reg.ID, PushOptions{
		ExpectedHeadSHA: head1,
		Remote:          "calvin",
		RemoteBranch:    "--delete",
		AllowUnapproved: true,
	}); !errors.Is(err, ErrInvalidBranchName) {
		t.Fatalf("Push with --delete branch = %v, want ErrInvalidBranchName", err)
	}

	// 4. New branch push to fork remote `calvin` with ApproveAll succeeds and sets upstream.
	res1, err := mgr.PushWithOptions(ctx, reg.ID, PushOptions{
		ExpectedHeadSHA: head1,
		Remote:          "calvin",
		ApproveAll:      true,
		AllowUnapproved: true,
	})
	if err != nil {
		t.Fatalf("first push failed: %v", err)
	}
	if res1.Status != "pushed" || res1.Remote != "calvin" || res1.RemoteBranch != branch || res1.ForceWithLease {
		t.Fatalf("unexpected res1: %+v", res1)
	}
	if got := runGitTest(t, bareFork, "rev-parse", "refs/heads/"+branch); got != head1 {
		t.Fatalf("fork ref = %s, want %s", got, head1)
	}
	if got := runGitTest(t, work, "config", "--get", "branch."+branch+".remote"); got != "calvin" {
		t.Fatalf("branch upstream remote = %q, want calvin", got)
	}

	// Verify ListReviews exposes LastPushedSHA matching HeadSHA and Approved==1.
	summaries, err := mgr.ListReviews(ctx)
	if err != nil || len(summaries) != 1 {
		t.Fatalf("ListReviews = %+v, err=%v", summaries, err)
	}
	if summaries[0].LastPushedSHA != head1 || summaries[0].LastPushedRemote != "calvin" || summaries[0].Approved != 1 {
		t.Fatalf("unexpected summary after push: %+v", summaries[0])
	}

	// 5. Re-pushing identical HEAD returns status="up_to_date".
	resUpToDate, err := mgr.PushWithOptions(ctx, reg.ID, PushOptions{
		ExpectedHeadSHA: head1,
		Remote:          "calvin",
		AllowUnapproved: true,
	})
	if err != nil {
		t.Fatalf("up-to-date push failed: %v", err)
	}
	if resUpToDate.Status != "up_to_date" {
		t.Fatalf("Status = %q, want up_to_date", resUpToDate.Status)
	}

	// 6. Fast-forward commit pushes cleanly without force-with-lease.
	if err := os.WriteFile(filepath.Join(work, "feat.txt"), []byte("v2\n"), 0644); err != nil {
		t.Fatal(err)
	}
	runGitTest(t, work, "add", ".")
	runGitTest(t, work, "commit", "-m", "feat: add v2")
	head2 := runGitTest(t, work, "rev-parse", "HEAD")

	stFF, err := mgr.GetPushStatus(ctx, reg.ID, PushStatusOptions{Remote: "calvin", Refresh: true})
	if err != nil {
		t.Fatal(err)
	}
	if stFF.Remotes[0].PushKind != "fast_forward" || stFF.Remotes[0].Ahead != 1 {
		t.Fatalf("expected fast_forward ahead=1, got %+v", stFF.Remotes[0])
	}
	resFF, err := mgr.PushWithOptions(ctx, reg.ID, PushOptions{
		ExpectedHeadSHA: head2,
		Remote:          "calvin",
		AllowUnapproved: true,
	})
	if err != nil {
		t.Fatalf("fast-forward push failed: %v", err)
	}
	if resFF.ForceWithLease || resFF.Status != "pushed" {
		t.Fatalf("unexpected resFF: %+v", resFF)
	}

	// 7. Amend HEAD -> diverged history requires ForceWithLease=true.
	if err := os.WriteFile(filepath.Join(work, "feat.txt"), []byte("v2-amended\n"), 0644); err != nil {
		t.Fatal(err)
	}
	runGitTest(t, work, "add", ".")
	runGitTest(t, work, "commit", "--amend", "-m", "feat: add v2 amended")
	head3 := runGitTest(t, work, "rev-parse", "HEAD")

	if _, err := mgr.PushWithOptions(ctx, reg.ID, PushOptions{
		ExpectedHeadSHA: head3,
		Remote:          "calvin",
		AllowUnapproved: true,
		ForceWithLease:  false,
	}); !errors.Is(err, ErrForcePushRequired) {
		t.Fatalf("diverged push without ForceWithLease = %v, want ErrForcePushRequired", err)
	}

	// Stale ExpectedRemoteSHA must be rejected by git's --force-with-lease!
	if _, err := mgr.PushWithOptions(ctx, reg.ID, PushOptions{
		ExpectedHeadSHA:   head3,
		Remote:            "calvin",
		AllowUnapproved:   true,
		ForceWithLease:    true,
		ExpectedRemoteSHA: head1, // stale: remote is actually at head2!
	}); err == nil {
		t.Fatalf("expected --force-with-lease mismatch to fail, but succeeded")
	}

	// Exact ExpectedRemoteSHA (head2) succeeds!
	resForce, err := mgr.PushWithOptions(ctx, reg.ID, PushOptions{
		ExpectedHeadSHA:   head3,
		Remote:            "calvin",
		AllowUnapproved:   true,
		ForceWithLease:    true,
		ExpectedRemoteSHA: head2,
	})
	if err != nil {
		t.Fatalf("force-with-lease push failed: %v", err)
	}
	if !resForce.ForceWithLease || resForce.PreviousRemoteSHA != head2 {
		t.Fatalf("unexpected resForce: %+v", resForce)
	}
	if got := runGitTest(t, bareFork, "rev-parse", "refs/heads/"+branch); got != head3 {
		t.Fatalf("fork ref after force push = %s, want %s", got, head3)
	}

	// 8. Marking a commit rejected refuses push unless AllowRejected=true.
	if _, err := mgr.Decide(ctx, reg.ID, "op-reject", head3, "no", 1, 0); err != nil {
		t.Fatal(err)
	}
	if _, err := mgr.PushWithOptions(ctx, reg.ID, PushOptions{
		ExpectedHeadSHA: head3,
		Remote:          "calvin",
		AllowUnapproved: true,
	}); !errors.Is(err, ErrRejectedCommits) {
		t.Fatalf("push with rejected commit = %v, want ErrRejectedCommits", err)
	}
}

func TestPushHostAllowlistAndSensitiveEnforcement(t *testing.T) {
	ctx := context.Background()
	tmp := t.TempDir()
	repo := filepath.Join(tmp, "repo")
	if err := os.MkdirAll(repo, 0755); err != nil {
		t.Fatal(err)
	}
	runGitTest(t, repo, "init", "-b", "main")
	if err := os.WriteFile(filepath.Join(repo, "f.txt"), []byte("hi\n"), 0644); err != nil {
		t.Fatal(err)
	}
	runGitTest(t, repo, "add", ".")
	runGitTest(t, repo, "commit", "-m", "init")
	runGitTest(t, repo, "remote", "add", "evil", "git@evil.example.com:user/repo.git")
	runGitTest(t, repo, "checkout", "-b", "feat")
	if err := os.WriteFile(filepath.Join(repo, "f.txt"), []byte("hi2\n"), 0644); err != nil {
		t.Fatal(err)
	}
	runGitTest(t, repo, "add", ".")
	runGitTest(t, repo, "commit", "-m", "feat")
	head := runGitTest(t, repo, "rev-parse", "HEAD")

	mgr, err := NewManager(filepath.Join(tmp, "state"), nil, nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	mgr.ghRunner = func(ctx context.Context, repoDir string, args ...string) ([]byte, error) {
		return nil, errors.New("disabled")
	}
	reg, err := mgr.Register(ctx, repo, "feat", "main")
	if err != nil {
		t.Fatal(err)
	}

	if _, err := mgr.PushWithOptions(ctx, reg.ID, PushOptions{
		ExpectedHeadSHA: head,
		Remote:          "evil",
		AllowUnapproved: true,
	}); !errors.Is(err, outbound.ErrPushHostDenied) {
		t.Fatalf("push to disallowed host = %v, want ErrPushHostDenied", err)
	}

	// Sensitive repo must refuse push-status and push.
	sensMgr, err := NewManager(filepath.Join(tmp, "state2"), nil, []string{repo}, nil)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := sensMgr.Register(ctx, repo, "feat", "main"); !errors.Is(err, ErrSensitiveRefused) {
		t.Fatalf("register sensitive repo = %v, want ErrSensitiveRefused", err)
	}
}

func TestCreatePullRequestWithMockGH(t *testing.T) {
	ctx := context.Background()
	tmp := t.TempDir()
	repo := filepath.Join(tmp, "utreexod-pruned")
	if err := os.MkdirAll(repo, 0755); err != nil {
		t.Fatal(err)
	}
	runGitTest(t, repo, "init", "-b", "main")
	if err := os.WriteFile(filepath.Join(repo, "a.go"), []byte("package a\n"), 0644); err != nil {
		t.Fatal(err)
	}
	runGitTest(t, repo, "add", ".")
	runGitTest(t, repo, "commit", "-m", "init")
	runGitTest(t, repo, "remote", "add", "origin", "git@github.com:utreexo/utreexod.git")
	runGitTest(t, repo, "remote", "add", "calvin", "git@github.com:kcalvinalvin/utreexod.git")
	runGitTest(t, repo, "update-ref", "refs/remotes/origin/main", "HEAD")

	branch := "2026-12-08-fix-flatutreexo-pruned-bugs"
	runGitTest(t, repo, "checkout", "-b", branch, "--track", "origin/main")
	if err := os.WriteFile(filepath.Join(repo, "fix.go"), []byte("package a\n"), 0644); err != nil {
		t.Fatal(err)
	}
	runGitTest(t, repo, "add", ".")
	runGitTest(t, repo, "commit", "-m", "indexers: fix pruned flat index")
	head := runGitTest(t, repo, "rev-parse", "HEAD")
	// Simulate local remote-tracking ref (as if already pushed to calvin).
	runGitTest(t, repo, "update-ref", "refs/remotes/calvin/"+branch, head)

	var capturedCreateArgs []string
	prCreated := false
	remotePushed := false

	mgr, err := NewManager(filepath.Join(tmp, "state"), nil, nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	mgr.gitNetworkRunner = func(ctx context.Context, repoDir string, args ...string) (string, error) {
		if len(args) >= 1 && args[0] == "ls-remote" {
			if !remotePushed {
				return "", nil
			}
			return head + "\trefs/heads/" + branch, nil
		}
		return "", errors.New("unexpected git network call: " + strings.Join(args, " "))
	}
	mgr.ghRunner = func(ctx context.Context, repoDir string, args ...string) ([]byte, error) {
		if len(args) >= 2 && args[0] == "auth" && args[1] == "status" {
			return []byte("github.com\n  ✓ Logged in to github.com account kcalvinalvin\n"), nil
		}
		if len(args) >= 2 && args[0] == "pr" && args[1] == "list" {
			if !prCreated {
				return []byte("[]"), nil
			}
			b, _ := json.Marshal([]map[string]any{{
				"number":      470,
				"title":       "indexers: fix pruned flat index",
				"url":         "https://github.com/utreexo/utreexod/pull/470",
				"state":       "OPEN",
				"isDraft":     true,
				"baseRefName": "main",
				"headRefName": branch,
			}})
			return b, nil
		}
		if len(args) >= 2 && args[0] == "pr" && args[1] == "create" {
			capturedCreateArgs = append([]string(nil), args...)
			prCreated = true
			return []byte("https://github.com/utreexo/utreexod/pull/470\n"), nil
		}
		if len(args) >= 2 && args[0] == "pr" && args[1] == "view" {
			b, _ := json.Marshal(map[string]any{
				"number":      470,
				"title":       "indexers: fix pruned flat index",
				"url":         "https://github.com/utreexo/utreexod/pull/470",
				"state":       "OPEN",
				"isDraft":     true,
				"baseRefName": "main",
				"headRefName": branch,
			})
			return b, nil
		}
		return nil, errors.New("unexpected gh args: " + strings.Join(args, " "))
	}

	reg, err := mgr.Register(ctx, repo, branch, "origin/main")
	if err != nil {
		t.Fatal(err)
	}

	// Before the branch exists on the remote, CreatePullRequest must refuse with ErrPRBranchNotPushed.
	if _, err := mgr.CreatePullRequest(ctx, reg.ID, CreatePRRequest{
		Remote: "calvin",
		Title:  "should fail before push",
	}); !errors.Is(err, ErrPRBranchNotPushed) {
		t.Fatalf("CreatePullRequest before push = %v, want ErrPRBranchNotPushed", err)
	}

	// Simulate branch pushed to calvin remote.
	remotePushed = true

	pr, err := mgr.CreatePullRequest(ctx, reg.ID, CreatePRRequest{
		Remote:     "calvin",
		BaseRepo:   "utreexo/utreexod",
		BaseBranch: "main",
		Title:      "indexers: fix pruned flat index",
		Body:       "Fixes pruned bugs",
		Draft:      true,
	})
	if err != nil {
		t.Fatalf("CreatePullRequest failed: %v", err)
	}
	if pr.Number != 470 || pr.URL != "https://github.com/utreexo/utreexod/pull/470" || !pr.IsDraft {
		t.Fatalf("unexpected PR: %+v", pr)
	}

	joined := strings.Join(capturedCreateArgs, " ")
	for _, want := range []string{
		"--repo=utreexo/utreexod",
		"--base=main",
		"--head=kcalvinalvin:" + branch,
		"--draft",
	} {
		if !strings.Contains(joined, want) {
			t.Fatalf("gh pr create args %q missing %q", joined, want)
		}
	}

	// Second call is idempotent and returns existing open PR without re-creating.
	capturedCreateArgs = nil
	pr2, err := mgr.CreatePullRequest(ctx, reg.ID, CreatePRRequest{
		Remote: "calvin",
		Title:  "should not recreate",
	})
	if err != nil {
		t.Fatalf("second CreatePullRequest failed: %v", err)
	}
	if pr2.Number != 470 || len(capturedCreateArgs) != 0 {
		t.Fatalf("expected idempotent return of PR #470, got pr2=%+v createArgs=%v", pr2, capturedCreateArgs)
	}

	// Verify ListReviews exposes PR #470.
	summaries, err := mgr.ListReviews(ctx)
	if err != nil || len(summaries) != 1 {
		t.Fatalf("ListReviews failed: %v", err)
	}
	if summaries[0].PRNumber != 470 || summaries[0].PRURL != pr.URL {
		t.Fatalf("ListReviews missing PR metadata: %+v", summaries[0])
	}
}

func TestAuditRegressionsApproveAllPRPreservationAndHardening(t *testing.T) {
	ctx := context.Background()
	tmp := t.TempDir()

	bareFork := filepath.Join(tmp, "fork.git")
	work := filepath.Join(tmp, "work")
	if err := os.MkdirAll(bareFork, 0755); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(work, 0755); err != nil {
		t.Fatal(err)
	}
	runGitTest(t, bareFork, "init", "--bare", "-b", "main")
	runGitTest(t, work, "init", "-b", "main")
	if err := os.WriteFile(filepath.Join(work, "a.txt"), []byte("base\n"), 0644); err != nil {
		t.Fatal(err)
	}
	runGitTest(t, work, "add", ".")
	runGitTest(t, work, "commit", "-m", "base")
	runGitTest(t, work, "remote", "add", "origin", "git@github.com:utreexo/utreexod.git")
	runGitTest(t, work, "remote", "add", "calvin", bareFork)
	runGitTest(t, work, "update-ref", "refs/remotes/origin/main", "HEAD")
	runGitTest(t, work, "symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/main")

	branch := "2026-12-10-audit-test"
	runGitTest(t, work, "checkout", "-b", branch, "--track", "origin/main")
	if err := os.WriteFile(filepath.Join(work, "b.txt"), []byte("v1\n"), 0644); err != nil {
		t.Fatal(err)
	}
	runGitTest(t, work, "add", ".")
	runGitTest(t, work, "commit", "-m", "v1")
	head1 := runGitTest(t, work, "rev-parse", "HEAD")

	mgr, err := NewManager(filepath.Join(tmp, "state"), nil, nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	mgr.allowLocalRemotes = true
	mgr.ghRunner = func(ctx context.Context, repoDir string, args ...string) ([]byte, error) {
		return nil, errors.New("gh unavailable")
	}

	// 1. Register with baseRef="origin/HEAD" -> UpstreamBaseBranch must resolve to "main", not "HEAD".
	reg, err := mgr.Register(ctx, work, branch, "origin/HEAD")
	if err != nil {
		t.Fatal(err)
	}
	st0, err := mgr.GetPushStatus(ctx, reg.ID, PushStatusOptions{Remote: "calvin", Refresh: true})
	if err != nil {
		t.Fatal(err)
	}
	if st0.UpstreamBaseBranch != "main" {
		t.Fatalf("UpstreamBaseBranch for origin/HEAD = %q, want main", st0.UpstreamBaseBranch)
	}
	if !st0.DefaultSetUpstream {
		t.Fatalf("expected DefaultSetUpstream=true for feature branch tracking origin/main")
	}

	// 2. GetPushStatus must reject invalid remoteBranch names.
	if _, err := mgr.GetPushStatus(ctx, reg.ID, PushStatusOptions{Remote: "calvin", RemoteBranch: "--evil"}); !errors.Is(err, ErrInvalidBranchName) {
		t.Fatalf("GetPushStatus(--evil) = %v, want ErrInvalidBranchName", err)
	}

	// 3. Push v1 cleanly, then persist a known PR on the record.
	if _, err := mgr.PushWithOptions(ctx, reg.ID, PushOptions{
		ExpectedHeadSHA: head1,
		Remote:          "calvin",
		AllowUnapproved: true,
	}); err != nil {
		t.Fatalf("push v1 failed: %v", err)
	}
	mgr.mu.Lock()
	rec, _ := mgr.getPushRecordLocked(reg.ID)
	rec.PullRequest = &PullRequestInfo{Number: 555, Title: "Existing PR", URL: "https://github.com/utreexo/utreexod/pull/555", State: "OPEN"}
	_ = mgr.savePushRecordLocked(rec)
	mgr.mu.Unlock()

	// 4. Amend commit so remote diverges -> Push with ApproveAll=true & ForceWithLease=false MUST fail
	// AND MUST NOT have marked the commit approved!
	if err := os.WriteFile(filepath.Join(work, "b.txt"), []byte("v1-amended\n"), 0644); err != nil {
		t.Fatal(err)
	}
	runGitTest(t, work, "add", ".")
	runGitTest(t, work, "commit", "--amend", "-m", "v1 amended")
	head2 := runGitTest(t, work, "rev-parse", "HEAD")

	if _, err := mgr.PushWithOptions(ctx, reg.ID, PushOptions{
		ExpectedHeadSHA: head2,
		Remote:          "calvin",
		ApproveAll:      true,
		AllowUnapproved: true,
		ForceWithLease:  false,
	}); !errors.Is(err, ErrForcePushRequired) {
		t.Fatalf("expected ErrForcePushRequired, got %v", err)
	}
	stAfterFail, err := mgr.GetPushStatus(ctx, reg.ID, PushStatusOptions{Remote: "calvin", Refresh: false})
	if err != nil {
		t.Fatal(err)
	}
	if stAfterFail.Approved != 0 || stAfterFail.Pending != 1 {
		t.Fatalf("ApproveAll leaked approval on failed push: approved=%d pending=%d", stAfterFail.Approved, stAfterFail.Pending)
	}

	// 5. Re-push with ForceWithLease=true while gh fails -> must preserve existing PR #555!
	res2, err := mgr.PushWithOptions(ctx, reg.ID, PushOptions{
		ExpectedHeadSHA:   head2,
		Remote:            "calvin",
		ApproveAll:        true,
		AllowUnapproved:   true,
		ForceWithLease:    true,
		ExpectedRemoteSHA: head1,
	})
	if err != nil {
		t.Fatalf("force-with-lease re-push failed: %v", err)
	}
	if res2.PullRequest == nil || res2.PullRequest.Number != 555 {
		t.Fatalf("expected existing PR #555 preserved across re-push, got %+v", res2.PullRequest)
	}
	stAfterOK, err := mgr.GetPushStatus(ctx, reg.ID, PushStatusOptions{Remote: "calvin", Refresh: false})
	if err != nil {
		t.Fatal(err)
	}
	if stAfterOK.Approved != 1 || stAfterOK.Pending != 0 {
		t.Fatalf("expected commit approved after successful push, got approved=%d pending=%d", stAfterOK.Approved, stAfterOK.Pending)
	}

	// 6. isValidGitHubSlug rejects leading dash and invalid chars.
	for _, bad := range []string{"-evil/repo", "owner/-repo", "owner/repo;rm", "owner/repo/extra", ""} {
		if isValidGitHubSlug(bad) {
			t.Fatalf("isValidGitHubSlug(%q) = true, want false", bad)
		}
	}
	if !isValidGitHubSlug("utreexo/utreexod") || !isValidGitHubSlug("kcalvinalvin/btc.d_1-2") {
		t.Fatalf("expected valid GitHub slugs to pass")
	}
}
