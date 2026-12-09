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
	"strings"
	"sync"
)

// BackendInfo describes one coding agent CLI available to revued.
type BackendInfo struct {
	ID           string `json:"id"`
	Name         string `json:"name"`
	Binary       string `json:"binary"`
	Available    bool   `json:"available"`
	IsDefault    bool   `json:"isDefault"`
	DefaultModel string `json:"defaultModel,omitempty"`
}

// RunRequest is passed to an agent Runner to execute a prompt inside an isolated worktree.
type RunRequest struct {
	Backend    string
	Model      string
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
	ID     string
	Name   string
	Binary string
}{
	{ID: "agy", Name: "Antigravity (agy)", Binary: "agy"},
	{ID: "claude", Name: "Claude Code", Binary: "claude"},
	{ID: "codex", Name: "Codex CLI", Binary: "codex"},
	{ID: "opencode", Name: "OpenCode", Binary: "opencode"},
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
	return "", fmt.Errorf("unsupported agent backend %q (supported: agy, claude, codex, opencode)", raw)
}

// ListBackends inspects PATH and reports all supported coding agent CLIs.
func ListBackends(defaultBackend, defaultModel string) []BackendInfo {
	def, err := NormalizeBackend(defaultBackend, "agy")
	if err != nil {
		def = "agy"
	}
	out := make([]BackendInfo, 0, len(SupportedBackends))
	for _, b := range SupportedBackends {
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
		}
		if info.IsDefault && defaultModel != "" {
			info.DefaultModel = defaultModel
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
	model := strings.TrimSpace(req.Model)
	switch backend {
	case "agy":
		bin, err := exec.LookPath("agy")
		if err != nil {
			return cliCommandSpec{}, fmt.Errorf("agy binary not found in PATH: %w", err)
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
