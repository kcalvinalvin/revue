package agentedit

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"
)

// ModelOption describes one selectable model and its supported reasoning effort levels
// for a coding agent CLI (such as Antigravity `agy`).
type ModelOption struct {
	ID            string   `json:"id"`
	Name          string   `json:"name"`
	Efforts       []string `json:"efforts,omitempty"`
	DefaultEffort string   `json:"defaultEffort,omitempty"`
}

// BackendInfo describes one coding agent CLI or local model endpoint available to revued.
type BackendInfo struct {
	ID            string        `json:"id"`
	Name          string        `json:"name"`
	Binary        string        `json:"binary"`
	Available     bool          `json:"available"`
	IsDefault     bool          `json:"isDefault"`
	ReadOnly      bool          `json:"readOnly,omitempty"`
	DefaultModel  string        `json:"defaultModel,omitempty"`
	DefaultEffort string        `json:"defaultEffort,omitempty"`
	Models        []ModelOption `json:"models,omitempty"`
}

// RunRequest is passed to an agent Runner to execute a prompt inside an isolated worktree.
type RunRequest struct {
	Backend    string
	Model      string
	Effort     string
	Workdir    string
	Prompt     string
	ReadOnly   bool
	OnProgress func(line string)
}

// RunResult is the output produced by an agent Runner.
type RunResult struct {
	Summary  string
	Response string
	Output   string
}

// Runner executes a coding agent prompt in an isolated worktree directory.
type Runner interface {
	Run(ctx context.Context, req RunRequest) (RunResult, error)
}

// SupportedBackends defines the canonical backend order, with Antigravity (`agy`) first.
var SupportedBackends = []struct {
	ID       string
	Name     string
	Binary   string
	ReadOnly bool
}{
	{ID: "agy", Name: "Antigravity (agy)", Binary: "agy"},
	{ID: "qwen", Name: "Qwen Local", Binary: "llama-swap", ReadOnly: true},
	{ID: "claude", Name: "Claude Code", Binary: "claude"},
	{ID: "codex", Name: "Codex CLI", Binary: "codex"},
	{ID: "opencode", Name: "OpenCode", Binary: "opencode"},
}

// IsReadOnlyBackend reports whether backendID only supports read-only Ask AI questions.
func IsReadOnlyBackend(backendID string) bool {
	id := strings.ToLower(strings.TrimSpace(backendID))
	for _, b := range SupportedBackends {
		if b.ID == id {
			return b.ReadOnly
		}
	}
	return false
}

// NormalizeBackend validates and normalizes a backend identifier.
func NormalizeBackend(raw, fallback string) (string, error) {
	id := strings.ToLower(strings.TrimSpace(raw))
	if id == "" {
		id = strings.ToLower(strings.TrimSpace(fallback))
	}
	if id == "" {
		id = "agy"
	}
	for _, b := range SupportedBackends {
		if b.ID == id {
			return b.ID, nil
		}
	}
	return "", fmt.Errorf("unsupported agent backend %q (supported: agy, qwen, claude, codex, opencode)", raw)
}

// SupportedEfforts defines the canonical reasoning/thinking effort order across backends.
var SupportedEfforts = []string{"off", "low", "medium", "high", "xhigh", "max"}

func effortRank(effort string) int {
	switch effort {
	case "off":
		return 0
	case "low":
		return 1
	case "medium":
		return 2
	case "high":
		return 3
	case "xhigh":
		return 4
	case "max":
		return 5
	default:
		return 99
	}
}

func isSupportedEffort(raw string) bool {
	return effortRank(strings.ToLower(strings.TrimSpace(raw))) < 99
}

// NormalizeEffort validates and normalizes a reasoning/thinking effort level (empty = default/unset).
func NormalizeEffort(raw string) (string, error) {
	e := strings.ToLower(strings.TrimSpace(raw))
	if e == "" {
		return "", nil
	}
	if e == "none" {
		return "off", nil
	}
	if isSupportedEffort(e) {
		return e, nil
	}
	return "", fmt.Errorf("unsupported effort %q (supported: off, low, medium, high, xhigh, max)", raw)
}

// ValidateModelName trims and validates an optional model override string.
func ValidateModelName(raw string) (string, error) {
	m := strings.TrimSpace(raw)
	if m == "" {
		return "", nil
	}
	if strings.HasPrefix(m, "-") || strings.ContainsAny(m, "\r\n\x00") {
		return "", fmt.Errorf("invalid model %q", raw)
	}
	return m, nil
}

func splitModelEffortSuffix(modelID string) (baseID string, effort string, ok bool) {
	trimmed := strings.TrimSpace(modelID)
	idx := strings.LastIndexByte(trimmed, '-')
	if idx <= 0 || idx >= len(trimmed)-1 {
		return trimmed, "", false
	}
	suffix := strings.ToLower(trimmed[idx+1:])
	if suffix == "off" || !isSupportedEffort(suffix) {
		return trimmed, "", false
	}
	return trimmed[:idx], suffix, true
}

func normalizeEffortParenLabel(raw string) string {
	s := strings.ToLower(strings.TrimSpace(raw))
	s = strings.ReplaceAll(s, "-", "")
	s = strings.ReplaceAll(s, " ", "")
	if s == "extrahigh" {
		return "xhigh"
	}
	return s
}

type agyRawModelEntry struct {
	VariantID   string
	DisplayName string
	BaseID      string
	BaseName    string
	Effort      string
}

func parseAgyModelsRaw(raw string) ([]ModelOption, []agyRawModelEntry) {
	type group struct {
		opt        ModelOption
		firstSeen  string
		seenEffort map[string]bool
	}
	var order []string
	groups := make(map[string]*group)
	var entries []agyRawModelEntry

	for _, rawLine := range strings.Split(strings.ReplaceAll(raw, "\r\n", "\n"), "\n") {
		// Handle CR-overwritten spinner frames if stdout/stderr were ever combined.
		if cr := strings.LastIndexByte(rawLine, '\r'); cr >= 0 {
			rawLine = rawLine[cr+1:]
		}
		line := strings.TrimSpace(rawLine)
		if line == "" || strings.Contains(line, "Fetching available models") {
			continue
		}

		var variantID, displayName string
		if tab := strings.IndexByte(line, '\t'); tab >= 0 {
			variantID = strings.TrimSpace(line[:tab])
			displayName = strings.TrimSpace(line[tab+1:])
		} else {
			fields := strings.Fields(line)
			if len(fields) == 0 {
				continue
			}
			variantID = fields[0]
			if len(fields) > 1 {
				displayName = strings.TrimSpace(strings.TrimPrefix(line, variantID))
			}
		}
		if variantID == "" || strings.ContainsAny(variantID, " \t") {
			continue
		}
		if displayName == "" {
			displayName = variantID
		}

		baseID := variantID
		baseName := displayName
		effort := ""

		if candBase, candEffort, ok := splitModelEffortSuffix(variantID); ok {
			if displayName == variantID {
				baseID = candBase
				baseName = candBase
				effort = candEffort
			} else if openParen := strings.LastIndex(displayName, " ("); openParen > 0 && strings.HasSuffix(displayName, ")") {
				parenContent := displayName[openParen+2 : len(displayName)-1]
				if normalizeEffortParenLabel(parenContent) == candEffort {
					baseID = candBase
					baseName = strings.TrimSpace(displayName[:openParen])
					effort = candEffort
				}
			}
		}

		entries = append(entries, agyRawModelEntry{
			VariantID:   variantID,
			DisplayName: displayName,
			BaseID:      baseID,
			BaseName:    baseName,
			Effort:      effort,
		})

		g, exists := groups[baseID]
		if !exists {
			g = &group{
				opt: ModelOption{
					ID:   baseID,
					Name: baseName,
				},
				seenEffort: make(map[string]bool),
			}
			groups[baseID] = g
			order = append(order, baseID)
		}
		if effort != "" && !g.seenEffort[effort] {
			g.seenEffort[effort] = true
			g.opt.Efforts = append(g.opt.Efforts, effort)
			if g.firstSeen == "" {
				g.firstSeen = effort
			}
		}
	}

	out := make([]ModelOption, 0, len(order))
	for _, id := range order {
		g := groups[id]
		if len(g.opt.Efforts) > 0 {
			sort.SliceStable(g.opt.Efforts, func(i, j int) bool {
				ri, rj := effortRank(g.opt.Efforts[i]), effortRank(g.opt.Efforts[j])
				if ri != rj {
					return ri < rj
				}
				return g.opt.Efforts[i] < g.opt.Efforts[j]
			})
			defEff := g.firstSeen
			if defEff == "low" {
				switch {
				case g.seenEffort["high"]:
					defEff = "high"
				case g.seenEffort["medium"]:
					defEff = "medium"
				}
			}
			g.opt.DefaultEffort = defEff
		}
		out = append(out, g.opt)
	}
	return out, entries
}

// ParseAgyModelsOutput parses the stdout of `agy models` into grouped logical models
// and their supported reasoning effort tiers.
func ParseAgyModelsOutput(raw string) []ModelOption {
	models, _ := parseAgyModelsRaw(raw)
	return models
}

func resolveAgySelectionAgainstCatalog(rawModel, rawEffort string, models []ModelOption, entries []agyRawModelEntry) (string, string) {
	model := strings.TrimSpace(rawModel)
	effort := strings.ToLower(strings.TrimSpace(rawEffort))
	if model == "" {
		return "", effort
	}
	for _, e := range entries {
		if strings.EqualFold(e.VariantID, model) || strings.EqualFold(e.DisplayName, model) {
			if effort == "" {
				effort = e.Effort
			}
			return e.BaseID, effort
		}
	}
	for _, opt := range models {
		if strings.EqualFold(opt.ID, model) || strings.EqualFold(opt.Name, model) {
			return opt.ID, effort
		}
	}
	if effort == "" {
		if base, suff, ok := splitModelEffortSuffix(model); ok {
			for _, opt := range models {
				if strings.EqualFold(opt.ID, base) && containsString(opt.Efforts, suff) {
					return opt.ID, suff
				}
			}
		}
	}
	return model, effort
}

func containsString(list []string, target string) bool {
	for _, item := range list {
		if item == target {
			return true
		}
	}
	return false
}

// BackendModelSnapshot holds discovered models and optional resolved defaults for a backend.
type BackendModelSnapshot struct {
	Models        []ModelOption
	DefaultModel  string
	DefaultEffort string
	entries       []agyRawModelEntry
}

// ModelCatalog discovers selectable models and effort tiers for supported backends.
type ModelCatalog interface {
	Snapshot(ctx context.Context, backendID string, forceRefresh bool) BackendModelSnapshot
	CachedSnapshot(backendID string) BackendModelSnapshot
}

// LiveModelCatalog caches live `agy models` discovery and resolves defaults from agy CLI settings.
type LiveModelCatalog struct {
	ttl             time.Duration
	failureCooldown time.Duration
	fetchTimeout    time.Duration
	fetchAgyRaw     func(ctx context.Context) (string, error)
	readAgyCfg      func() string

	mu            sync.Mutex
	closed        bool
	cancelAll     context.CancelFunc
	baseCtx       context.Context
	agyModels     []ModelOption
	agyRaw        []agyRawModelEntry
	fetchedAt     time.Time
	lastAttemptAt time.Time
	hasData       bool
	inFlight      chan struct{}
}

// NewLiveModelCatalog creates a cached live catalog backed by `agy models` and ~/.gemini/antigravity-cli/settings.json.
func NewLiveModelCatalog() *LiveModelCatalog {
	ctx, cancel := context.WithCancel(context.Background())
	return &LiveModelCatalog{
		ttl:             10 * time.Minute,
		failureCooldown: 30 * time.Second,
		fetchTimeout:    8 * time.Second,
		fetchAgyRaw:     runAgyModelsCLI,
		readAgyCfg:      readAgyConfiguredModel,
		baseCtx:         ctx,
		cancelAll:       cancel,
	}
}

// WarmAsync starts an asynchronous discovery of available Antigravity models on daemon startup.
func (c *LiveModelCatalog) WarmAsync() {
	if c == nil {
		return
	}
	go func() {
		_, _ = c.ensureAgyModels(c.baseCtx, false)
	}()
}

// Close cancels any in-flight model discovery probes.
func (c *LiveModelCatalog) Close() {
	if c == nil {
		return
	}
	c.mu.Lock()
	c.closed = true
	cancel := c.cancelAll
	c.mu.Unlock()
	if cancel != nil {
		cancel()
	}
}

// CachedSnapshot returns the currently cached catalog without spawning a subprocess.
func (c *LiveModelCatalog) CachedSnapshot(backendID string) BackendModelSnapshot {
	if c == nil || strings.ToLower(strings.TrimSpace(backendID)) != "agy" {
		return BackendModelSnapshot{}
	}
	c.mu.Lock()
	models := cloneModelOptions(c.agyModels)
	entries := append([]agyRawModelEntry(nil), c.agyRaw...)
	c.mu.Unlock()
	return c.buildAgySnapshot(models, entries)
}

// Snapshot returns discovered models for backendID, using a TTL cache unless forceRefresh is true.
func (c *LiveModelCatalog) Snapshot(ctx context.Context, backendID string, forceRefresh bool) BackendModelSnapshot {
	if c == nil || strings.ToLower(strings.TrimSpace(backendID)) != "agy" {
		return BackendModelSnapshot{}
	}
	models, entries := c.ensureAgyModels(ctx, forceRefresh)
	return c.buildAgySnapshot(models, entries)
}

func (c *LiveModelCatalog) buildAgySnapshot(models []ModelOption, entries []agyRawModelEntry) BackendModelSnapshot {
	snap := BackendModelSnapshot{
		Models:  models,
		entries: entries,
	}
	if c.readAgyCfg != nil {
		if cfgModel := strings.TrimSpace(c.readAgyCfg()); cfgModel != "" {
			defModel, defEffort := resolveAgySelectionAgainstCatalog(cfgModel, "", models, entries)
			snap.DefaultModel = defModel
			snap.DefaultEffort = defEffort
		}
	}
	return snap
}

func (c *LiveModelCatalog) ensureAgyModels(ctx context.Context, forceRefresh bool) ([]ModelOption, []agyRawModelEntry) {
	if ctx == nil {
		ctx = context.Background()
	}
	for {
		c.mu.Lock()
		if c.closed {
			models := cloneModelOptions(c.agyModels)
			entries := append([]agyRawModelEntry(nil), c.agyRaw...)
			c.mu.Unlock()
			return models, entries
		}
		fresh := c.hasData && !forceRefresh && time.Since(c.fetchedAt) < c.ttl
		inCooldown := !forceRefresh && !c.lastAttemptAt.IsZero() && c.failureCooldown > 0 && time.Since(c.lastAttemptAt) < c.failureCooldown
		if fresh || inCooldown {
			models := cloneModelOptions(c.agyModels)
			entries := append([]agyRawModelEntry(nil), c.agyRaw...)
			c.mu.Unlock()
			return models, entries
		}
		if c.inFlight != nil {
			waitCh := c.inFlight
			c.mu.Unlock()
			select {
			case <-waitCh:
				// The in-flight fetch just finished; return the freshly updated cache without looping a forceRefresh.
				forceRefresh = false
				continue
			case <-ctx.Done():
				c.mu.Lock()
				models := cloneModelOptions(c.agyModels)
				entries := append([]agyRawModelEntry(nil), c.agyRaw...)
				c.mu.Unlock()
				return models, entries
			}
		}
		doneCh := make(chan struct{})
		c.inFlight = doneCh
		fetchFn := c.fetchAgyRaw
		timeout := c.fetchTimeout
		baseCtx := c.baseCtx
		c.mu.Unlock()

		if timeout <= 0 {
			timeout = 8 * time.Second
		}
		runCtx, cancel := context.WithTimeout(baseCtx, timeout)
		var raw string
		var fetchErr error
		if fetchFn != nil {
			raw, fetchErr = fetchFn(runCtx)
		} else {
			fetchErr = errors.New("no agy model fetcher configured")
		}
		cancel()

		c.mu.Lock()
		c.lastAttemptAt = time.Now()
		if fetchErr == nil {
			parsedModels, parsedEntries := parseAgyModelsRaw(raw)
			if len(parsedModels) > 0 {
				c.agyModels = parsedModels
				c.agyRaw = parsedEntries
				c.fetchedAt = time.Now()
				c.hasData = true
			}
		}
		models := cloneModelOptions(c.agyModels)
		entries := append([]agyRawModelEntry(nil), c.agyRaw...)
		c.inFlight = nil
		close(doneCh)
		c.mu.Unlock()
		return models, entries
	}
}

func cloneModelOptions(in []ModelOption) []ModelOption {
	if len(in) == 0 {
		return nil
	}
	out := make([]ModelOption, len(in))
	for i, m := range in {
		out[i] = ModelOption{
			ID:            m.ID,
			Name:          m.Name,
			DefaultEffort: m.DefaultEffort,
		}
		if len(m.Efforts) > 0 {
			out[i].Efforts = append([]string(nil), m.Efforts...)
		}
	}
	return out
}

func runAgyModelsCLI(ctx context.Context) (string, error) {
	bin, err := exec.LookPath("agy")
	if err != nil {
		return "", err
	}
	cmd := exec.CommandContext(ctx, bin, "models")
	cmd.Env = os.Environ()
	var stdout bytes.Buffer
	var stderr limitedBuffer
	stderr.limit = 4096
	cmd.Stdout = &stdout
	cmd.Stderr = &stderr
	if err := cmd.Run(); err != nil {
		return "", fmt.Errorf("agy models: %w (%s)", err, strings.TrimSpace(stderr.String()))
	}
	return stdout.String(), nil
}

func readAgyConfiguredModel() string {
	home, err := os.UserHomeDir()
	if err != nil || strings.TrimSpace(home) == "" {
		return ""
	}
	return readAgyConfiguredModelFromPath(filepath.Join(home, ".gemini", "antigravity-cli", "settings.json"))
}

func readAgyConfiguredModelFromPath(path string) string {
	b, err := os.ReadFile(path)
	if err != nil {
		return ""
	}
	var cfg struct {
		Model string `json:"model"`
	}
	if json.Unmarshal(b, &cfg) != nil {
		return ""
	}
	return strings.TrimSpace(cfg.Model)
}

// ListBackends inspects PATH and reports all supported coding agent CLIs.
func ListBackends(defaultBackend, defaultModel string) []BackendInfo {
	return listBackendsWithCatalog(context.Background(), defaultBackend, defaultModel, "", nil, QwenConfig{}, false)
}

func listBackendsWithCatalog(
	ctx context.Context,
	defaultBackend string,
	defaultModel string,
	defaultEffort string,
	catalog ModelCatalog,
	qwenCfg QwenConfig,
	forceRefresh bool,
) []BackendInfo {
	def, err := NormalizeBackend(defaultBackend, "agy")
	if err != nil {
		def = "agy"
	}
	normDefaultModel := strings.TrimSpace(defaultModel)
	normDefaultEffort, _ := NormalizeEffort(defaultEffort)

	out := make([]BackendInfo, 0, len(SupportedBackends))
	for _, b := range SupportedBackends {
		if b.ID == "qwen" {
			bin := b.Binary
			if u := strings.TrimSpace(qwenCfg.BaseURL); u != "" {
				bin = u
			}
			info := BackendInfo{
				ID:            b.ID,
				Name:          b.Name,
				Binary:        bin,
				Available:     qwenCfg.Enabled(),
				IsDefault:     b.ID == def,
				ReadOnly:      true,
				DefaultModel:  qwenCfg.ResolvedModel(),
				DefaultEffort: DefaultQwenEffort,
				Models:        qwenCfg.ModelOptions(),
			}
			out = append(out, info)
			continue
		}

		resolved, lookErr := exec.LookPath(b.Binary)
		bin := b.Binary
		avail := lookErr == nil
		if avail && resolved != "" {
			bin = resolved
		}
		info := BackendInfo{
			ID:        b.ID,
			Name:      b.Name,
			Binary:    bin,
			Available: avail,
			IsDefault: b.ID == def,
			ReadOnly:  b.ReadOnly,
		}
		if info.IsDefault {
			info.DefaultModel = normDefaultModel
			if b.ID == "agy" {
				info.DefaultEffort = normDefaultEffort
			}
		}
		if catalog != nil && info.Available {
			snap := catalog.Snapshot(ctx, b.ID, forceRefresh)
			if len(snap.Models) > 0 {
				info.Models = snap.Models
			}
			if b.ID == "agy" {
				if info.DefaultModel != "" {
					resolvedModel, resolvedEffort := resolveAgySelectionAgainstCatalog(
						info.DefaultModel,
						info.DefaultEffort,
						snap.Models,
						snap.entries,
					)
					info.DefaultModel = resolvedModel
					info.DefaultEffort = resolvedEffort
				} else if snap.DefaultModel != "" {
					info.DefaultModel = snap.DefaultModel
					if info.DefaultEffort == "" {
						info.DefaultEffort = snap.DefaultEffort
					}
				}
			}
		}
		out = append(out, info)
	}
	return out
}

// CLIRunner executes real local coding agent CLIs (`agy`, `claude`, `codex`, `opencode`).
type CLIRunner struct{}

// cliCommandSpec describes a concrete local CLI command to invoke for an agent run.
type cliCommandSpec struct {
	Backend         string
	Binary          string
	Args            []string
	StdinText       string
	InitialProgress string
}

func buildCLICommand(req RunRequest) (cliCommandSpec, error) {
	backend, err := NormalizeBackend(req.Backend, "agy")
	if err != nil {
		return cliCommandSpec{}, err
	}
	model, err := ValidateModelName(req.Model)
	if err != nil {
		return cliCommandSpec{}, err
	}
	effort, err := NormalizeEffort(req.Effort)
	if err != nil {
		return cliCommandSpec{}, err
	}
	switch backend {
	case "qwen":
		return cliCommandSpec{}, fmt.Errorf("qwen backend runs directly over HTTP for read-only questions only")
	case "agy":
		if effort == "off" {
			return cliCommandSpec{}, fmt.Errorf("effort %q is not supported for Antigravity (agy)", effort)
		}
		bin, err := exec.LookPath("agy")
		if err != nil {
			return cliCommandSpec{}, fmt.Errorf("agy binary not found in PATH: %w", err)
		}
		// If both a suffixed model variant (e.g. "gemini-4-neon-high") and an explicit --effort
		// are supplied, strip the suffix so agy does not reject the combination as conflicting.
		if effort != "" && model != "" {
			if base, _, ok := splitModelEffortSuffix(model); ok {
				model = base
			}
		}
		mode := "accept-edits"
		if req.ReadOnly {
			mode = "auto"
		}
		args := []string{
			"--mode", mode,
			"--dangerously-skip-permissions",
			"--disable-slash-commands",
			"--output-format", "stream-json",
		}
		if model != "" {
			args = append(args, "--model", model)
		}
		if effort != "" {
			args = append(args, "--effort", effort)
		}
		// Attach prompt directly to --print=... so prompts starting with '-' are never parsed as flags.
		args = append(args, "--print="+req.Prompt)
		return cliCommandSpec{
			Backend: backend,
			Binary:  bin,
			Args:    args,
		}, nil

	case "claude":
		bin, err := exec.LookPath("claude")
		if err != nil {
			return cliCommandSpec{}, fmt.Errorf("claude binary not found in PATH: %w", err)
		}
		var args []string
		if req.ReadOnly {
			args = []string{
				"--disallowed-tools", "Edit,Write,NotebookEdit",
				"--dangerously-skip-permissions",
				"--output-format", "text",
			}
		} else {
			args = []string{
				"--permission-mode", "acceptEdits",
				"--dangerously-skip-permissions",
				"--output-format", "text",
			}
		}
		if model != "" {
			args = append(args, "--model", model)
		}
		args = append(args, "-p", req.Prompt)
		initMsg := "Running Claude Code in isolated worktree..."
		if req.ReadOnly {
			initMsg = "Running Claude Code in isolated read-only worktree..."
		}
		return cliCommandSpec{
			Backend:         backend,
			Binary:          bin,
			Args:            args,
			InitialProgress: initMsg,
		}, nil

	case "codex":
		bin, err := exec.LookPath("codex")
		if err != nil {
			return cliCommandSpec{}, fmt.Errorf("codex binary not found in PATH: %w", err)
		}
		sandbox := "workspace-write"
		if req.ReadOnly {
			sandbox = "read-only"
		}
		args := []string{
			"exec",
			"--cd", req.Workdir,
			"--sandbox", sandbox,
			"--color", "never",
		}
		if model != "" {
			args = append(args, "--model", model)
		}
		args = append(args, "-")
		initMsg := "Running Codex CLI in isolated worktree..."
		if req.ReadOnly {
			initMsg = "Running Codex CLI in read-only sandbox..."
		}
		return cliCommandSpec{
			Backend:         backend,
			Binary:          bin,
			Args:            args,
			StdinText:       req.Prompt,
			InitialProgress: initMsg,
		}, nil

	case "opencode":
		bin, err := exec.LookPath("opencode")
		if err != nil {
			return cliCommandSpec{}, fmt.Errorf("opencode binary not found in PATH: %w", err)
		}
		args := []string{
			"run",
			"--auto",
			"--dir", req.Workdir,
		}
		if model != "" {
			args = append(args, "--model", model)
		}
		args = append(args, "--", req.Prompt)
		initMsg := "Running OpenCode in isolated worktree..."
		if req.ReadOnly {
			initMsg = "Running OpenCode in isolated read-only worktree..."
		}
		return cliCommandSpec{
			Backend:         backend,
			Binary:          bin,
			Args:            args,
			InitialProgress: initMsg,
		}, nil

	default:
		return cliCommandSpec{}, fmt.Errorf("unsupported backend %q", backend)
	}
}

type agyStreamParser struct {
	readOnly         bool
	finalResponse    string
	streamedResponse strings.Builder
	resultStatus     string
	sawResultEvent   bool
	rawOut           limitedBuffer
	lastStepIdx      int
	lastStepType     string
}

func newAgyStreamParser(readOnly bool) *agyStreamParser {
	p := &agyStreamParser{
		readOnly:    readOnly,
		lastStepIdx: -1,
	}
	p.rawOut.limit = 65536
	return p
}

func (p *agyStreamParser) FeedLine(rawLine string, onProgress func(string)) {
	line := strings.TrimSpace(rawLine)
	if line == "" {
		return
	}
	_, _ = p.rawOut.Write([]byte(line + "\n"))

	var ev struct {
		Event      string `json:"event"`
		StepUpdate *struct {
			StepIndex int    `json:"step_index"`
			State     string `json:"state"`
			StepType  string `json:"step_type"`
			TextDelta string `json:"text_delta"`
		} `json:"step_update"`
		Result *struct {
			Status   string `json:"status"`
			Response string `json:"response"`
			Error    string `json:"error"`
		} `json:"result"`
	}
	if json.Unmarshal([]byte(line), &ev) != nil {
		return
	}

	switch ev.Event {
	case "init":
		emitProgress(onProgress, "agy session started")
	case "step_update":
		if ev.StepUpdate != nil {
			st := strings.TrimSpace(ev.StepUpdate.StepType)
			if strings.EqualFold(st, "agent_response") && ev.StepUpdate.TextDelta != "" && p.streamedResponse.Len() < 131072 {
				p.streamedResponse.WriteString(ev.StepUpdate.TextDelta)
			}
			if st != "" && st != "user_input" && st != "system_message" && (ev.StepUpdate.StepIndex != p.lastStepIdx || st != p.lastStepType) {
				p.lastStepIdx = ev.StepUpdate.StepIndex
				p.lastStepType = st
				emitProgress(onProgress, formatStepLabel("agy", st, p.readOnly))
			}
		}
	case "result":
		if ev.Result != nil {
			p.sawResultEvent = true
			p.resultStatus = strings.ToUpper(strings.TrimSpace(ev.Result.Status))
			if resp := strings.TrimSpace(ev.Result.Response); resp != "" {
				p.finalResponse = resp
			}
			if ev.Result.Error != "" && p.finalResponse == "" {
				p.finalResponse = strings.TrimSpace(ev.Result.Error)
			}
		}
	}
}

func (p *agyStreamParser) HasTerminalSuccess() bool {
	if !p.sawResultEvent {
		return false
	}
	return p.resultStatus == "" || p.resultStatus == "SUCCESS" || p.resultStatus == "OK"
}

func (p *agyStreamParser) Finalize(stderrText string, waitErr error) (RunResult, error) {
	finalResponse := p.finalResponse
	if finalResponse == "" {
		finalResponse = strings.TrimSpace(p.streamedResponse.String())
	}
	if waitErr != nil {
		errMsg := strings.TrimSpace(stderrText)
		if errMsg == "" {
			errMsg = strings.TrimSpace(finalResponse)
		}
		if errMsg == "" {
			errMsg = strings.TrimSpace(p.rawOut.String())
		}
		return RunResult{Summary: finalResponse, Response: finalResponse, Output: p.rawOut.String()}, fmt.Errorf("agy exited with error (%v): %s", waitErr, truncateText(errMsg, 600))
	}
	if p.resultStatus != "" && p.resultStatus != "SUCCESS" && p.resultStatus != "OK" {
		return RunResult{Summary: finalResponse, Response: finalResponse, Output: p.rawOut.String()}, fmt.Errorf("agy finished with status %s: %s", p.resultStatus, truncateText(finalResponse, 600))
	}

	fullResp := strings.TrimSpace(finalResponse)
	summary := fullResp
	if summary == "" && !p.readOnly {
		summary = "Antigravity completed edit."
	}
	return RunResult{
		Summary:  truncateText(summary, 1200),
		Response: truncateText(fullResp, 65536),
		Output:   p.rawOut.String(),
	}, nil
}

func finalizeSimpleTextOutput(label string, readOnly bool, stdoutText, stderrText string, waitErr error) (RunResult, error) {
	if waitErr != nil {
		detail := strings.TrimSpace(stderrText)
		if detail == "" {
			detail = strings.TrimSpace(stdoutText)
		}
		return RunResult{Output: stdoutText}, fmt.Errorf("%s exited with error (%v): %s", label, waitErr, truncateText(detail, 600))
	}
	out := strings.TrimSpace(stdoutText)
	summary := out
	if summary == "" && !readOnly {
		summary = fmt.Sprintf("%s completed edit.", label)
	}
	return RunResult{
		Summary:  truncateText(summary, 1200),
		Response: truncateText(out, 65536),
		Output:   out,
	}, nil
}

// Run executes the selected coding agent CLI non-interactively in req.Workdir.
func (CLIRunner) Run(ctx context.Context, req RunRequest) (RunResult, error) {
	spec, err := buildCLICommand(req)
	if err != nil {
		return RunResult{}, err
	}
	if spec.Backend == "agy" {
		return runAgySpec(ctx, spec, req)
	}
	emitProgress(req.OnProgress, spec.InitialProgress)
	return runSimpleTextCLI(ctx, spec.Backend, spec.Binary, spec.Args, req.Workdir, spec.StdinText, req.ReadOnly)
}

func runAgySpec(ctx context.Context, spec cliCommandSpec, req RunRequest) (RunResult, error) {
	cmd := exec.CommandContext(ctx, spec.Binary, spec.Args...)
	cmd.Dir = req.Workdir
	cmd.Env = os.Environ()

	stdout, err := cmd.StdoutPipe()
	if err != nil {
		return RunResult{}, err
	}
	var stderrBuf limitedBuffer
	stderrBuf.limit = 8192
	cmd.Stderr = &stderrBuf

	if err := cmd.Start(); err != nil {
		return RunResult{}, fmt.Errorf("start agy: %w", err)
	}

	parser := newAgyStreamParser(req.ReadOnly)
	sc := bufio.NewScanner(stdout)
	sc.Buffer(make([]byte, 64*1024), 4*1024*1024)
	for sc.Scan() {
		parser.FeedLine(sc.Text(), req.OnProgress)
	}

	waitErr := cmd.Wait()
	if waitErr != nil {
		if errors.Is(ctx.Err(), context.Canceled) {
			return RunResult{}, context.Canceled
		}
		if errors.Is(ctx.Err(), context.DeadlineExceeded) {
			return RunResult{}, context.DeadlineExceeded
		}
	}
	return parser.Finalize(stderrBuf.String(), waitErr)
}

func runSimpleTextCLI(ctx context.Context, label, bin string, args []string, workdir, stdinText string, readOnly bool) (RunResult, error) {
	cmd := exec.CommandContext(ctx, bin, args...)
	cmd.Dir = workdir
	cmd.Env = os.Environ()
	if stdinText != "" {
		cmd.Stdin = strings.NewReader(stdinText)
	}
	var stdoutBuf, stderrBuf limitedBuffer
	stdoutBuf.limit = 131072
	stderrBuf.limit = 8192
	cmd.Stdout = &stdoutBuf
	cmd.Stderr = &stderrBuf

	waitErr := cmd.Run()
	if waitErr != nil {
		if errors.Is(ctx.Err(), context.Canceled) {
			return RunResult{}, context.Canceled
		}
		if errors.Is(ctx.Err(), context.DeadlineExceeded) {
			return RunResult{}, context.DeadlineExceeded
		}
	}
	return finalizeSimpleTextOutput(label, readOnly, stdoutBuf.String(), stderrBuf.String(), waitErr)
}

func formatStepLabel(backend, stepType string, readOnly bool) string {
	cleaned := strings.ReplaceAll(strings.TrimSpace(stepType), "_", " ")
	switch strings.ToLower(strings.TrimSpace(stepType)) {
	case "thinking":
		return backend + ": reasoning..."
	case "agent_response":
		if readOnly {
			return backend + ": writing answer..."
		}
		return backend + ": working..."
	case "tool":
		if readOnly {
			return backend + ": inspecting files..."
		}
		return backend + ": inspecting/editing files..."
	default:
		return backend + ": " + cleaned
	}
}

func emitProgress(fn func(string), msg string) {
	if fn != nil && strings.TrimSpace(msg) != "" {
		fn(strings.TrimSpace(msg))
	}
}

func truncateText(s string, maxChars int) string {
	s = strings.TrimSpace(s)
	if maxChars <= 0 || len(s) <= maxChars {
		return s
	}
	runes := []rune(s)
	if len(runes) <= maxChars {
		return s
	}
	return strings.TrimSpace(string(runes[:maxChars])) + "..."
}

type limitedBuffer struct {
	mu    sync.Mutex
	buf   bytes.Buffer
	limit int
}

func (b *limitedBuffer) Write(p []byte) (int, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.limit <= 0 {
		return b.buf.Write(p)
	}
	rem := b.limit - b.buf.Len()
	if rem > 0 {
		if len(p) <= rem {
			_, _ = b.buf.Write(p)
		} else {
			_, _ = b.buf.Write(p[:rem])
		}
	}
	return len(p), nil
}

func (b *limitedBuffer) String() string {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.String()
}

var _ io.Writer = (*limitedBuffer)(nil)
