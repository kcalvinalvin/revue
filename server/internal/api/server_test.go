package api

import (
	"bufio"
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
	"time"

	"github.com/kcalvinalvin/revue/server/internal/broker"
	"github.com/kcalvinalvin/revue/server/internal/diff"
	"github.com/kcalvinalvin/revue/server/internal/review"
	"github.com/kcalvinalvin/revue/server/internal/tunables"
)

func TestServerAuthAndCoreEndpoints(t *testing.T) {
	srv := NewServer(Config{
		AllowedTailscaleUser: "calvin@example.com",
		BearerToken:          "secret-token",
		Tunables:             tunables.Default(),
		Fixture: &diff.ReviewFixture{
			SchemaVersion: 1,
			RepoName:      "btcd",
			BaseSHA:       "aaaa",
			HeadSHA:       "bbbb",
		},
	})
	ts := httptest.NewServer(srv)
	defer ts.Close()

	// Wrong Tailscale user -> 403
	resp, err := http.Get(ts.URL + "/v1/ping")
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusForbidden {
		t.Fatalf("want 403 without Tailscale-User-Login, got %d", resp.StatusCode)
	}

	// Correct Tailscale user, missing token -> 401
	req, _ := http.NewRequest(http.MethodGet, ts.URL+"/v1/ping", nil)
	req.Header.Set("Tailscale-User-Login", "calvin@example.com")
	resp, err = http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("want 401 without bearer token, got %d", resp.StatusCode)
	}

	// Authorized tunables check (verify left rail default)
	req, _ = http.NewRequest(http.MethodGet, ts.URL+"/v1/tunables", nil)
	req.Header.Set("Tailscale-User-Login", "calvin@example.com")
	req.Header.Set("Authorization", "Bearer secret-token")
	resp, err = http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("want 200, got %d", resp.StatusCode)
	}
	if resp.Header.Get("Cache-Control") != "no-store" {
		t.Fatalf("missing Cache-Control: no-store")
	}
	var got tunables.Config
	if err := json.NewDecoder(resp.Body).Decode(&got); err != nil {
		t.Fatal(err)
	}
	if got.RailSide != "left" || got.FontFamily != "Iosevka Fixed" {
		t.Fatalf("unexpected tunables: %+v", got)
	}
}

func TestEventsSSEAndLongPollResume(t *testing.T) {
	srv := NewServer(Config{HeartbeatInterval: 50 * time.Millisecond})
	ts := httptest.NewServer(srv)
	defer ts.Close()

	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()

	// Test SSE backlog delivery + live push
	req, _ := http.NewRequestWithContext(ctx, http.MethodGet, ts.URL+"/v1/events?after=0", nil)
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()

	sc := bufio.NewScanner(resp.Body)
	var gotReady bool
	for sc.Scan() {
		line := sc.Text()
		if strings.HasPrefix(line, "event: server_ready") {
			gotReady = true
			break
		}
	}
	if !gotReady {
		t.Fatalf("did not receive initial server_ready SSE event")
	}

	ev2 := srv.Publish("ping_test", "hello")
	var gotPing bool
	for sc.Scan() {
		line := sc.Text()
		if strings.HasPrefix(line, "data: ") && strings.Contains(line, "hello") {
			gotPing = true
			break
		}
	}
	if !gotPing {
		t.Fatalf("did not receive published SSE event")
	}

	// Test long-polling fallback resuming after ev2.Seq
	go func() {
		time.Sleep(40 * time.Millisecond)
		srv.Publish("poll_test", "resumed")
	}()
	pollResp, err := http.Get(ts.URL + "/v1/events?mode=poll&timeoutMs=1000&after=" + string(rune('0'+ev2.Seq)))
	if err != nil {
		t.Fatal(err)
	}
	defer pollResp.Body.Close()
	var payload struct {
		Events []Event `json:"events"`
	}
	if err := json.NewDecoder(pollResp.Body).Decode(&payload); err != nil {
		t.Fatal(err)
	}
	if len(payload.Events) != 1 || payload.Events[0].Message != "resumed" {
		t.Fatalf("unexpected poll events: %+v", payload.Events)
	}
}

func TestStage2EndToEndRegisterReviewAskDecide(t *testing.T) {
	repo := t.TempDir()
	stateDir := t.TempDir()
	run := func(args ...string) string {
		t.Helper()
		cmd := exec.Command("git", append([]string{"-C", repo}, args...)...)
		cmd.Env = append(os.Environ(),
			"GIT_CONFIG_NOSYSTEM=1", "GIT_CONFIG_GLOBAL=/dev/null",
			"GIT_AUTHOR_NAME=Calvin", "GIT_AUTHOR_EMAIL=calvin@example.com",
			"GIT_COMMITTER_NAME=Calvin", "GIT_COMMITTER_EMAIL=calvin@example.com",
		)
		out, err := cmd.CombinedOutput()
		if err != nil {
			t.Fatalf("git %v: %v\n%s", args, err, out)
		}
		return strings.TrimSpace(string(out))
	}

	run("init", "-b", "main")
	if err := os.WriteFile(filepath.Join(repo, "go.mod"), []byte("module example.com/e2e\n\ngo 1.22\n"), 0644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(repo, "e2e.go"), []byte("package e2e\n\nfunc Helper() int { return 7 }\n"), 0644); err != nil {
		t.Fatal(err)
	}
	run("add", ".")
	run("commit", "-m", "base")
	baseSHA := run("rev-parse", "HEAD")

	run("checkout", "-b", "feat-lsp")
	if err := os.WriteFile(filepath.Join(repo, "e2e.go"), []byte("package e2e\n\nfunc Helper() int { return 7 }\nfunc Use() int { return Helper() }\n"), 0644); err != nil {
		t.Fatal(err)
	}
	run("add", ".")
	run("commit", "-m", "add Use")
	headSHA := run("rev-parse", "HEAD")

	mgr, err := review.NewManager(stateDir, nil, nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	b := broker.NewBroker(stateDir, "")
	defer b.Close()

	ts := httptest.NewServer(NewServer(Config{Reviews: mgr, Broker: b}))
	defer ts.Close()

	// 1. Register branch
	regBody, _ := json.Marshal(map[string]string{"repoPath": repo, "branch": "feat-lsp", "baseRef": baseSHA})
	resp, err := http.Post(ts.URL+"/v1/reviews/register", "application/json", bytes.NewReader(regBody))
	if err != nil || resp.StatusCode != 200 {
		t.Fatalf("register failed: err=%v resp=%v", err, resp)
	}
	var reg review.RegisteredReview
	_ = json.NewDecoder(resp.Body).Decode(&reg)
	resp.Body.Close()

	// 2. Load review detail
	resp, err = http.Get(ts.URL + "/v1/reviews/" + reg.ID)
	if err != nil || resp.StatusCode != 200 {
		t.Fatalf("get review failed: err=%v resp=%v", err, resp)
	}
	var detail review.ReviewDetail
	_ = json.NewDecoder(resp.Body).Decode(&detail)
	resp.Body.Close()
	if len(detail.Commits) != 1 || detail.Commits[0].SHA != headSHA {
		t.Fatalf("unexpected review detail: %+v", detail)
	}

	// 3. Live LSP peek for Helper() on line 4 char 25
	askBody, _ := json.Marshal(map[string]any{
		"kind": "peek", "sha": headSHA, "path": "e2e.go", "line": 4, "character": 25,
	})
	resp, err = http.Post(ts.URL+"/v1/reviews/"+reg.ID+"/ask", "application/json", bytes.NewReader(askBody))
	if err != nil || resp.StatusCode != 200 {
		t.Fatalf("ask peek failed: err=%v resp=%v", err, resp)
	}
	var peek broker.PeekResponse
	_ = json.NewDecoder(resp.Body).Decode(&peek)
	resp.Body.Close()
	if !peek.Found || peek.Definition == nil || peek.Definition.Line != 3 {
		t.Fatalf("unexpected live peek: %+v", peek)
	}

	// 4. Whole file read + sliced context read
	resp, err = http.Get(ts.URL + "/v1/reviews/" + reg.ID + "/file?sha=" + headSHA + "&path=e2e.go")
	if err != nil || resp.StatusCode != 200 {
		t.Fatalf("get file failed: err=%v resp=%v", err, resp)
	}
	var fc review.FileContent
	_ = json.NewDecoder(resp.Body).Decode(&fc)
	resp.Body.Close()
	if len(fc.Lines) != 4 || fc.TotalLines != 4 {
		t.Fatalf("want 4 lines & totalLines=4, got %d / %d", len(fc.Lines), fc.TotalLines)
	}

	resp, err = http.Get(ts.URL + "/v1/reviews/" + reg.ID + "/file?sha=" + headSHA + "&path=e2e.go&start=2&end=3")
	if err != nil || resp.StatusCode != 200 {
		t.Fatalf("get sliced file failed: err=%v resp=%v", err, resp)
	}
	var sliceFC review.FileContent
	_ = json.NewDecoder(resp.Body).Decode(&sliceFC)
	resp.Body.Close()
	if len(sliceFC.Lines) != 2 || sliceFC.TotalLines != 4 || sliceFC.StartLine != 2 || sliceFC.EndLine != 3 || sliceFC.Lines[0].NewNo != 2 || sliceFC.Lines[1].NewNo != 3 {
		t.Fatalf("unexpected sliced file payload: %+v", sliceFC)
	}

	resp, err = http.Get(ts.URL + "/v1/reviews/" + reg.ID + "/file?sha=" + headSHA + "&path=e2e.go&start=50&end=70")
	if err != nil || resp.StatusCode != 200 {
		t.Fatalf("get past-EOF slice failed: err=%v resp=%v", err, resp)
	}
	var eofFC review.FileContent
	_ = json.NewDecoder(resp.Body).Decode(&eofFC)
	resp.Body.Close()
	if len(eofFC.Lines) != 0 || eofFC.TotalLines != 4 {
		t.Fatalf("unexpected past-EOF slice payload: %+v", eofFC)
	}

	resp, err = http.Get(ts.URL + "/v1/reviews/" + reg.ID + "/file?sha=" + headSHA + "&path=e2e.go&start=4&end=2")
	if err != nil || resp.StatusCode != http.StatusBadRequest {
		t.Fatalf("expected 400 for end < start, got err=%v status=%v", err, resp.StatusCode)
	}
	resp.Body.Close()

	// 5. Decide yes
	decBody, _ := json.Marshal(map[string]any{"opId": "op-e2e-1", "sha": headSHA, "decision": "yes"})
	resp, err = http.Post(ts.URL+"/v1/reviews/"+reg.ID+"/decide", "application/json", bytes.NewReader(decBody))
	if err != nil || resp.StatusCode != 200 {
		t.Fatalf("decide failed: err=%v resp=%v", err, resp)
	}
	resp.Body.Close()

	// 6. Amend commit to address review, then test compare-targets & compare endpoints!
	if err := os.WriteFile(filepath.Join(repo, "e2e.go"), []byte("package e2e\n\nfunc Helper() int { return 7 }\nfunc Use() int { return Helper() + 1 }\n"), 0644); err != nil {
		t.Fatal(err)
	}
	run("add", ".")
	run("commit", "--amend", "-m", "add Use (addressed review)")
	amendedSHA := run("rev-parse", "HEAD")

	// Register with compareRef pointing to the original commit SHA
	regCmpBody, _ := json.Marshal(map[string]string{
		"repoPath": repo, "branch": "feat-lsp", "baseRef": baseSHA, "compareRef": headSHA,
	})
	resp, err = http.Post(ts.URL+"/v1/reviews/register", "application/json", bytes.NewReader(regCmpBody))
	if err != nil || resp.StatusCode != 200 {
		t.Fatalf("register with compareRef failed: err=%v resp=%v", err, resp)
	}
	var regCmp review.RegisteredReview
	_ = json.NewDecoder(resp.Body).Decode(&regCmp)
	resp.Body.Close()
	if regCmp.CompareRef != headSHA || regCmp.CompareSHA != headSHA {
		t.Fatalf("unexpected registered compareRef: %+v", regCmp)
	}

	// List compare targets
	resp, err = http.Get(ts.URL + "/v1/reviews/" + reg.ID + "/compare-targets")
	if err != nil || resp.StatusCode != 200 {
		t.Fatalf("compare-targets failed: err=%v resp=%v", err, resp)
	}
	if resp.Header.Get("Cache-Control") != "no-store" {
		t.Fatalf("missing Cache-Control: no-store on compare-targets")
	}
	var targetsResp review.CompareTargetsResponse
	_ = json.NewDecoder(resp.Body).Decode(&targetsResp)
	resp.Body.Close()
	if targetsResp.HeadSHA != amendedSHA || len(targetsResp.Targets) == 0 {
		t.Fatalf("unexpected compare-targets: %+v", targetsResp)
	}

	// Compare using default configured compareRef (no ?against param)
	resp, err = http.Get(ts.URL + "/v1/reviews/" + reg.ID + "/compare")
	if err != nil || resp.StatusCode != 200 {
		t.Fatalf("compare failed: err=%v resp=%v", err, resp)
	}
	var cmpResp review.ReviewCompareResponse
	_ = json.NewDecoder(resp.Body).Decode(&cmpResp)
	resp.Body.Close()
	if cmpResp.AgainstSHA != headSHA || cmpResp.HeadSHA != amendedSHA {
		t.Fatalf("unexpected compare SHAs: %+v", cmpResp)
	}
	if cmpResp.Summary.NetFiles != 1 || cmpResp.Summary.Reworked != 1 {
		t.Fatalf("unexpected compare summary: %+v", cmpResp.Summary)
	}

	// Invalid option-like ref must be rejected with 400
	resp, err = http.Get(ts.URL + "/v1/reviews/" + reg.ID + "/compare?against=--exec=bad")
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusBadRequest {
		t.Fatalf("want 400 for invalid against ref, got %d", resp.StatusCode)
	}
}

func TestServerCloseUnblocksSSEForGracefulShutdown(t *testing.T) {
	srv := NewServer(Config{HeartbeatInterval: 5 * time.Second})
	ts := httptest.NewUnstartedServer(srv)
	ts.Start()

	resp, err := http.Get(ts.URL + "/v1/events?after=0")
	if err != nil {
		t.Fatalf("open SSE: %v", err)
	}
	defer resp.Body.Close()

	// Closing srv must release the active SSE handler immediately so http.Server.Shutdown
	// does not hang waiting for open event streams on revued restart.
	srv.Close()
	shutdownCtx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	start := time.Now()
	if err := ts.Config.Shutdown(shutdownCtx); err != nil {
		t.Fatalf("http.Server.Shutdown blocked after srv.Close(): %v", err)
	}
	if elapsed := time.Since(start); elapsed > time.Second {
		t.Fatalf("expected prompt SSE shutdown, took %v", elapsed)
	}
}
