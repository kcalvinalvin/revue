package agentedit

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"sync"
	"testing"

	"github.com/kcalvinalvin/revue/server/internal/review"
)

func TestQwenBackendInfoAndReadOnlyEnforcement(t *testing.T) {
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

	// 1. Without QwenConfig, qwen is listed as readOnly + available=false.
	mgrOff, err := NewManager(Config{
		StateDir:       stateDir,
		Reviews:        revMgr,
		DefaultBackend: "agy",
	})
	if err != nil {
		t.Fatal(err)
	}
	defer mgrOff.Shutdown(context.Background())

	var qwenInfoOff *BackendInfo
	for _, b := range mgrOff.Backends() {
		if b.ID == "qwen" {
			cp := b
			qwenInfoOff = &cp
		}
	}
	if qwenInfoOff == nil || !qwenInfoOff.ReadOnly || qwenInfoOff.Available {
		t.Fatalf("expected unconfigured qwen backend with readOnly=true available=false, got %+v", qwenInfoOff)
	}

	// 2. With QwenConfig enabled, qwen is available=true, readOnly=true, with native efforts.
	mgrOn, err := NewManager(Config{
		StateDir:       t.TempDir(),
		Reviews:        revMgr,
		DefaultBackend: "agy",
		Qwen: QwenConfig{
			BaseURL:   "http://127.0.0.1:18000",
			APIKey:    "test-secret",
			Model:     DefaultQwenModel,
			ModelName: DefaultQwenModelName,
		},
		Runner: funcRunner{fn: func(ctx context.Context, req RunRequest) (RunResult, error) {
			return RunResult{Summary: "ok", Response: "ok"}, nil
		}},
	})
	if err != nil {
		t.Fatal(err)
	}
	defer mgrOn.Shutdown(context.Background())

	var qwenInfoOn *BackendInfo
	for _, b := range mgrOn.Backends() {
		if b.ID == "qwen" {
			cp := b
			qwenInfoOn = &cp
		}
	}
	if qwenInfoOn == nil || !qwenInfoOn.ReadOnly || !qwenInfoOn.Available {
		t.Fatalf("expected configured qwen backend available=true readOnly=true, got %+v", qwenInfoOn)
	}
	if qwenInfoOn.DefaultModel != DefaultQwenModel || qwenInfoOn.DefaultEffort != "off" {
		t.Fatalf("unexpected qwen defaults: model=%q effort=%q", qwenInfoOn.DefaultModel, qwenInfoOn.DefaultEffort)
	}
	if len(qwenInfoOn.Models) != 1 || !reflect.DeepEqual(qwenInfoOn.Models[0].Efforts, []string{"off", "low", "high", "xhigh"}) {
		t.Fatalf("unexpected qwen model options: %+v", qwenInfoOn.Models)
	}

	// 3. Read-only enforcement: StartEdit and CreateWorkSession must reject qwen.
	if _, err := mgrOn.StartEdit(ctx, reg.ID, StartEditRequest{
		CommitSHA:   c1SHA,
		Backend:     "qwen",
		FilePath:    "alpha.go",
		Line:        4,
		Side:        "new",
		Instruction: "fix it",
	}); err == nil || !strings.Contains(err.Error(), "read-only") {
		t.Fatalf("expected read-only rejection on StartEdit(qwen), got %v", err)
	}

	if _, err := mgrOn.CreateWorkSession(ctx, CreateWorkSessionRequest{
		RepoPath: repoDir,
		Prompt:   "build feature",
		Backend:  "qwen",
	}); err == nil || !strings.Contains(err.Error(), "read-only") {
		t.Fatalf("expected read-only rejection on CreateWorkSession(qwen), got %v", err)
	}

	// 4. Invalid qwen effort rejected.
	if _, err := mgrOn.StartQuestion(ctx, reg.ID, StartQuestionRequest{
		CommitSHA: c1SHA,
		Backend:   "qwen",
		Effort:    "medium",
		Question:  "Explain this diff",
	}); err == nil {
		t.Fatalf("expected error for unsupported qwen effort 'medium'")
	}

	// 5. Antigravity still rejects 'off'.
	if _, err := mgrOn.StartQuestion(ctx, reg.ID, StartQuestionRequest{
		CommitSHA: c1SHA,
		Backend:   "agy",
		Effort:    "off",
		Question:  "Explain this diff",
	}); err == nil {
		t.Fatalf("expected error for effort 'off' on agy")
	}
}

func TestQwenDirectHTTPThinkingControlToolsFollowUpAndFixFallback(t *testing.T) {
	ctx := context.Background()
	repoDir, baseSHA, c1SHA, _, _ := initTestRepo(t)
	stateDir := t.TempDir()

	// Dirty local working tree + outside symlink to verify Qwen reads strictly from git object DB.
	if err := os.WriteFile(filepath.Join(repoDir, "beta.go"), []byte("// dirty uncommitted\n"), 0644); err != nil {
		t.Fatal(err)
	}
	outsideFile := filepath.Join(t.TempDir(), "outside.txt")
	if err := os.WriteFile(outsideFile, []byte("SECRET_OUTSIDE_VALUE\n"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(outsideFile, filepath.Join(repoDir, "escape.txt")); err != nil {
		t.Fatal(err)
	}
	gitEnv := []string{
		"GIT_AUTHOR_NAME=Alice Dev",
		"GIT_AUTHOR_EMAIL=alice@example.com",
		"GIT_COMMITTER_NAME=Alice Dev",
		"GIT_COMMITTER_EMAIL=alice@example.com",
	}
	if _, err := gitRun(ctx, repoDir, gitEnv, "add", "escape.txt"); err != nil {
		t.Fatal(err)
	}
	if _, err := gitRun(ctx, repoDir, gitEnv, "commit", "-m", "add symlink"); err != nil {
		t.Fatal(err)
	}
	symSHA, err := gitRun(ctx, repoDir, nil, "rev-parse", "HEAD")
	if err != nil {
		t.Fatal(err)
	}
	symSHA = strings.TrimSpace(symSHA)

	revMgr, err := review.NewManager(stateDir, []string{filepath.Dir(repoDir)}, nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	reg, err := revMgr.Register(ctx, repoDir, "feat/work", baseSHA)
	if err != nil {
		t.Fatal(err)
	}

	type capturedReq struct {
		Auth               string
		Model              string
		ChatTemplateKwargs map[string]any
		Messages           []qwenChatMessage
		ToolCount          int
	}
	var (
		mu       sync.Mutex
		captured []capturedReq
		callNum  int
	)

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var body struct {
			Model              string            `json:"model"`
			Messages           []qwenChatMessage `json:"messages"`
			Tools              []qwenToolDef     `json:"tools"`
			ChatTemplateKwargs map[string]any    `json:"chat_template_kwargs"`
		}
		if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		mu.Lock()
		callNum++
		n := callNum
		captured = append(captured, capturedReq{
			Auth:               r.Header.Get("Authorization"),
			Model:              body.Model,
			ChatTemplateKwargs: body.ChatTemplateKwargs,
			Messages:           body.Messages,
			ToolCount:          len(body.Tools),
		})
		mu.Unlock()

		w.Header().Set("Content-Type", "text/event-stream")
		flusher, _ := w.(http.Flusher)
		writeChunk := func(v any) {
			b, _ := json.Marshal(v)
			fmt.Fprintf(w, "data: %s\n\n", b)
			if flusher != nil {
				flusher.Flush()
			}
		}

		switch n {
		case 1:
			// Turn 1 round 1 (effort=off): request read_file on alpha.go + symlink escape.txt.
			writeChunk(map[string]any{
				"choices": []map[string]any{{
					"index": 0,
					"delta": map[string]any{
						"tool_calls": []map[string]any{
							{
								"index": 0,
								"id":    "call_read_alpha",
								"type":  "function",
								"function": map[string]any{
									"name":      "read_file",
									"arguments": `{"path":"alpha.go","start_line":1,"end_line":20}`,
								},
							},
							{
								"index": 1,
								"id":    "call_read_sym",
								"type":  "function",
								"function": map[string]any{
									"name":      "read_file",
									"arguments": `{"path":"escape.txt"}`,
								},
							},
						},
					},
				}},
			})
			writeChunk(map[string]any{
				"choices": []map[string]any{{"index": 0, "finish_reason": "tool_calls", "delta": map[string]any{}}},
			})
		case 2:
			// Turn 1 round 2: final answer after tool results.
			writeChunk(map[string]any{
				"choices": []map[string]any{{
					"index": 0,
					"delta": map[string]any{"content": "Alpha() currently returns `10` in `alpha.go`."},
				}},
			})
			writeChunk(map[string]any{
				"choices": []map[string]any{{"index": 0, "finish_reason": "stop", "delta": map[string]any{}}},
				"timings": map[string]any{"predicted_per_second": 185.4, "predicted_n": 12},
			})
		default:
			// Turn 2 (effort=high): reasoning + answer.
			writeChunk(map[string]any{
				"choices": []map[string]any{{
					"index": 0,
					"delta": map[string]any{"reasoning_content": "Let me verify callers of Alpha()."},
				}},
			})
			writeChunk(map[string]any{
				"choices": []map[string]any{{
					"index": 0,
					"delta": map[string]any{"content": "Yes, returning `42` is safe."},
				}},
			})
			writeChunk(map[string]any{
				"choices": []map[string]any{{"index": 0, "finish_reason": "stop", "delta": map[string]any{}}},
				"timings": map[string]any{"predicted_per_second": 162.0, "predicted_n": 25},
			})
		}
		fmt.Fprint(w, "data: [DONE]\n\n")
	}))
	defer srv.Close()

	var fixBackends []string
	mgr, err := NewManager(Config{
		StateDir:       stateDir,
		Reviews:        revMgr,
		DefaultBackend: "agy",
		Qwen: QwenConfig{
			BaseURL:   srv.URL,
			APIKey:    "local-secret-token",
			Model:     DefaultQwenModel,
			ModelName: DefaultQwenModelName,
		},
		Runner: funcRunner{fn: func(ctx context.Context, req RunRequest) (RunResult, error) {
			fixBackends = append(fixBackends, req.Backend)
			return RunResult{Summary: "fixed by " + req.Backend}, nil
		}},
	})
	if err != nil {
		t.Fatal(err)
	}
	defer mgr.Shutdown(context.Background())

	// 1. Start question on symSHA with backend=qwen, effort="" (defaults to "off").
	q, err := mgr.StartQuestion(ctx, reg.ID, StartQuestionRequest{
		CommitSHA: symSHA,
		Backend:   "qwen",
		Question:  "What does Alpha return?",
	})
	if err != nil {
		t.Fatalf("StartQuestion qwen: %v", err)
	}
	if q.Backend != "qwen" || q.Effort != "off" || q.Model != DefaultQwenModel {
		t.Fatalf("unexpected initial qwen question metadata: backend=%q model=%q effort=%q", q.Backend, q.Model, q.Effort)
	}
	done1 := waitForQuestionTerminal(t, mgr, reg.ID, q.ID)
	if done1.Status != "succeeded" {
		t.Fatalf("expected succeeded, got %+v", done1)
	}
	if done1.Answer != "Alpha() currently returns `10` in `alpha.go`." {
		t.Fatalf("unexpected answer: %q", done1.Answer)
	}

	// Verify ZERO worktrees were created for Qwen!
	if entries, err := os.ReadDir(filepath.Join(stateDir, "question-worktrees")); err == nil && len(entries) > 0 {
		t.Fatalf("expected zero question-worktrees for direct Qwen HTTP run, found %d", len(entries))
	}

	// Verify Turn 1 requests: auth header, enable_thinking=false, reasoning_effort=off, safe tool outputs.
	mu.Lock()
	if len(captured) != 2 {
		mu.Unlock()
		t.Fatalf("expected 2 HTTP calls for Turn 1 (tool + final), got %d", len(captured))
	}
	req1, req2 := captured[0], captured[1]
	mu.Unlock()

	if req1.Auth != "Bearer local-secret-token" {
		t.Fatalf("unexpected auth header: %q", req1.Auth)
	}
	if req1.ChatTemplateKwargs["enable_thinking"] != false || req1.ChatTemplateKwargs["reasoning_effort"] != "off" {
		t.Fatalf("expected off thinking kwargs, got %#v", req1.ChatTemplateKwargs)
	}
	if req1.ToolCount < 4 {
		t.Fatalf("expected read-only git tools attached, got %d", req1.ToolCount)
	}

	// Check tool outputs sent back in round 2: alpha.go read succeeded, symlink refused without leaking secret.
	var alphaToolOut, symToolOut string
	for _, msg := range req2.Messages {
		if msg.Role != "tool" {
			continue
		}
		s, _ := msg.Content.(string)
		if msg.ToolCallID == "call_read_alpha" {
			alphaToolOut = s
		}
		if msg.ToolCallID == "call_read_sym" {
			symToolOut = s
		}
	}
	if !strings.Contains(alphaToolOut, "func Alpha()") {
		t.Fatalf("expected alpha.go contents from read_file tool, got %q", alphaToolOut)
	}
	if strings.Contains(symToolOut, "SECRET_OUTSIDE_VALUE") || !strings.Contains(symToolOut, "symlink") {
		t.Fatalf("expected symlink refusal without secret leak, got %q", symToolOut)
	}

	// 2. Follow-up with effort=high: verify multi-turn chat history & enable_thinking=true.
	_, err = mgr.AskFollowUp(ctx, reg.ID, q.ID, FollowUpQuestionRequest{
		Effort:   "high",
		Question: "Is changing it to 42 safe?",
	})
	if err != nil {
		t.Fatalf("AskFollowUp high: %v", err)
	}
	done2 := waitForQuestionTerminal(t, mgr, reg.ID, q.ID)
	if done2.Status != "succeeded" || len(done2.Turns) != 2 || done2.Turns[1].Effort != "high" {
		t.Fatalf("unexpected turn 2 state: %+v", done2)
	}

	mu.Lock()
	req3 := captured[2]
	mu.Unlock()
	if req3.ChatTemplateKwargs["enable_thinking"] != true || req3.ChatTemplateKwargs["reasoning_effort"] != "high" {
		t.Fatalf("expected high thinking kwargs, got %#v", req3.ChatTemplateKwargs)
	}
	// Expect system + turn1 user + turn1 assistant + turn2 user (KV-cache friendly prefix!).
	if len(req3.Messages) != 4 || req3.Messages[1].Role != "user" || req3.Messages[2].Role != "assistant" || req3.Messages[3].Role != "user" {
		t.Fatalf("expected 4 structured multi-turn messages for KV cache reuse, got %#v", req3.Messages)
	}

	// 3. Escalating a qwen question to Fix without specifying backend falls back to default write backend ("agy").
	// Clean dirty file first so StartEdit's clean-worktree check passes.
	if _, err := gitRun(ctx, repoDir, nil, "checkout", "--", "beta.go"); err != nil {
		t.Fatal(err)
	}
	job, err := mgr.StartFixFromQuestion(ctx, reg.ID, q.ID, FixFromQuestionRequest{
		CommitSHA:   c1SHA,
		Instruction: "Change Alpha() to return 42",
	})
	if err != nil {
		t.Fatalf("StartFixFromQuestion from qwen thread: %v", err)
	}
	if job.Backend != "agy" {
		t.Fatalf("expected StartFixFromQuestion to fall back from read-only qwen to agy, got %q", job.Backend)
	}
}

func TestQwenReadOnlyGitTools(t *testing.T) {
	ctx := context.Background()
	repoDir, _, c1SHA, _, _ := initTestRepo(t)

	// list_files
	listed := executeQwenReadOnlyTool(ctx, repoDir, c1SHA, "list_files", `{}`)
	if !strings.Contains(listed, "alpha.go") {
		t.Fatalf("list_files missing alpha.go: %q", listed)
	}

	// grep_code
	grepped := executeQwenReadOnlyTool(ctx, repoDir, c1SHA, "grep_code", `{"pattern":"Alpha","fixed_string":true}`)
	if !strings.Contains(grepped, "alpha.go:") || strings.Contains(grepped, c1SHA+":") {
		t.Fatalf("unexpected grep_code output: %q", grepped)
	}

	// get_commit_diff
	diffOut := executeQwenReadOnlyTool(ctx, repoDir, c1SHA, "get_commit_diff", `{"path":"alpha.go"}`)
	if !strings.Contains(diffOut, "+") || !strings.Contains(diffOut, "10") {
		t.Fatalf("unexpected get_commit_diff output: %q", diffOut)
	}

	// git_log
	logOut := executeQwenReadOnlyTool(ctx, repoDir, c1SHA, "git_log", `{"limit":5}`)
	if !strings.Contains(logOut, "feat: compute alpha") {
		t.Fatalf("unexpected git_log output: %q", logOut)
	}

	// Path traversal blocked
	bad := executeQwenReadOnlyTool(ctx, repoDir, c1SHA, "read_file", `{"path":"../etc/passwd"}`)
	if !strings.Contains(bad, "error:") {
		t.Fatalf("expected error on path traversal, got %q", bad)
	}
}

func TestQwenQueuedTurnEffortEditAndMidStreamCancel(t *testing.T) {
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

	turn2Started := make(chan struct{})
	var (
		mu      sync.Mutex
		efforts []string
		calls   int
	)
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var body struct {
			ChatTemplateKwargs map[string]any `json:"chat_template_kwargs"`
		}
		_ = json.NewDecoder(r.Body).Decode(&body)
		mu.Lock()
		calls++
		n := calls
		eff, _ := body.ChatTemplateKwargs["reasoning_effort"].(string)
		efforts = append(efforts, eff)
		mu.Unlock()

		w.Header().Set("Content-Type", "text/event-stream")
		flusher, _ := w.(http.Flusher)
		switch n {
		case 1:
			fmt.Fprint(w, "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"Turn 1 answer.\"}}]}\n\n")
			fmt.Fprint(w, "data: [DONE]\n\n")
		case 2:
			// Block until cancelled so we can queue turn 3 and edit its effort, then cancel turn 2.
			close(turn2Started)
			if flusher != nil {
				flusher.Flush()
			}
			<-r.Context().Done()
		default:
			fmt.Fprint(w, "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"Turn 3 xhigh answer.\"}}]}\n\n")
			fmt.Fprint(w, "data: [DONE]\n\n")
		}
	}))
	defer srv.Close()

	mgr, err := NewManager(Config{
		StateDir:       stateDir,
		Reviews:        revMgr,
		DefaultBackend: "agy",
		Qwen: QwenConfig{
			BaseURL: srv.URL,
			APIKey:  "k",
		},
	})
	if err != nil {
		t.Fatal(err)
	}
	defer mgr.Shutdown(context.Background())

	q1, err := mgr.StartQuestion(ctx, reg.ID, StartQuestionRequest{
		CommitSHA: c1SHA,
		Backend:   "qwen",
		Effort:    "off",
		Question:  "Q1",
	})
	if err != nil {
		t.Fatal(err)
	}
	q1 = waitForQuestionTerminal(t, mgr, reg.ID, q1.ID)
	if q1.Status != "succeeded" || q1.Answer != "Turn 1 answer." {
		t.Fatalf("unexpected q1: %+v", q1)
	}

	// Start turn 2 (blocks mid-stream), then queue turn 3 with effort=low and edit it to xhigh.
	if _, err := mgr.AskFollowUp(ctx, reg.ID, q1.ID, FollowUpQuestionRequest{
		Backend:  "qwen",
		Effort:   "low",
		Question: "Q2 slow",
	}); err != nil {
		t.Fatal(err)
	}
	<-turn2Started

	qQueued, err := mgr.AskFollowUp(ctx, reg.ID, q1.ID, FollowUpQuestionRequest{
		Backend:  "qwen",
		Effort:   "low",
		Question: "Q3 queued",
	})
	if err != nil {
		t.Fatal(err)
	}
	turn3ID := qQueued.Turns[2].ID
	edited, err := mgr.EditQueuedQuestionTurn(ctx, reg.ID, q1.ID, turn3ID, UpdateQueuedTurnRequest{
		Effort: "xhigh",
	})
	if err != nil {
		t.Fatalf("EditQueuedQuestionTurn effort: %v", err)
	}
	if edited.Turns[2].Effort != "xhigh" {
		t.Fatalf("expected turn 3 effort updated to xhigh, got %q", edited.Turns[2].Effort)
	}

	// Cancel turn 2 mid-stream; turn 3 should automatically run with xhigh!
	if _, err := mgr.CancelQuestion(ctx, reg.ID, q1.ID); err != nil {
		t.Fatal(err)
	}
	done := waitForQuestionTerminal(t, mgr, reg.ID, q1.ID)
	if done.Status != "succeeded" || len(done.Turns) != 3 {
		t.Fatalf("expected turn 3 succeeded after turn 2 cancel, got %+v", done)
	}
	if done.Turns[1].Status != "cancelled" {
		t.Fatalf("expected turn 2 cancelled, got %q", done.Turns[1].Status)
	}
	if done.Turns[2].Answer != "Turn 3 xhigh answer." {
		t.Fatalf("unexpected turn 3 answer: %q", done.Turns[2].Answer)
	}

	mu.Lock()
	defer mu.Unlock()
	if !reflect.DeepEqual(efforts, []string{"off", "low", "xhigh"}) {
		t.Fatalf("expected efforts [off low xhigh], got %v", efforts)
	}
}

