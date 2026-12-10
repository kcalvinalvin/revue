package api_test

import (
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"

	"github.com/kcalvinalvin/revue/server/internal/agentedit"
	"github.com/kcalvinalvin/revue/server/internal/api"
	"github.com/kcalvinalvin/revue/server/internal/review"
)

func runGitAPI(t *testing.T, dir string, args ...string) string {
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
		t.Fatalf("git %v failed: %v\n%s", args, err, string(out))
	}
	return strings.TrimSpace(string(out))
}

func TestPushStatusAndUnregisterHTTP(t *testing.T) {
	ctx := context.Background()
	tmp := t.TempDir()
	repo := filepath.Join(tmp, "utreexod-pruned")
	if err := os.MkdirAll(repo, 0755); err != nil {
		t.Fatal(err)
	}
	runGitAPI(t, repo, "init", "-b", "main")
	if err := os.WriteFile(filepath.Join(repo, "a.go"), []byte("package a\n"), 0644); err != nil {
		t.Fatal(err)
	}
	runGitAPI(t, repo, "add", ".")
	runGitAPI(t, repo, "commit", "-m", "initial")
	runGitAPI(t, repo, "remote", "add", "origin", "git@github.com:utreexo/utreexod.git")
	runGitAPI(t, repo, "remote", "add", "calvin", "git@github.com:kcalvinalvin/utreexod.git")
	runGitAPI(t, repo, "update-ref", "refs/remotes/origin/main", "HEAD")

	branch := "2026-12-08-fix-pruned"
	runGitAPI(t, repo, "checkout", "-b", branch, "--track", "origin/main")
	if err := os.WriteFile(filepath.Join(repo, "fix.go"), []byte("package a\n"), 0644); err != nil {
		t.Fatal(err)
	}
	runGitAPI(t, repo, "add", ".")
	runGitAPI(t, repo, "commit", "-m", "fix pruned bug")
	head := runGitAPI(t, repo, "rev-parse", "HEAD")

	mgr, err := review.NewManager(filepath.Join(tmp, "state"), nil, nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	reg, err := mgr.Register(ctx, repo, branch, "origin/main")
	if err != nil {
		t.Fatal(err)
	}

	agentMgr, err := agentedit.NewManager(agentedit.Config{
		StateDir: filepath.Join(tmp, "state"),
		Reviews:  mgr,
	})
	if err != nil {
		t.Fatal(err)
	}
	defer agentMgr.Shutdown(ctx)

	srv := api.NewServer(api.Config{Reviews: mgr, AgentEdits: agentMgr})
	ts := httptest.NewServer(srv)
	defer ts.Close()

	// Invalid remoteBranch query param -> 400 Bad Request.
	badResp, err := http.Get(ts.URL + "/v1/reviews/" + reg.ID + "/push-status?refresh=false&remoteBranch=--evil")
	if err != nil {
		t.Fatal(err)
	}
	badResp.Body.Close()
	if badResp.StatusCode != http.StatusBadRequest {
		t.Fatalf("invalid remoteBranch status = %d, want 400", badResp.StatusCode)
	}

	// Checkout lock held by an active edit/session -> push-status reports activeAgentEdits=1 and POST /push returns 409.
	releaseLock, err := agentMgr.AcquireCheckoutLock(repo, "test-edit")
	if err != nil {
		t.Fatal(err)
	}
	lockedStatusResp, err := http.Get(ts.URL + "/v1/reviews/" + reg.ID + "/push-status?refresh=false")
	if err != nil {
		t.Fatal(err)
	}
	var lockedSt review.PushStatus
	if err := json.NewDecoder(lockedStatusResp.Body).Decode(&lockedSt); err != nil {
		t.Fatal(err)
	}
	lockedStatusResp.Body.Close()
	if lockedSt.ActiveAgentEdits != 1 {
		t.Fatalf("locked ActiveAgentEdits = %d, want 1", lockedSt.ActiveAgentEdits)
	}
	lockedPushBody, _ := json.Marshal(review.PushOptions{
		ExpectedHeadSHA: head,
		Remote:          "calvin",
		AllowUnapproved: true,
	})
	lockedPushResp, err := http.Post(ts.URL+"/v1/reviews/"+reg.ID+"/push", "application/json", bytes.NewReader(lockedPushBody))
	if err != nil {
		t.Fatal(err)
	}
	lockedPushResp.Body.Close()
	if lockedPushResp.StatusCode != http.StatusConflict {
		t.Fatalf("push while checkout locked status = %d, want 409", lockedPushResp.StatusCode)
	}
	releaseLock()

	// GET /v1/reviews/{id}/push-status?refresh=false
	resp, err := http.Get(ts.URL + "/v1/reviews/" + reg.ID + "/push-status?refresh=false")
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("push-status HTTP %d", resp.StatusCode)
	}
	var st review.PushStatus
	if err := json.NewDecoder(resp.Body).Decode(&st); err != nil {
		t.Fatal(err)
	}
	if st.HeadSHA != head || st.CommitCount != 1 || len(st.Remotes) != 2 {
		t.Fatalf("unexpected push status: %+v", st)
	}

	// POST /v1/reviews/{id}/push with wrong HEAD -> 409 Conflict.
	body, _ := json.Marshal(review.PushOptions{
		ExpectedHeadSHA: "0000000000000000000000000000000000000000",
		Remote:          "calvin",
		AllowUnapproved: true,
	})
	resp2, err := http.Post(ts.URL+"/v1/reviews/"+reg.ID+"/push", "application/json", bytes.NewReader(body))
	if err != nil {
		t.Fatal(err)
	}
	resp2.Body.Close()
	if resp2.StatusCode != http.StatusConflict {
		t.Fatalf("stale head push status = %d, want 409", resp2.StatusCode)
	}

	// DELETE /v1/reviews/{id} unregisters from inbox.
	delReq, _ := http.NewRequest(http.MethodDelete, ts.URL+"/v1/reviews/"+reg.ID, nil)
	delResp, err := http.DefaultClient.Do(delReq)
	if err != nil {
		t.Fatal(err)
	}
	delResp.Body.Close()
	if delResp.StatusCode != http.StatusOK {
		t.Fatalf("DELETE review status = %d, want 200", delResp.StatusCode)
	}
	list, err := mgr.ListReviews(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if len(list) != 0 {
		t.Fatalf("expected 0 reviews after unregister, got %d", len(list))
	}
}
