package agentedit

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/kcalvinalvin/revue/server/internal/review"
)

const sampleAgyModelsOutput = `
⠋ Fetching available models...
gemini-4-neon-high	Gemini 4 Neon (High)
gemini-4-neon-xhigh	Gemini 4 Neon (XHigh)
gemini-4-neon-medium	Gemini 4 Neon (Medium)
gemini-4-neon-low	Gemini 4 Neon (Low)
gemini-4-carbon-medium	Gemini 4 Carbon (Medium)
gemini-4-carbon-high	Gemini 4 Carbon (High)
gemini-4-carbon-low	Gemini 4 Carbon (Low)
gemini-4-hydrogen-high	Gemini 4 Hydrogen (High)
gemini-4-hydrogen-xhigh	Gemini 4 Hydrogen (XHigh)
gemini-4-hydrogen-medium	Gemini 4 Hydrogen (Medium)
gemini-4-hydrogen-low	Gemini 4 Hydrogen (Low)
gemini-pro-orchestrator-neon	Orchestrator (Neon)
gemini-pro-orchestrator	Orchestrator (Carbon)
gemini-pro-orchestrator-argon	Orchestrator (Argon)
claude-opus-5-5-low	Claude Opus 5.5 (Low)
claude-opus-5-5-medium	Claude Opus 5.5 (Medium)
claude-opus-5-5-high	Claude Opus 5.5 (High)
claude-sonnet-5-5-low	Claude Sonnet 5.5 (Low)
claude-sonnet-5-5-medium	Claude Sonnet 5.5 (Medium)
claude-sonnet-5-5-high	Claude Sonnet 5.5 (High)
`

func TestParseAgyModelsOutputGroupsModelsAndEfforts(t *testing.T) {
	models := ParseAgyModelsOutput(sampleAgyModelsOutput)
	want := []ModelOption{
		{ID: "gemini-4-neon", Name: "Gemini 4 Neon", Efforts: []string{"low", "medium", "high", "xhigh"}, DefaultEffort: "high"},
		{ID: "gemini-4-carbon", Name: "Gemini 4 Carbon", Efforts: []string{"low", "medium", "high"}, DefaultEffort: "medium"},
		{ID: "gemini-4-hydrogen", Name: "Gemini 4 Hydrogen", Efforts: []string{"low", "medium", "high", "xhigh"}, DefaultEffort: "high"},
		{ID: "gemini-pro-orchestrator-neon", Name: "Orchestrator (Neon)"},
		{ID: "gemini-pro-orchestrator", Name: "Orchestrator (Carbon)"},
		{ID: "gemini-pro-orchestrator-argon", Name: "Orchestrator (Argon)"},
		{ID: "claude-opus-5-5", Name: "Claude Opus 5.5", Efforts: []string{"low", "medium", "high"}, DefaultEffort: "high"},
		{ID: "claude-sonnet-5-5", Name: "Claude Sonnet 5.5", Efforts: []string{"low", "medium", "high"}, DefaultEffort: "high"},
	}
	if !reflect.DeepEqual(models, want) {
		t.Fatalf("ParseAgyModelsOutput mismatch:\n got: %#v\nwant: %#v", models, want)
	}
}

func TestLiveModelCatalogCachingRefreshFailureRetentionAndSettingsResolution(t *testing.T) {
	var fetches atomic.Int32
	shouldFail := false
	configuredModel := "Orchestrator (Neon)"
	var cfgMu sync.Mutex

	cat := NewLiveModelCatalog()
	defer cat.Close()
	cat.ttl = time.Hour
	cat.fetchAgyRaw = func(ctx context.Context) (string, error) {
		fetches.Add(1)
		cfgMu.Lock()
		fail := shouldFail
		cfgMu.Unlock()
		if fail {
			return "", errors.New("temporary offline error")
		}
		return sampleAgyModelsOutput, nil
	}
	cat.readAgyCfg = func() string {
		cfgMu.Lock()
		defer cfgMu.Unlock()
		return configuredModel
	}

	// First call fetches and resolves "Orchestrator (Neon)" -> gemini-pro-orchestrator-neon, no effort.
	snap1 := cat.Snapshot(context.Background(), "agy", false)
	if len(snap1.Models) != 8 {
		t.Fatalf("expected 8 grouped models, got %d", len(snap1.Models))
	}
	if snap1.DefaultModel != "gemini-pro-orchestrator-neon" || snap1.DefaultEffort != "" {
		t.Fatalf("unexpected default resolution: model=%q effort=%q", snap1.DefaultModel, snap1.DefaultEffort)
	}
	if got := fetches.Load(); got != 1 {
		t.Fatalf("expected 1 fetch, got %d", got)
	}

	// Second call within TTL uses cache without spawning another fetch, but reads updated settings.json immediately.
	cfgMu.Lock()
	configuredModel = "Gemini 4 Neon (XHigh)"
	cfgMu.Unlock()
	snap2 := cat.Snapshot(context.Background(), "agy", false)
	if got := fetches.Load(); got != 1 {
		t.Fatalf("expected cached fetch count 1, got %d", got)
	}
	if snap2.DefaultModel != "gemini-4-neon" || snap2.DefaultEffort != "xhigh" {
		t.Fatalf("expected settings default gemini-4-neon/xhigh, got %q/%q", snap2.DefaultModel, snap2.DefaultEffort)
	}

	// Force refresh triggers another fetch; if it fails, previous catalog is retained.
	cfgMu.Lock()
	shouldFail = true
	cfgMu.Unlock()
	snap3 := cat.Snapshot(context.Background(), "agy", true)
	if got := fetches.Load(); got != 2 {
		t.Fatalf("expected 2 fetches after forceRefresh, got %d", got)
	}
	if len(snap3.Models) != 8 {
		t.Fatalf("expected retained 8 models on failed refresh, got %d", len(snap3.Models))
	}

	// Verify failure cooldown prevents hammering agy models when offline (no data yet).
	var failFetches atomic.Int32
	offlineCat := NewLiveModelCatalog()
	defer offlineCat.Close()
	offlineCat.failureCooldown = time.Hour
	offlineCat.fetchAgyRaw = func(ctx context.Context) (string, error) {
		failFetches.Add(1)
		return "", errors.New("offline")
	}
	offlineCat.readAgyCfg = func() string { return "" }
	_ = offlineCat.Snapshot(context.Background(), "agy", false)
	_ = offlineCat.Snapshot(context.Background(), "agy", false)
	if got := failFetches.Load(); got != 1 {
		t.Fatalf("expected failure cooldown to suppress retry (want 1 fetch, got %d)", got)
	}
	_ = offlineCat.Snapshot(context.Background(), "agy", true)
	if got := failFetches.Load(); got != 2 {
		t.Fatalf("expected forceRefresh to bypass failure cooldown (want 2 fetches, got %d)", got)
	}
}

func TestBuildCLICommandAgyModelAndEffortFlags(t *testing.T) {
	// Place a fake executable `agy` on PATH for this test.
	binDir := t.TempDir()
	fakeAgy := filepath.Join(binDir, "agy")
	if err := os.WriteFile(fakeAgy, []byte("#!/bin/sh\nexit 0\n"), 0755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", binDir+string(os.PathListSeparator)+os.Getenv("PATH"))

	// Base model + explicit effort.
	spec, err := buildCLICommand(RunRequest{
		Backend: "agy",
		Model:   "gemini-4-neon",
		Effort:  "xhigh",
		Prompt:  "Build feature",
	})
	if err != nil {
		t.Fatalf("buildCLICommand neon/xhigh: %v", err)
	}
	joined := strings.Join(spec.Args, " ")
	if !strings.Contains(joined, "--model gemini-4-neon") || !strings.Contains(joined, "--effort xhigh") {
		t.Fatalf("expected --model and --effort flags, got args: %v", spec.Args)
	}

	// Suffixed model + conflicting explicit effort strips suffix to prevent agy conflict errors.
	spec2, err := buildCLICommand(RunRequest{
		Backend: "agy",
		Model:   "gemini-4-neon-high",
		Effort:  "low",
		Prompt:  "Build feature",
	})
	if err != nil {
		t.Fatalf("buildCLICommand suffixed conflict normalization: %v", err)
	}
	joined2 := strings.Join(spec2.Args, " ")
	if !strings.Contains(joined2, "--model gemini-4-neon ") || !strings.Contains(joined2, "--effort low") {
		t.Fatalf("expected stripped base model + --effort low, got args: %v", spec2.Args)
	}

	// Standalone orchestrator model without effort omits --effort.
	spec3, err := buildCLICommand(RunRequest{
		Backend: "agy",
		Model:   "gemini-pro-orchestrator-neon",
		Prompt:  "Plan refactor",
	})
	if err != nil {
		t.Fatalf("buildCLICommand orchestrator: %v", err)
	}
	joined3 := strings.Join(spec3.Args, " ")
	if !strings.Contains(joined3, "--model gemini-pro-orchestrator-neon") || strings.Contains(joined3, "--effort") {
		t.Fatalf("expected orchestrator without --effort, got args: %v", spec3.Args)
	}

	// Reject unsupported effort and flag-injection models.
	if _, err := buildCLICommand(RunRequest{Backend: "agy", Model: "gemini-4-neon", Effort: "ultra", Prompt: "x"}); err == nil {
		t.Fatalf("expected error for unsupported effort")
	}
	if _, err := buildCLICommand(RunRequest{Backend: "agy", Model: "--evil", Prompt: "x"}); err == nil {
		t.Fatalf("expected error for flag-like model")
	}
}

func TestWorkSessionModelAndEffortValidationInheritanceAndPatching(t *testing.T) {
	scanRoot := t.TempDir()
	repoDir := filepath.Join(scanRoot, "demo")
	initSessionTestRepo(t, repoDir)

	stateDir := t.TempDir()
	revMgr, err := review.NewManager(stateDir, []string{scanRoot}, nil, nil)
	if err != nil {
		t.Fatal(err)
	}

	cat := NewLiveModelCatalog()
	defer cat.Close()
	cat.fetchAgyRaw = func(ctx context.Context) (string, error) { return sampleAgyModelsOutput, nil }
	cat.readAgyCfg = func() string { return "Orchestrator (Neon)" }
	// Warm synchronously so cached catalog validation is active.
	_ = cat.Snapshot(context.Background(), "agy", false)

	var (
		mu       sync.Mutex
		observed []RunRequest
	)

	mgr, err := NewManager(Config{
		StateDir:       stateDir,
		Reviews:        revMgr,
		ModelCatalog:   cat,
		DefaultBackend: "agy",
		Runner: sessionMockRunner{fn: func(ctx context.Context, req RunRequest) (RunResult, error) {
			mu.Lock()
			observed = append(observed, req)
			mu.Unlock()
			return RunResult{Summary: "Done", Response: "Done."}, nil
		}},
	})
	if err != nil {
		t.Fatal(err)
	}
	defer mgr.Shutdown(context.Background())

	// Reject incompatible effort for gemini-4-carbon (no xhigh) and orchestrator (no efforts) and claude.
	if _, err := mgr.CreateWorkSession(context.Background(), CreateWorkSessionRequest{
		RepoPath: repoDir,
		Prompt:   "Invalid carbon effort",
		Backend:  "agy",
		Model:    "gemini-4-carbon",
		Effort:   "xhigh",
	}); err == nil {
		t.Fatalf("expected error for xhigh on gemini-4-carbon")
	}
	if _, err := mgr.CreateWorkSession(context.Background(), CreateWorkSessionRequest{
		RepoPath: repoDir,
		Prompt:   "Invalid orchestrator effort",
		Backend:  "agy",
		Model:    "gemini-pro-orchestrator-neon",
		Effort:   "low",
	}); err == nil {
		t.Fatalf("expected error for effort on orchestrator")
	}
	if _, err := mgr.CreateWorkSession(context.Background(), CreateWorkSessionRequest{
		RepoPath: repoDir,
		Prompt:   "Invalid claude effort",
		Backend:  "claude",
		Effort:   "high",
	}); err == nil {
		t.Fatalf("expected error for effort on claude")
	}

	// 1. Create session with explicit gemini-4-neon + xhigh.
	sess, err := mgr.CreateWorkSession(context.Background(), CreateWorkSessionRequest{
		RepoPath:  repoDir,
		Prompt:    "Turn 1 Neon XHigh",
		Backend:   "agy",
		Model:     "gemini-4-neon",
		Effort:    "xhigh",
		StartMode: "now",
	})
	if err != nil {
		t.Fatalf("CreateWorkSession neon/xhigh: %v", err)
	}
	if sess.Model != "gemini-4-neon" || sess.Effort != "xhigh" {
		t.Fatalf("expected session model=gemini-4-neon effort=xhigh, got %q/%q", sess.Model, sess.Effort)
	}
	waitForSessionCondition(t, mgr, sess.ID, func(s WorkSession) bool { return s.Status == "completed" })

	// 2. Follow-up turn without model/effort inherits gemini-4-neon + xhigh.
	if _, err := mgr.AddWorkSessionTurn(context.Background(), sess.ID, AddWorkSessionTurnRequest{
		Prompt: "Turn 2 inherit",
	}); err != nil {
		t.Fatalf("AddWorkSessionTurn inherit: %v", err)
	}
	waitForSessionCondition(t, mgr, sess.ID, func(s WorkSession) bool {
		return s.Status == "completed" && len(s.Turns) == 2 && s.Turns[1].Status == "succeeded"
	})

	// 3. Follow-up turn switching to Orchestrator (Neon) with empty effort MUST NOT inherit xhigh!
	if _, err := mgr.AddWorkSessionTurn(context.Background(), sess.ID, AddWorkSessionTurnRequest{
		Prompt:  "Turn 3 orchestrator",
		Backend: "agy",
		Model:   "gemini-pro-orchestrator-neon",
	}); err != nil {
		t.Fatalf("AddWorkSessionTurn orchestrator: %v", err)
	}
	sess = waitForSessionCondition(t, mgr, sess.ID, func(s WorkSession) bool {
		return s.Status == "completed" && len(s.Turns) == 3 && s.Turns[2].Status == "succeeded"
	})
	if sess.Model != "gemini-pro-orchestrator-neon" || sess.Effort != "" {
		t.Fatalf("expected session after turn 3 to have orchestrator + empty effort, got %q/%q", sess.Model, sess.Effort)
	}

	// 4. Follow-up turn switching backend to claude clears agy model/effort.
	if _, err := mgr.AddWorkSessionTurn(context.Background(), sess.ID, AddWorkSessionTurnRequest{
		Prompt:  "Turn 4 claude",
		Backend: "claude",
	}); err != nil {
		t.Fatalf("AddWorkSessionTurn claude: %v", err)
	}
	waitForSessionCondition(t, mgr, sess.ID, func(s WorkSession) bool {
		return s.Status == "completed" && len(s.Turns) == 4 && s.Turns[3].Status == "succeeded"
	})

	mu.Lock()
	defer mu.Unlock()
	if len(observed) != 4 {
		t.Fatalf("expected 4 runner invocations, got %d", len(observed))
	}
	if observed[0].Backend != "agy" || observed[0].Model != "gemini-4-neon" || observed[0].Effort != "xhigh" {
		t.Fatalf("turn 1 run req = %+v", observed[0])
	}
	if observed[1].Backend != "agy" || observed[1].Model != "gemini-4-neon" || observed[1].Effort != "xhigh" {
		t.Fatalf("turn 2 run req = %+v", observed[1])
	}
	if observed[2].Backend != "agy" || observed[2].Model != "gemini-pro-orchestrator-neon" || observed[2].Effort != "" {
		t.Fatalf("turn 3 run req = %+v", observed[2])
	}
	if observed[3].Backend != "claude" || observed[3].Model != "" || observed[3].Effort != "" {
		t.Fatalf("turn 4 run req = %+v", observed[3])
	}

	// 5. Pause queue, create a queued session with legacy suffixed model, then PATCH model/effort/backend transitions.
	if _, err := mgr.SetWorkQueuePaused(true); err != nil {
		t.Fatal(err)
	}
	queued, err := mgr.CreateWorkSession(context.Background(), CreateWorkSessionRequest{
		RepoPath: repoDir,
		Prompt:   "Queued task",
		Backend:  "agy",
		Model:    "gemini-4-neon-xhigh",
	})
	if err != nil {
		t.Fatalf("CreateWorkSession legacy suffix: %v", err)
	}
	if queued.Model != "gemini-4-neon" || queued.Effort != "xhigh" {
		t.Fatalf("expected normalized gemini-4-neon/xhigh, got %q/%q", queued.Model, queued.Effort)
	}

	// Patch model to gemini-4-carbon without explicit effort clears incompatible xhigh.
	carbonModel := "gemini-4-carbon"
	updated, err := mgr.UpdateQueuedWorkSession(context.Background(), queued.ID, UpdateWorkSessionRequest{
		Model: &carbonModel,
	})
	if err != nil {
		t.Fatalf("UpdateQueuedWorkSession -> carbon: %v", err)
	}
	if updated.Model != "gemini-4-carbon" || updated.Effort != "" || updated.Turns[0].Effort != "" {
		t.Fatalf("expected incompatible effort cleared on model change, got sess=%q/%q turn=%q/%q", updated.Model, updated.Effort, updated.Turns[0].Model, updated.Turns[0].Effort)
	}

	// Patch effort explicitly to medium, then patch to suffixed model gemini-4-carbon-low (adopts low).
	medEffort := "medium"
	updated, err = mgr.UpdateQueuedWorkSession(context.Background(), queued.ID, UpdateWorkSessionRequest{
		Effort: &medEffort,
	})
	if err != nil {
		t.Fatalf("UpdateQueuedWorkSession -> medium: %v", err)
	}
	if updated.Model != "gemini-4-carbon" || updated.Effort != "medium" {
		t.Fatalf("expected carbon/medium, got %q/%q", updated.Model, updated.Effort)
	}

	suffixedLow := "gemini-4-carbon-low"
	updated, err = mgr.UpdateQueuedWorkSession(context.Background(), queued.ID, UpdateWorkSessionRequest{
		Model: &suffixedLow,
	})
	if err != nil {
		t.Fatalf("UpdateQueuedWorkSession -> gemini-4-carbon-low: %v", err)
	}
	if updated.Model != "gemini-4-carbon" || updated.Effort != "low" {
		t.Fatalf("expected suffixed model patch to adopt low effort, got %q/%q", updated.Model, updated.Effort)
	}

	// Switch backend to claude (should clear model and effort).
	claudeBackend := "claude"
	updated, err = mgr.UpdateQueuedWorkSession(context.Background(), queued.ID, UpdateWorkSessionRequest{
		Backend: &claudeBackend,
	})
	if err != nil {
		t.Fatalf("UpdateQueuedWorkSession -> claude: %v", err)
	}
	if updated.Backend != "claude" || updated.Model != "" || updated.Effort != "" {
		t.Fatalf("expected backend switch to clear model & effort, got %q/%q/%q", updated.Backend, updated.Model, updated.Effort)
	}
}
