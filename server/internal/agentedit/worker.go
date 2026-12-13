package agentedit

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"
)

const (
	maxWorkerStdoutBytes = 32 * 1024 * 1024 // 32 MiB per run (deleted upon completion)
	maxWorkerStderrBytes = 512 * 1024       // 512 KiB per run
)

// ErrDetached is returned by AttachRun when revued is shutting down cleanly
// without stopping or cancelling the detached agent worker.
var ErrDetached = errors.New("detached from running worker during server shutdown")

// WorkerSpec is the durable launch specification persisted in <runDir>/spec.json
// before spawning a detached revued worker process.
type WorkerSpec struct {
	RunID        string   `json:"runId"`
	Kind         string   `json:"kind"` // "question" or "edit"
	Backend      string   `json:"backend"`
	Model        string   `json:"model,omitempty"`
	Effort       string   `json:"effort,omitempty"`
	Workdir      string   `json:"workdir"`
	ReadOnly     bool     `json:"readOnly"`
	PromptPath   string   `json:"promptPath"`
	StdoutPath   string   `json:"stdoutPath"`
	StderrPath   string   `json:"stderrPath"`
	StatePath    string   `json:"statePath"`
	ResultPath   string   `json:"resultPath"`
	UnitName     string   `json:"unitName,omitempty"`
	ExtraEnv     []string `json:"extraEnv,omitempty"`
	DeadlineUnix int64    `json:"deadlineUnix"`
	TimeoutSec   int64    `json:"timeoutSec"`
	CreatedAt    string   `json:"createdAt"`
}

// WorkerState is written atomically by the detached worker into <runDir>/state.json
// so revued can monitor liveness and cancel the worker across server restarts.
type WorkerState struct {
	WorkerPID       int    `json:"workerPid"`
	WorkerStartTime string `json:"workerStartTime,omitempty"`
	AgentPID        int    `json:"agentPid,omitempty"`
	AgentPGID       int    `json:"agentPgid,omitempty"`
	AgentStartTime  string `json:"agentStartTime,omitempty"`
	UnitName        string `json:"unitName,omitempty"`
	StartedAt       string `json:"startedAt"`
}

// WorkerResult is written atomically by the detached worker into <runDir>/result.json
// once the agent CLI terminates, times out, or is cancelled.
type WorkerResult struct {
	Status      string `json:"status"` // "completed", "failed", "cancelled", "timed_out"
	ExitCode    int    `json:"exitCode"`
	Error       string `json:"error,omitempty"`
	CompletedAt string `json:"completedAt"`
}

// DetachedRunner launches coding agents inside an independent detached worker process
// (`revued -run-worker <runDir>`) so running agents survive revued restarts and can be
// seamlessly reattached and finalized when revued comes back up.
type DetachedRunner struct {
	StateDir         string
	WorkerExecutable string   // defaults to os.Executable()
	WorkerArgsPrefix []string // defaults to []string{"-run-worker"}
	UseSystemdRun    *bool    // nil = auto-detect systemd-run --user
}

func newDetachedRunner(stateDir string) *DetachedRunner {
	return &DetachedRunner{
		StateDir:         stateDir,
		WorkerArgsPrefix: []string{"-run-worker"},
	}
}

func (r *DetachedRunner) runsBaseDir() string {
	return filepath.Join(r.StateDir, "agent-runs")
}

// RunDir returns the deterministic directory for runID.
func (r *DetachedRunner) RunDir(runID string) string {
	return filepath.Join(r.runsBaseDir(), runID)
}

func newRunID() string {
	var raw [6]byte
	_, _ = rand.Read(raw[:])
	return "run_" + hex.EncodeToString(raw[:])
}

// PrepareRun writes prompt.txt and spec.json to <stateDir>/agent-runs/<runID>/
// before launching the detached worker.
func (r *DetachedRunner) PrepareRun(kind string, req RunRequest, timeout time.Duration) (WorkerSpec, string, error) {
	backend, err := NormalizeBackend(req.Backend, "agy")
	if err != nil {
		return WorkerSpec{}, "", err
	}
	model, err := ValidateModelName(req.Model)
	if err != nil {
		return WorkerSpec{}, "", err
	}
	effort, err := NormalizeEffort(req.Effort)
	if err != nil {
		return WorkerSpec{}, "", err
	}
	runID := newRunID()
	runDir := r.RunDir(runID)
	if err := os.MkdirAll(runDir, 0700); err != nil {
		return WorkerSpec{}, "", fmt.Errorf("create agent run dir: %w", err)
	}
	if timeout <= 0 {
		timeout = 10 * time.Minute
	}
	now := time.Now().UTC()
	spec := WorkerSpec{
		RunID:        runID,
		Kind:         kind,
		Backend:      backend,
		Model:        model,
		Effort:       effort,
		Workdir:      req.Workdir,
		ReadOnly:     req.ReadOnly,
		PromptPath:   filepath.Join(runDir, "prompt.txt"),
		StdoutPath:   filepath.Join(runDir, "stdout.log"),
		StderrPath:   filepath.Join(runDir, "stderr.log"),
		StatePath:    filepath.Join(runDir, "state.json"),
		ResultPath:   filepath.Join(runDir, "result.json"),
		ExtraEnv:     captureWorkerEnv(),
		DeadlineUnix: now.Add(timeout).Unix(),
		TimeoutSec:   int64(timeout.Seconds()),
		CreatedAt:    now.Format(time.RFC3339),
	}

	if err := writeFileAtomic(spec.PromptPath, []byte(req.Prompt), 0600); err != nil {
		_ = os.RemoveAll(runDir)
		return WorkerSpec{}, "", fmt.Errorf("write prompt: %w", err)
	}
	if err := writeJSONAtomic(filepath.Join(runDir, "spec.json"), spec); err != nil {
		_ = os.RemoveAll(runDir)
		return WorkerSpec{}, "", fmt.Errorf("write worker spec: %w", err)
	}
	return spec, runDir, nil
}

// LaunchWorker spawns the detached worker process for a previously prepared runDir.
// When systemd-run --user is available, it launches the worker in its own transient
// user service unit so restarting revued.service never signals the agent cgroup.
// Otherwise it falls back to a Setsid detached subprocess.
func (r *DetachedRunner) LaunchWorker(runDir string, spec WorkerSpec) error {
	workerBin := r.WorkerExecutable
	if workerBin == "" {
		exe, err := os.Executable()
		if err != nil {
			return fmt.Errorf("resolve revued executable: %w", err)
		}
		workerBin = exe
	}
	prefix := r.WorkerArgsPrefix
	if len(prefix) == 0 {
		prefix = []string{"-run-worker"}
	}
	workerArgs := append(append([]string(nil), prefix...), runDir)

	if r.shouldUseSystemdRun() {
		unitName := "revue-agent-" + spec.RunID + ".service"
		spec.UnitName = unitName
		_ = writeJSONAtomic(filepath.Join(runDir, "spec.json"), spec)

		if err := launchViaSystemdRun(unitName, spec.RunID, workerBin, workerArgs); err == nil {
			return nil
		}
		// Fallback to direct detached Setsid process if systemd user bus rejects the request.
		spec.UnitName = ""
		_ = writeJSONAtomic(filepath.Join(runDir, "spec.json"), spec)
	}

	return launchDetachedDirect(runDir, workerBin, workerArgs)
}

// EnsureWorkerRunning checks whether a prepared runDir already finished or has a live worker;
// if revued crashed in the narrow window after writing spec.json and before LaunchWorker ran,
// EnsureWorkerRunning launches the worker now.
func (r *DetachedRunner) EnsureWorkerRunning(cancelCtx context.Context, shutdownCh <-chan struct{}, runDir string) error {
	spec, err := readWorkerSpec(runDir)
	if err != nil {
		return err
	}
	if fileExists(spec.ResultPath) {
		return nil
	}
	if fileExists(spec.StatePath) {
		return nil
	}
	if spec.UnitName != "" && isSystemdUnitActive(spec.UnitName) {
		return nil
	}
	// Give a freshly-spawned worker a short window to write state.json before assuming it never started.
	for i := 0; i < 8; i++ {
		select {
		case <-shutdownCh:
			return ErrDetached
		case <-cancelCtx.Done():
			return context.Canceled
		case <-time.After(50 * time.Millisecond):
		}
		if fileExists(spec.ResultPath) || fileExists(spec.StatePath) {
			return nil
		}
		if spec.UnitName != "" && isSystemdUnitActive(spec.UnitName) {
			return nil
		}
	}
	if cancelCtx != nil && cancelCtx.Err() != nil {
		return context.Canceled
	}
	if spec.DeadlineUnix > 0 && time.Now().Unix() >= spec.DeadlineUnix {
		return nil
	}
	return r.LaunchWorker(runDir, spec)
}

// CancelRun requests clean cancellation of a detached worker and its agent process group.
func (r *DetachedRunner) CancelRun(runDir string) {
	spec, specErr := readWorkerSpec(runDir)
	state, stateErr := readWorkerState(runDir)

	if stateErr == nil && state.WorkerPID > 0 && isProcessAlive(state.WorkerPID, state.WorkerStartTime) {
		_ = syscall.Kill(state.WorkerPID, syscall.SIGTERM)
		return
	}
	if specErr == nil && spec.UnitName != "" {
		stopSystemdUnit(spec.UnitName)
	}
	if stateErr == nil && state.AgentPGID > 0 && isProcessAlive(state.AgentPID, state.AgentStartTime) {
		_ = syscall.Kill(-state.AgentPGID, syscall.SIGTERM)
	}
}

func (r *DetachedRunner) forceKillRun(runDir string) {
	spec, specErr := readWorkerSpec(runDir)
	state, stateErr := readWorkerState(runDir)
	if stateErr == nil {
		if state.AgentPGID > 0 && isProcessAlive(state.AgentPID, state.AgentStartTime) {
			_ = syscall.Kill(-state.AgentPGID, syscall.SIGKILL)
		}
		if state.WorkerPID > 0 && isProcessAlive(state.WorkerPID, state.WorkerStartTime) {
			_ = syscall.Kill(state.WorkerPID, syscall.SIGKILL)
		}
	}
	if specErr == nil && spec.UnitName != "" {
		stopSystemdUnit(spec.UnitName)
	}
}

// AttachRun tails a detached worker's stdout.log for live progress updates and waits for
// result.json. If shutdownCh closes (revued shutting down cleanly), AttachRun returns
// ErrDetached immediately WITHOUT stopping the worker or deleting its files.
// Only cancelling cancelCtx signals the detached worker to stop.
func (r *DetachedRunner) AttachRun(
	cancelCtx context.Context,
	shutdownCh <-chan struct{},
	runDir string,
	onProgress func(line string),
	reattached bool,
) (RunResult, error) {
	spec, err := readWorkerSpec(runDir)
	if err != nil {
		return RunResult{}, fmt.Errorf("read worker spec: %w", err)
	}

	var agyParser *agyStreamParser
	if spec.Backend == "agy" {
		agyParser = newAgyStreamParser(spec.ReadOnly)
	} else if !reattached {
		emitProgress(onProgress, initialBackendProgress(spec.Backend, spec.ReadOnly))
	}

	var initialStdoutSize int64
	if reattached {
		if fi, statErr := os.Stat(spec.StdoutPath); statErr == nil {
			initialStdoutSize = fi.Size()
		}
	}

	var (
		stdoutOffset      int64
		parsedOffset      int64
		partialLine       []byte
		plainStdout       bytes.Buffer
		cancelRequested   bool
		cancelSignaledPID int
		cancelSentAt      time.Time
		bootDeadline      = time.Now().Add(8 * time.Second)
	)

	drainStdout := func(flushPartial bool) {
		f, openErr := os.Open(spec.StdoutPath)
		if openErr != nil {
			return
		}
		defer f.Close()

		buf := make([]byte, 32*1024)
		for {
			n, readErr := f.ReadAt(buf, stdoutOffset)
			if n > 0 {
				chunk := buf[:n]
				stdoutOffset += int64(n)

				if agyParser != nil {
					partialLine = append(partialLine, chunk...)
					for {
						idx := bytes.IndexByte(partialLine, '\n')
						if idx < 0 {
							break
						}
						line := string(partialLine[:idx])
						partialLine = partialLine[idx+1:]
						parsedOffset += int64(idx + 1)
						cb := onProgress
						if reattached && parsedOffset <= initialStdoutSize {
							cb = nil
						}
						agyParser.FeedLine(line, cb)
					}
				} else if plainStdout.Len() < 131072 {
					rem := 131072 - plainStdout.Len()
					if len(chunk) > rem {
						chunk = chunk[:rem]
					}
					_, _ = plainStdout.Write(chunk)
				}
			}
			if readErr != nil {
				break
			}
		}
		if flushPartial && agyParser != nil && len(partialLine) > 0 {
			parsedOffset += int64(len(partialLine))
			cb := onProgress
			if reattached && parsedOffset <= initialStdoutSize {
				cb = nil
			}
			agyParser.FeedLine(string(partialLine), cb)
			partialLine = nil
		}
	}

	finalizeFromResult := func(res WorkerResult) (RunResult, error) {
		drainStdout(true)
		switch res.Status {
		case "cancelled":
			return RunResult{}, context.Canceled
		case "timed_out":
			return RunResult{}, context.DeadlineExceeded
		}
		stderrText := readBoundedFile(spec.StderrPath, 16384)
		var waitErr error
		if res.Status != "completed" || res.ExitCode != 0 {
			if strings.TrimSpace(res.Error) != "" {
				waitErr = errors.New(strings.TrimSpace(res.Error))
			} else {
				waitErr = fmt.Errorf("exit status %d", res.ExitCode)
			}
		}
		if agyParser != nil {
			return agyParser.Finalize(stderrText, waitErr)
		}
		return finalizeSimpleTextOutput(spec.Backend, spec.ReadOnly, plainStdout.String(), stderrText, waitErr)
	}

	ticker := time.NewTicker(150 * time.Millisecond)
	defer ticker.Stop()

	for {
		select {
		case <-shutdownCh:
			return RunResult{}, ErrDetached
		default:
		}

		if !cancelRequested && cancelCtx != nil && cancelCtx.Err() != nil {
			cancelRequested = true
			cancelSentAt = time.Now()
			r.CancelRun(runDir)
		}

		drainStdout(false)

		if res, resErr := readWorkerResult(spec.ResultPath); resErr == nil {
			return finalizeFromResult(res)
		}

		state, stateErr := readWorkerState(runDir)
		if stateErr == nil {
			alive := isProcessAlive(state.WorkerPID, state.WorkerStartTime)
			if !alive {
				// Re-check result.json AFTER observing exit to avoid racing with atomic rename+exit.
				if res, resErr := readWorkerResult(spec.ResultPath); resErr == nil {
					return finalizeFromResult(res)
				}
				if cancelRequested {
					return RunResult{}, context.Canceled
				}
				drainStdout(true)
				if agyParser != nil && agyParser.HasTerminalSuccess() {
					stderrText := readBoundedFile(spec.StderrPath, 16384)
					return agyParser.Finalize(stderrText, nil)
				}
				return RunResult{}, errors.New("agent process exited unexpectedly before completing")
			}
			if cancelRequested {
				// If cancel arrived before state.json existed, signal SIGTERM now that WorkerPID is known.
				if state.WorkerPID > 0 && state.WorkerPID != cancelSignaledPID {
					cancelSignaledPID = state.WorkerPID
					r.CancelRun(runDir)
				}
				if time.Since(cancelSentAt) > 6*time.Second {
					r.forceKillRun(runDir)
				}
			}
		} else {
			unitActive := spec.UnitName != "" && isSystemdUnitActive(spec.UnitName)
			if !unitActive && time.Now().After(bootDeadline) {
				if res, resErr := readWorkerResult(spec.ResultPath); resErr == nil {
					return finalizeFromResult(res)
				}
				if _, retryStateErr := readWorkerState(runDir); retryStateErr != nil {
					if cancelRequested {
						return RunResult{}, context.Canceled
					}
					workerLog := strings.TrimSpace(readBoundedFile(filepath.Join(runDir, "worker.log"), 1024))
					if workerLog != "" {
						return RunResult{}, fmt.Errorf("agent worker failed to start: %s", truncateText(workerLog, 400))
					}
					return RunResult{}, errors.New("agent worker failed to start")
				}
			}
		}

		if cancelCtx != nil && !cancelRequested {
			select {
			case <-shutdownCh:
				return RunResult{}, ErrDetached
			case <-cancelCtx.Done():
				cancelRequested = true
				cancelSentAt = time.Now()
				r.CancelRun(runDir)
			case <-ticker.C:
			}
		} else {
			select {
			case <-shutdownCh:
				return RunResult{}, ErrDetached
			case <-ticker.C:
			}
		}
	}
}

// RunWorker executes one detached agent CLI run described by <runDir>/spec.json.
// Invoked via `revued -run-worker <runDir>`.
func RunWorker(runDir string) error {
	spec, err := readWorkerSpec(runDir)
	if err != nil {
		return fmt.Errorf("read worker spec: %w", err)
	}
	if fileExists(spec.ResultPath) {
		return nil
	}

	applyWorkerEnv(spec.ExtraEnv)

	// Register signal handlers BEFORE advertising WorkerPID in state.json or spawning the agent CLI
	// so an early CancelRun SIGTERM never kills RunWorker via default signal handling and leaks the child.
	sigCh := make(chan os.Signal, 2)
	signal.Notify(sigCh, syscall.SIGTERM, syscall.SIGINT)
	defer signal.Stop(sigCh)

	state := WorkerState{
		WorkerPID:       os.Getpid(),
		WorkerStartTime: readProcStartTime(os.Getpid()),
		UnitName:        spec.UnitName,
		StartedAt:       time.Now().UTC().Format(time.RFC3339),
	}
	_ = writeJSONAtomic(spec.StatePath, state)

	writeResult := func(status string, exitCode int, errMsg string) error {
		res := WorkerResult{
			Status:      status,
			ExitCode:    exitCode,
			Error:       strings.TrimSpace(errMsg),
			CompletedAt: time.Now().UTC().Format(time.RFC3339),
		}
		return writeJSONAtomic(spec.ResultPath, res)
	}

	select {
	case <-sigCh:
		return writeResult("cancelled", -1, "cancelled by reviewer")
	default:
	}

	promptBytes, err := os.ReadFile(spec.PromptPath)
	if err != nil {
		_ = writeResult("failed", -1, fmt.Sprintf("read prompt: %v", err))
		return err
	}

	cmdSpec, err := buildCLICommand(RunRequest{
		Backend:  spec.Backend,
		Model:    spec.Model,
		Effort:   spec.Effort,
		Workdir:  spec.Workdir,
		Prompt:   string(promptBytes),
		ReadOnly: spec.ReadOnly,
	})
	if err != nil {
		_ = writeResult("failed", -1, err.Error())
		return err
	}

	stdoutFile, err := os.OpenFile(spec.StdoutPath, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0600)
	if err != nil {
		_ = writeResult("failed", -1, fmt.Sprintf("open stdout.log: %v", err))
		return err
	}
	defer stdoutFile.Close()

	stderrFile, err := os.OpenFile(spec.StderrPath, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0600)
	if err != nil {
		_ = writeResult("failed", -1, fmt.Sprintf("open stderr.log: %v", err))
		return err
	}
	defer stderrFile.Close()

	cmd := exec.Command(cmdSpec.Binary, cmdSpec.Args...)
	cmd.Dir = spec.Workdir
	cmd.Env = os.Environ()
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	if cmdSpec.StdinText != "" {
		cmd.Stdin = strings.NewReader(cmdSpec.StdinText)
	}

	stdoutPipe, err := cmd.StdoutPipe()
	if err != nil {
		_ = writeResult("failed", -1, fmt.Sprintf("stdout pipe: %v", err))
		return err
	}
	stderrPipe, err := cmd.StderrPipe()
	if err != nil {
		_ = writeResult("failed", -1, fmt.Sprintf("stderr pipe: %v", err))
		return err
	}

	select {
	case <-sigCh:
		return writeResult("cancelled", -1, "cancelled by reviewer")
	default:
	}

	if err := cmd.Start(); err != nil {
		_ = writeResult("failed", -1, fmt.Sprintf("start %s: %v", spec.Backend, err))
		return err
	}

	agentPID := cmd.Process.Pid
	state.AgentPID = agentPID
	state.AgentPGID = agentPID
	state.AgentStartTime = readProcStartTime(agentPID)
	_ = writeJSONAtomic(spec.StatePath, state)

	var copyWG sync.WaitGroup
	copyWG.Add(2)
	go func() {
		defer copyWG.Done()
		_, _ = io.Copy(&boundedFileWriter{f: stdoutFile, limit: maxWorkerStdoutBytes}, stdoutPipe)
	}()
	go func() {
		defer copyWG.Done()
		_, _ = io.Copy(&boundedFileWriter{f: stderrFile, limit: maxWorkerStderrBytes}, stderrPipe)
	}()

	waitCh := make(chan error, 1)
	go func() {
		copyWG.Wait()
		waitCh <- cmd.Wait()
	}()

	var timeoutCh <-chan time.Time
	if spec.DeadlineUnix > 0 {
		remaining := time.Until(time.Unix(spec.DeadlineUnix, 0))
		if remaining <= 0 {
			remaining = time.Millisecond
		}
		timer := time.NewTimer(remaining)
		defer timer.Stop()
		timeoutCh = timer.C
	}

	terminateAgent := func() {
		_ = syscall.Kill(-agentPID, syscall.SIGTERM)
		select {
		case <-waitCh:
			return
		case <-time.After(3 * time.Second):
		}
		_ = syscall.Kill(-agentPID, syscall.SIGKILL)
		select {
		case <-waitCh:
		case <-time.After(2 * time.Second):
		}
	}

	select {
	case waitErr := <-waitCh:
		_ = stdoutFile.Sync()
		_ = stderrFile.Sync()
		if waitErr == nil {
			return writeResult("completed", 0, "")
		}
		exitCode := 1
		var exitErr *exec.ExitError
		if errors.As(waitErr, &exitErr) {
			exitCode = exitErr.ExitCode()
		}
		return writeResult("failed", exitCode, waitErr.Error())

	case <-sigCh:
		terminateAgent()
		_ = stdoutFile.Sync()
		_ = stderrFile.Sync()
		return writeResult("cancelled", -1, "cancelled by reviewer")

	case <-timeoutCh:
		terminateAgent()
		_ = stdoutFile.Sync()
		_ = stderrFile.Sync()
		return writeResult("timed_out", -1, fmt.Sprintf("agent timed out after %ds", spec.TimeoutSec))
	}
}

func (r *DetachedRunner) shouldUseSystemdRun() bool {
	if r.UseSystemdRun != nil {
		return *r.UseSystemdRun
	}
	if _, err := exec.LookPath("systemd-run"); err != nil {
		return false
	}
	if os.Getenv("XDG_RUNTIME_DIR") == "" && os.Getenv("DBUS_SESSION_BUS_ADDRESS") == "" {
		return false
	}
	return true
}

func launchViaSystemdRun(unitName, runID, workerBin string, workerArgs []string) error {
	args := []string{
		"--user",
		"--collect",
		"--no-block",
		"--unit=" + unitName,
		"--description=Revue detached agent run " + runID,
		"--property=KillMode=control-group",
		"--property=SendSIGKILL=yes",
		"--property=TimeoutStopSec=10s",
		"--",
		workerBin,
	}
	args = append(args, workerArgs...)
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, "systemd-run", args...)
	out, err := cmd.CombinedOutput()
	if err != nil {
		return fmt.Errorf("systemd-run: %w (%s)", err, strings.TrimSpace(string(out)))
	}
	return nil
}

func launchDetachedDirect(runDir, workerBin string, workerArgs []string) error {
	logFile, err := os.OpenFile(filepath.Join(runDir, "worker.log"), os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0600)
	if err != nil {
		return fmt.Errorf("open worker.log: %w", err)
	}
	cmd := exec.Command(workerBin, workerArgs...)
	cmd.Stdin = nil
	cmd.Stdout = logFile
	cmd.Stderr = logFile
	cmd.Env = os.Environ()
	cmd.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
	if err := cmd.Start(); err != nil {
		_ = logFile.Close()
		return fmt.Errorf("start detached worker: %w", err)
	}
	_ = logFile.Close()
	go func() {
		_ = cmd.Wait()
	}()
	return nil
}

func isSystemdUnitActive(unitName string) bool {
	if unitName == "" {
		return false
	}
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	out, _ := exec.CommandContext(ctx, "systemctl", "--user", "is-active", unitName).Output()
	state := strings.TrimSpace(string(out))
	return state == "active" || state == "activating" || state == "reloading"
}

func stopSystemdUnit(unitName string) {
	if unitName == "" {
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	_ = exec.CommandContext(ctx, "systemctl", "--user", "stop", "--no-block", unitName).Run()
}

func initialBackendProgress(backend string, readOnly bool) string {
	switch backend {
	case "claude":
		if readOnly {
			return "Running Claude Code in isolated read-only worktree..."
		}
		return "Running Claude Code in isolated worktree..."
	case "codex":
		if readOnly {
			return "Running Codex CLI in read-only sandbox..."
		}
		return "Running Codex CLI in isolated worktree..."
	case "opencode":
		if readOnly {
			return "Running OpenCode in isolated read-only worktree..."
		}
		return "Running OpenCode in isolated worktree..."
	default:
		return ""
	}
}

func captureWorkerEnv() []string {
	skip := map[string]bool{
		"INVOCATION_ID":         true,
		"JOURNAL_STREAM":        true,
		"SYSTEMD_EXEC_PID":      true,
		"MANAGERPID":            true,
		"MANAGERPIDFDID":        true,
		"MEMORY_PRESSURE_WATCH": true,
		"MEMORY_PRESSURE_WRITE": true,
		"NOTIFY_SOCKET":         true,
		"LISTEN_FDS":            true,
		"LISTEN_PID":            true,
		"LISTEN_FDNAMES":        true,
		"WATCHDOG_PID":          true,
		"WATCHDOG_USEC":         true,
	}
	raw := os.Environ()
	out := make([]string, 0, len(raw))
	for _, kv := range raw {
		k, _, ok := strings.Cut(kv, "=")
		if !ok || k == "" || skip[k] {
			continue
		}
		out = append(out, kv)
	}
	return out
}

func applyWorkerEnv(entries []string) {
	for _, kv := range entries {
		k, v, ok := strings.Cut(kv, "=")
		if !ok || k == "" {
			continue
		}
		_ = os.Setenv(k, v)
	}
}

// readProcStartTime returns field 22 (starttime in clock ticks) from /proc/<pid>/stat on Linux.
// Comparing PID + start time prevents false positives if the OS reuses a dead PID.
func readProcStartTime(pid int) string {
	if pid <= 0 {
		return ""
	}
	_, startTime, ok := parseProcStat(pid)
	if !ok {
		return ""
	}
	return startTime
}

func parseProcStat(pid int) (state string, startTime string, ok bool) {
	raw, err := os.ReadFile(fmt.Sprintf("/proc/%d/stat", pid))
	if err != nil {
		return "", "", false
	}
	s := string(raw)
	closeIdx := strings.LastIndexByte(s, ')')
	if closeIdx < 0 || closeIdx+2 >= len(s) {
		return "", "", false
	}
	fields := strings.Fields(s[closeIdx+1:])
	// fields[0] is field 3 (state); field 22 (starttime) is index 19.
	if len(fields) <= 19 {
		return "", "", false
	}
	return fields[0], fields[19], true
}

func isProcessAlive(pid int, expectedStartTime string) bool {
	if pid <= 0 {
		return false
	}
	state, startTime, ok := parseProcStat(pid)
	if ok {
		if state == "Z" || state == "X" {
			return false
		}
		if expectedStartTime != "" && startTime != expectedStartTime {
			return false
		}
		return true
	}
	// Fallback for non-procfs platforms (e.g. macOS): probe signal 0.
	err := syscall.Kill(pid, 0)
	return err == nil || errors.Is(err, syscall.EPERM)
}

func readWorkerSpec(runDir string) (WorkerSpec, error) {
	b, err := os.ReadFile(filepath.Join(runDir, "spec.json"))
	if err != nil {
		return WorkerSpec{}, err
	}
	var spec WorkerSpec
	if err := json.Unmarshal(b, &spec); err != nil {
		return WorkerSpec{}, err
	}
	return spec, nil
}

func readWorkerState(runDir string) (WorkerState, error) {
	b, err := os.ReadFile(filepath.Join(runDir, "state.json"))
	if err != nil {
		return WorkerState{}, err
	}
	var state WorkerState
	if err := json.Unmarshal(b, &state); err != nil {
		return WorkerState{}, err
	}
	return state, nil
}

func readWorkerResult(resultPath string) (WorkerResult, error) {
	b, err := os.ReadFile(resultPath)
	if err != nil {
		return WorkerResult{}, err
	}
	var res WorkerResult
	if err := json.Unmarshal(b, &res); err != nil {
		return WorkerResult{}, err
	}
	return res, nil
}

func readBoundedFile(path string, maxBytes int64) string {
	f, err := os.Open(path)
	if err != nil {
		return ""
	}
	defer f.Close()
	b, err := io.ReadAll(io.LimitReader(f, maxBytes))
	if err != nil {
		return ""
	}
	return string(b)
}

func fileExists(path string) bool {
	if path == "" {
		return false
	}
	_, err := os.Stat(path)
	return err == nil
}

func writeFileAtomic(path string, data []byte, perm os.FileMode) error {
	if err := os.MkdirAll(filepath.Dir(path), 0700); err != nil {
		return err
	}
	tmp := path + ".tmp." + strconv.Itoa(os.Getpid())
	if err := os.WriteFile(tmp, data, perm); err != nil {
		return err
	}
	return os.Rename(tmp, path)
}

func writeJSONAtomic(path string, v any) error {
	b, err := json.MarshalIndent(v, "", "  ")
	if err != nil {
		return err
	}
	return writeFileAtomic(path, b, 0600)
}

type boundedFileWriter struct {
	f       *os.File
	written int64
	limit   int64
}

func (w *boundedFileWriter) Write(p []byte) (int, error) {
	if w.limit > 0 && w.written < w.limit {
		rem := w.limit - w.written
		chunk := p
		if int64(len(chunk)) > rem {
			chunk = chunk[:rem]
		}
		if len(chunk) > 0 {
			n, err := w.f.Write(chunk)
			w.written += int64(n)
			if err != nil {
				return n, err
			}
		}
	}
	return len(p), nil
}
