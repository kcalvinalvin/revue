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

	// 5. Model & effort round-trip on POST/PATCH /v1/sessions and follow-up turns, plus 400 on invalid effort.
	res = postJSON("POST", "/v1/sessions/queue/pause", map[string]any{"paused": true})
	res.Body.Close()

	res = postJSON("POST", "/v1/sessions", map[string]any{
		"repoPath": repoDir,
		"prompt":   "Bad effort check",
		"backend":  "agy",
		"model":    "gemini-4-neon",
		"effort":   "ludicrous",
	})
	res.Body.Close()
	if res.StatusCode != http.StatusBadRequest {
		t.Fatalf("expected 400 for invalid effort, got %d", res.StatusCode)
	}

	res = postJSON("POST", "/v1/sessions", map[string]any{
		"repoPath": repoDir,
		"prompt":   "Build with Neon XHigh",
		"backend":  "agy",
		"model":    "gemini-4-neon",
		"effort":   "xhigh",
	})
	var s2 agentedit.WorkSession
	if err := json.NewDecoder(res.Body).Decode(&s2); err != nil {
		t.Fatal(err)
	}
	res.Body.Close()
	if res.StatusCode != http.StatusAccepted || s2.Model != "gemini-4-neon" || s2.Effort != "xhigh" {
		t.Fatalf("create s2 with model/effort status=%d model=%q effort=%q", res.StatusCode, s2.Model, s2.Effort)
	}

	res = postJSON("PATCH", "/v1/sessions/"+s2.ID, map[string]any{
		"model":  "claude-opus-5-5",
		"effort": "high",
	})
	var s2Patched agentedit.WorkSession
	if err := json.NewDecoder(res.Body).Decode(&s2Patched); err != nil {
		t.Fatal(err)
	}
	res.Body.Close()
	if res.StatusCode != http.StatusOK || s2Patched.Model != "claude-opus-5-5" || s2Patched.Effort != "high" || s2Patched.Turns[0].Model != "claude-opus-5-5" || s2Patched.Turns[0].Effort != "high" {
		t.Fatalf("patch s2 model/effort status=%d sess=%+v", res.StatusCode, s2Patched)
	}

	res = postJSON("POST", "/v1/sessions/"+s2.ID+"/turns", map[string]any{
		"prompt":  "Follow-up with Carbon Low",
		"backend": "agy",
		"model":   "gemini-4-carbon",
		"effort":  "low",
	})
	var s2WithTurn agentedit.WorkSession
	if err := json.NewDecoder(res.Body).Decode(&s2WithTurn); err != nil {
		t.Fatal(err)
	}
	res.Body.Close()
	if res.StatusCode != http.StatusAccepted || len(s2WithTurn.Turns) != 2 || s2WithTurn.Turns[1].Model != "gemini-4-carbon" || s2WithTurn.Turns[1].Effort != "low" {
		t.Fatalf("add turn with model/effort status=%d turns=%+v", res.StatusCode, s2WithTurn.Turns)
	}

	res = postJSON("PATCH", "/v1/sessions/"+s2.ID+"/turns/"+s2WithTurn.Turns[1].ID, map[string]any{
		"model":  "gemini-pro-orchestrator-neon",
		"effort": "",
	})
	var s2TurnPatched agentedit.WorkSession
	if err := json.NewDecoder(res.Body).Decode(&s2TurnPatched); err != nil {
		t.Fatal(err)
	}
	res.Body.Close()
	if res.StatusCode != http.StatusOK || s2TurnPatched.Turns[1].Model != "gemini-pro-orchestrator-neon" || s2TurnPatched.Turns[1].Effort != "" {
		t.Fatalf("patch turn model/effort status=%d turn=%+v", res.StatusCode, s2TurnPatched.Turns[1])
	}
}

type stubModelCatalog struct {
	models        []agentedit.ModelOption
	defaultModel  string
	defaultEffort string
	refreshCalls  int
}

func (s *stubModelCatalog) Snapshot(_ context.Context, backendID string, forceRefresh bool) agentedit.BackendModelSnapshot {
	if backendID != "agy" {
		return agentedit.BackendModelSnapshot{}
	}
	if forceRefresh {
		s.refreshCalls++
	}
	return agentedit.BackendModelSnapshot{
		Models:        s.models,
		DefaultModel:  s.defaultModel,
		DefaultEffort: s.defaultEffort,
	}
}

func (s *stubModelCatalog) CachedSnapshot(backendID string) agentedit.BackendModelSnapshot {
	if backendID != "agy" {
		return agentedit.BackendModelSnapshot{}
	}
	return agentedit.BackendModelSnapshot{
		Models:        s.models,
		DefaultModel:  s.defaultModel,
		DefaultEffort: s.defaultEffort,
	}
}

func TestListAgentBackendsIncludesAgyModelsAndRefreshFlag(t *testing.T) {
	binDir := t.TempDir()
	fakeAgy := filepath.Join(binDir, "agy")
	if err := os.WriteFile(fakeAgy, []byte("#!/bin/sh\nexit 0\n"), 0755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", binDir+string(os.PathListSeparator)+os.Getenv("PATH"))

	stateDir := t.TempDir()
	revMgr, err := review.NewManager(stateDir, nil, nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	cat := &stubModelCatalog{
		models: []agentedit.ModelOption{
			{ID: "gemini-4-neon", Name: "Gemini 4 Neon", Efforts: []string{"low", "medium", "high", "xhigh"}, DefaultEffort: "high"},
			{ID: "gemini-pro-orchestrator-neon", Name: "Orchestrator (Neon)"},
		},
		defaultModel:  "gemini-4-neon",
		defaultEffort: "xhigh",
	}
	editMgr, err := agentedit.NewManager(agentedit.Config{
		StateDir:       stateDir,
		Reviews:        revMgr,
		ModelCatalog:   cat,
		DefaultBackend: "agy",
		Runner:         apiMockRunner{fn: func(context.Context, agentedit.RunRequest) (agentedit.RunResult, error) { return agentedit.RunResult{}, nil }},
	})
	if err != nil {
		t.Fatal(err)
	}
	defer editMgr.Shutdown(context.Background())

	srv := NewServer(Config{Reviews: revMgr, AgentEdits: editMgr})

	rec := httptest.NewRecorder()
	srv.ServeHTTP(rec, httptest.NewRequest("GET", "/v1/agent/backends", nil))
	if rec.Code != http.StatusOK {
		t.Fatalf("GET /v1/agent/backends status=%d body=%s", rec.Code, rec.Body.String())
	}
	var payload struct {
		DefaultBackend string                  `json:"defaultBackend"`
		Backends       []agentedit.BackendInfo `json:"backends"`
	}
	if err := json.Unmarshal(rec.Body.Bytes(), &payload); err != nil {
		t.Fatal(err)
	}
	if payload.DefaultBackend != "agy" || len(payload.Backends) == 0 {
		t.Fatalf("unexpected payload: %+v", payload)
	}
	agy := payload.Backends[0]
	if agy.ID != "agy" || agy.DefaultModel != "gemini-4-neon" || agy.DefaultEffort != "xhigh" || len(agy.Models) != 2 {
		t.Fatalf("unexpected agy backend info: %+v", agy)
	}
	if cat.refreshCalls != 0 {
		t.Fatalf("expected 0 refresh calls without ?refresh=1, got %d", cat.refreshCalls)
	}

	rec2 := httptest.NewRecorder()
	srv.ServeHTTP(rec2, httptest.NewRequest("GET", "/v1/agent/backends?refresh=1", nil))
	if rec2.Code != http.StatusOK {
		t.Fatalf("GET /v1/agent/backends?refresh=1 status=%d", rec2.Code)
	}
	if cat.refreshCalls != 1 {
		t.Fatalf("expected 1 refresh call with ?refresh=1, got %d", cat.refreshCalls)
	}
}
