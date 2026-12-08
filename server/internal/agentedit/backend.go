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

// Run executes the selected coding agent CLI non-interactively in req.Workdir.
func (CLIRunner) Run(ctx context.Context, req RunRequest) (RunResult, error) {
	backend, err := NormalizeBackend(req.Backend, "agy")
	if err != nil {
		return RunResult{}, err
	}
	switch backend {
	case "agy":
		return runAgy(ctx, req)
	case "claude":
		return runClaude(ctx, req)
	case "codex":
		return runCodex(ctx, req)
	case "opencode":
		return runOpenCode(ctx, req)
	default:
		return RunResult{}, fmt.Errorf("unsupported backend %q", backend)
	}
}

func runAgy(ctx context.Context, req RunRequest) (RunResult, error) {
	bin, err := exec.LookPath("agy")
	if err != nil {
		return RunResult{}, fmt.Errorf("agy binary not found in PATH: %w", err)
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
	if model := strings.TrimSpace(req.Model); model != "" {
		args = append(args, "--model", model)
	}
	// Attach prompt directly to --print=... so prompts starting with '-' are never parsed as flags.
	args = append(args, "--print="+req.Prompt)

	cmd := exec.CommandContext(ctx, bin, args...)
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

	var (
		finalResponse    string
		streamedResponse strings.Builder
		resultStatus     string
		rawOut           limitedBuffer
		lastStepIdx      = -1
		lastStepType     string
	)
	rawOut.limit = 65536

	sc := bufio.NewScanner(stdout)
	sc.Buffer(make([]byte, 64*1024), 4*1024*1024)
	for sc.Scan() {
		line := strings.TrimSpace(sc.Text())
		if line == "" {
			continue
		}
		_, _ = rawOut.Write([]byte(line + "\n"))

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
			continue
		}

		switch ev.Event {
		case "init":
			emitProgress(req.OnProgress, "agy session started")
		case "step_update":
			if ev.StepUpdate != nil {
				st := strings.TrimSpace(ev.StepUpdate.StepType)
				if strings.EqualFold(st, "agent_response") && ev.StepUpdate.TextDelta != "" && streamedResponse.Len() < 131072 {
					streamedResponse.WriteString(ev.StepUpdate.TextDelta)
				}
				if st != "" && st != "user_input" && st != "system_message" && (ev.StepUpdate.StepIndex != lastStepIdx || st != lastStepType) {
					lastStepIdx = ev.StepUpdate.StepIndex
					lastStepType = st
					emitProgress(req.OnProgress, formatStepLabel("agy", st, req.ReadOnly))
				}
			}
		case "result":
			if ev.Result != nil {
				resultStatus = strings.ToUpper(strings.TrimSpace(ev.Result.Status))
				if resp := strings.TrimSpace(ev.Result.Response); resp != "" {
					finalResponse = resp
				}
				if ev.Result.Error != "" && finalResponse == "" {
					finalResponse = strings.TrimSpace(ev.Result.Error)
				}
			}
		}
	}

	waitErr := cmd.Wait()
	if finalResponse == "" {
		finalResponse = strings.TrimSpace(streamedResponse.String())
	}
	if waitErr != nil {
		if errors.Is(ctx.Err(), context.Canceled) {
			return RunResult{}, context.Canceled
		}
		if errors.Is(ctx.Err(), context.DeadlineExceeded) {
			return RunResult{}, context.DeadlineExceeded
		}
		errMsg := strings.TrimSpace(stderrBuf.String())
		if errMsg == "" {
			errMsg = strings.TrimSpace(finalResponse)
		}
		if errMsg == "" {
			errMsg = strings.TrimSpace(rawOut.String())
		}
		return RunResult{Summary: finalResponse, Response: finalResponse, Output: rawOut.String()}, fmt.Errorf("agy exited with error (%v): %s", waitErr, truncateText(errMsg, 600))
	}
	if resultStatus != "" && resultStatus != "SUCCESS" && resultStatus != "OK" {
		return RunResult{Summary: finalResponse, Response: finalResponse, Output: rawOut.String()}, fmt.Errorf("agy finished with status %s: %s", resultStatus, truncateText(finalResponse, 600))
	}

	fullResp := strings.TrimSpace(finalResponse)
	summary := fullResp
	if summary == "" && !req.ReadOnly {
		summary = "Antigravity completed edit."
	}
	return RunResult{
		Summary:  truncateText(summary, 1200),
		Response: truncateText(fullResp, 65536),
		Output:   rawOut.String(),
	}, nil
}

func runClaude(ctx context.Context, req RunRequest) (RunResult, error) {
	bin, err := exec.LookPath("claude")
	if err != nil {
		return RunResult{}, fmt.Errorf("claude binary not found in PATH: %w", err)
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
	if model := strings.TrimSpace(req.Model); model != "" {
		args = append(args, "--model", model)
	}
	args = append(args, "-p", req.Prompt)
	if req.ReadOnly {
		emitProgress(req.OnProgress, "Running Claude Code in isolated read-only worktree...")
	} else {
		emitProgress(req.OnProgress, "Running Claude Code in isolated worktree...")
	}
	return runSimpleTextCLI(ctx, "claude", bin, args, req.Workdir, "", req.ReadOnly)
}

func runCodex(ctx context.Context, req RunRequest) (RunResult, error) {
	bin, err := exec.LookPath("codex")
	if err != nil {
		return RunResult{}, fmt.Errorf("codex binary not found in PATH: %w", err)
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
	if model := strings.TrimSpace(req.Model); model != "" {
		args = append(args, "--model", model)
	}
	args = append(args, "-")
	if req.ReadOnly {
		emitProgress(req.OnProgress, "Running Codex CLI in read-only sandbox...")
	} else {
		emitProgress(req.OnProgress, "Running Codex CLI in isolated worktree...")
	}
	return runSimpleTextCLI(ctx, "codex", bin, args, req.Workdir, req.Prompt, req.ReadOnly)
}

func runOpenCode(ctx context.Context, req RunRequest) (RunResult, error) {
	bin, err := exec.LookPath("opencode")
	if err != nil {
		return RunResult{}, fmt.Errorf("opencode binary not found in PATH: %w", err)
	}
	args := []string{
		"run",
		"--auto",
		"--dir", req.Workdir,
	}
	if model := strings.TrimSpace(req.Model); model != "" {
		args = append(args, "--model", model)
	}
	args = append(args, "--", req.Prompt)
	if req.ReadOnly {
		emitProgress(req.OnProgress, "Running OpenCode in isolated read-only worktree...")
	} else {
		emitProgress(req.OnProgress, "Running OpenCode in isolated worktree...")
	}
	return runSimpleTextCLI(ctx, "opencode", bin, args, req.Workdir, "", req.ReadOnly)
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

	if err := cmd.Run(); err != nil {
		if errors.Is(ctx.Err(), context.Canceled) {
			return RunResult{}, context.Canceled
		}
		if errors.Is(ctx.Err(), context.DeadlineExceeded) {
			return RunResult{}, context.DeadlineExceeded
		}
		detail := strings.TrimSpace(stderrBuf.String())
		if detail == "" {
			detail = strings.TrimSpace(stdoutBuf.String())
		}
		return RunResult{Output: stdoutBuf.String()}, fmt.Errorf("%s exited with error (%v): %s", label, err, truncateText(detail, 600))
	}
	out := strings.TrimSpace(stdoutBuf.String())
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
