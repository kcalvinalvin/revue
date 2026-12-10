package api

import (
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/kcalvinalvin/revue/server/internal/agentedit"
	"github.com/kcalvinalvin/revue/server/internal/review"
)

func TestWorkSessionHTTPEndpoints(t *testing.T) {
	scanRoot := t.TempDir()
	repoDir := filepath.Join(scanRoot, "revue-demo")
	if err := os.MkdirAll(repoDir, 0755); err != nil {
		t.Fatal(err)
	}
	runGitTest(t, repoDir, "init", "-b", "main")
	if err := os.WriteFile(filepath.Join(repoDir, "main.go"), []byte("package main\n"), 0644); err != nil {
		t.Fatal(err)
	}
	runGitTest(t, repoDir, "add", "main.go")
	runGitTest(t, repoDir, "commit", "-m", "init")

	stateDir := t.TempDir()
	revMgr, err := review.NewManager(stateDir, []string{scanRoot}, nil, nil)
	if err != nil {
		t.Fatal(err)
	}

	editMgr, err := agentedit.NewManager(agentedit.Config{
		StateDir:       stateDir,
		Reviews:        revMgr,
		DefaultBackend: "agy",
		Runner: apiMockRunner{fn: func(ctx context.Context, req agentedit.RunRequest) (agentedit.RunResult, error) {
			if err := os.WriteFile(filepath.Join(req.Workdir, "feature.go"), []byte("package main\n\nfunc Feature() {}\n"), 0644); err != nil {
				return agentedit.RunResult{}, err
			}
			return agentedit.RunResult{Summary: "Added Feature()", Response: "Added `Feature()` in `feature.go`."}, nil
		}},
	})
	if err != nil {
		t.Fatal(err)
	}
	defer editMgr.Shutdown(context.Background())

	srv := NewServer(Config{
		Reviews:    revMgr,
		AgentEdits: editMgr,
	})
	ts := httptest.NewServer(srv)
	defer ts.Close()

	// 1. GET /v1/repos
	resp, err := http.Get(ts.URL + "/v1/repos")
	if err != nil {
		t.Fatal(err)
	}
	var reposResp struct {
		Repos []review.RepoInfo `json:"repos"`
	}
	if err := json.NewDecoder(resp.Body).Decode(&reposResp); err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusOK || len(reposResp.Repos) != 1 {
		t.Fatalf("GET /v1/repos status=%d repos=%+v", resp.StatusCode, reposResp.Repos)
	}

	// 2. GET /v1/repos/refs
	resp, err = http.Get(ts.URL + "/v1/repos/refs?repoPath=" + repoDir)
	if err != nil {
		t.Fatal(err)
	}
	var refsResp struct {
		DefaultBaseRef string   `json:"defaultBaseRef"`
		Refs           []string `json:"refs"`
	}
	if err := json.NewDecoder(resp.Body).Decode(&refsResp); err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusOK || refsResp.DefaultBaseRef != "main" {
		t.Fatalf("GET /v1/repos/refs status=%d resp=%+v", resp.StatusCode, refsResp)
	}

	// 3. Reject repo outside scanRoots and symlinks escaping scanRoots with 403.
	outside := t.TempDir()
	runGitTest(t, outside, "init", "-b", "main")
	if err := os.WriteFile(filepath.Join(outside, "secret.txt"), []byte("secret\n"), 0644); err != nil {
		t.Fatal(err)
	}
	runGitTest(t, outside, "add", "secret.txt")
	runGitTest(t, outside, "commit", "-m", "outside init")

	resp, err = http.Get(ts.URL + "/v1/repos/refs?repoPath=" + outside)
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusForbidden {
		t.Fatalf("expected 403 for outside repoPath, got %d", resp.StatusCode)
	}

	escapeLink := filepath.Join(scanRoot, "escape-link")
	if err := os.Symlink(outside, escapeLink); err != nil {
		t.Fatal(err)
	}
	resp, err = http.Get(ts.URL + "/v1/repos/refs?repoPath=" + escapeLink)
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusForbidden {
		t.Fatalf("expected 403 for symlink escaping scanRoots, got %d", resp.StatusCode)
	}

	// 4. Pause queue, create 2 sessions, reorder, edit, then resume.
	postJSON := func(method, path string, body any) *http.Response {
		b, _ := json.Marshal(body)
		req, err := http.NewRequest(method, ts.URL+path, bytes.NewReader(b))
		if err != nil {
			t.Fatal(err)
		}
		req.Header.Set("Content-Type", "application/json")
		res, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		return res
	}

	res := postJSON("POST", "/v1/sessions/queue/pause", map[string]any{"paused": true})
	res.Body.Close()
	if res.StatusCode != http.StatusOK {
		t.Fatalf("pause status=%d", res.StatusCode)
	}

	res = postJSON("POST", "/v1/sessions", map[string]any{
		"repoPath": repoDir,
		"prompt":   "Build feature A",
		"branch":   "feat/a",
	})
	var s1 agentedit.WorkSession
	if err := json.NewDecoder(res.Body).Decode(&s1); err != nil {
		t.Fatal(err)
	}
	res.Body.Close()
	if res.StatusCode != http.StatusAccepted || s1.Status != "queued" {
		t.Fatalf("create s1 status=%d session=%+v", res.StatusCode, s1)
	}

	res = postJSON("PATCH", "/v1/sessions/"+s1.ID, map[string]any{
		"title":  "Feature A Polished",
		"prompt": "Build feature A with tests",
	})
	if err := json.NewDecoder(res.Body).Decode(&s1); err != nil {
		t.Fatal(err)
	}
	res.Body.Close()
	if res.StatusCode != http.StatusOK || s1.Title != "Feature A Polished" {
		t.Fatalf("patch s1 status=%d title=%q", res.StatusCode, s1.Title)
	}

	// Resume queue and poll GET /v1/sessions/{id} until completed.
	res = postJSON("POST", "/v1/sessions/queue/pause", map[string]any{"paused": false})
	res.Body.Close()
	if res.StatusCode != http.StatusOK {
		t.Fatalf("resume status=%d", res.StatusCode)
	}

	deadline := time.Now().Add(8 * time.Second)
	for time.Now().Before(deadline) {
		g, err := http.Get(ts.URL + "/v1/sessions/" + s1.ID)
		if err != nil {
			t.Fatal(err)
		}
		_ = json.NewDecoder(g.Body).Decode(&s1)
		g.Body.Close()
		if s1.Status == "completed" {
			break
		}
		time.Sleep(30 * time.Millisecond)
	}
	if s1.Status != "completed" || s1.CommitCount != 1 || s1.ReviewID == "" {
		t.Fatalf("expected s1 completed with 1 commit & reviewId, got %+v", s1)
	}

	// Settle via HTTP.
	res = postJSON("POST", "/v1/sessions/"+s1.ID+"/settle", map[string]any{"settled": true})
	var settled agentedit.WorkSession
	_ = json.NewDecoder(res.Body).Decode(&settled)
	res.Body.Close()
	if res.StatusCode != http.StatusOK || !settled.Settled {
		t.Fatalf("settle status=%d settled=%v", res.StatusCode, settled.Settled)
	}
}
