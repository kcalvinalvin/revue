package lspcheck

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"time"
)

// Target defines one Experiment A2 check: entering a nix shell from a systemd-like
// environment (no direnv) and answering one textDocument/definition request.
type Target struct {
	Name       string
	LanguageID string
	WorkDir    string
	ShellFile  string
	LSPCommand string
	FilePath   string // relative to WorkDir
	Line       int    // 0-based
	Character  int    // 0-based
	Timeout    time.Duration
}

// Result records the outcome and timing of one A2 probe.
type Result struct {
	Name       string        `json:"name"`
	ShellFile  string        `json:"shellFile"`
	OK         bool          `json:"ok"`
	Duration   time.Duration `json:"durationNs"`
	DurationMs int64         `json:"durationMs"`
	TargetURI  string        `json:"targetUri,omitempty"`
	TargetLine int           `json:"targetLine,omitempty"`
	Error      string        `json:"error,omitempty"`
}

// RunProbe launches the LSP inside nix-shell with a stripped systemd-like environment,
// opens FilePath, and polls textDocument/definition until a real Location is returned or Timeout expires.
func RunProbe(ctx context.Context, t Target) Result {
	start := time.Now()
	res := Result{Name: t.Name, ShellFile: t.ShellFile}
	if t.Timeout <= 0 {
		t.Timeout = 45 * time.Second
	}
	ctx, cancel := context.WithTimeout(ctx, t.Timeout)
	defer cancel()

	absWork, err := filepath.Abs(t.WorkDir)
	if err != nil {
		res.Error = err.Error()
		return finish(res, start)
	}
	absFile := filepath.Join(absWork, t.FilePath)
	fileBytes, err := os.ReadFile(absFile)
	if err != nil {
		res.Error = fmt.Sprintf("read target file: %v", err)
		return finish(res, start)
	}

	cmd := exec.CommandContext(ctx, "nix-shell", t.ShellFile, "--run", t.LSPCommand)
	cmd.Dir = absWork
	cmd.Env = systemdLikeEnv(absWork)

	stdin, err := cmd.StdinPipe()
	if err != nil {
		res.Error = err.Error()
		return finish(res, start)
	}
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		res.Error = err.Error()
		return finish(res, start)
	}
	var stderr bytes.Buffer
	cmd.Stderr = &stderr

	if err := cmd.Start(); err != nil {
		res.Error = fmt.Sprintf("start nix-shell: %v", err)
		return finish(res, start)
	}
	defer func() {
		_ = stdin.Close()
		_ = cmd.Process.Kill()
		_ = cmd.Wait()
	}()

	reader := bufio.NewReaderSize(stdout, 256*1024)
	msgCh := make(chan json.RawMessage, 64)
	errCh := make(chan error, 1)
	go func() {
		for {
			msg, err := readLSPMessage(reader)
			if err != nil {
				errCh <- err
				return
			}
			msgCh <- msg
		}
	}()

	rootURI := fileURI(absWork)
	docURI := fileURI(absFile)

	// 1. initialize
	if err := writeLSPMessage(stdin, map[string]any{
		"jsonrpc": "2.0",
		"id":      1,
		"method":  "initialize",
		"params": map[string]any{
			"processId": os.Getpid(),
			"rootUri":   rootURI,
			"capabilities": map[string]any{
				"textDocument": map[string]any{
					"definition": map[string]any{"linkSupport": true},
				},
			},
		},
	}); err != nil {
		res.Error = fmt.Sprintf("send initialize: %v (stderr: %s)", err, tailString(stderr.String(), 400))
		return finish(res, start)
	}

	if _, _, err := waitForResponse(ctx, 1, msgCh, errCh); err != nil {
		res.Error = fmt.Sprintf("wait initialize: %v (stderr: %s)", err, tailString(stderr.String(), 500))
		return finish(res, start)
	}

	// 2. initialized + didOpen
	_ = writeLSPMessage(stdin, map[string]any{
		"jsonrpc": "2.0",
		"method":  "initialized",
		"params":  map[string]any{},
	})
	if err := writeLSPMessage(stdin, map[string]any{
		"jsonrpc": "2.0",
		"method":  "textDocument/didOpen",
		"params": map[string]any{
			"textDocument": map[string]any{
				"uri":        docURI,
				"languageId": t.LanguageID,
				"version":    1,
				"text":       string(fileBytes),
			},
		},
	}); err != nil {
		res.Error = fmt.Sprintf("send didOpen: %v", err)
		return finish(res, start)
	}

	// 3. Poll textDocument/definition until non-empty location (handles indexing warm-up in rust-analyzer/clangd/lean)
	reqID := 2
	for {
		if err := writeLSPMessage(stdin, map[string]any{
			"jsonrpc": "2.0",
			"id":      reqID,
			"method":  "textDocument/definition",
			"params": map[string]any{
				"textDocument": map[string]any{"uri": docURI},
				"position":     map[string]any{"line": t.Line, "character": t.Character},
			},
		}); err != nil {
			res.Error = fmt.Sprintf("send definition: %v (stderr: %s)", err, tailString(stderr.String(), 400))
			return finish(res, start)
		}

		rawResult, retryable, err := waitForResponse(ctx, reqID, msgCh, errCh)
		if err != nil {
			res.Error = fmt.Sprintf("definition: %v (stderr: %s)", err, tailString(stderr.String(), 500))
			return finish(res, start)
		}
		if !retryable {
			if uri, line, ok := extractFirstLocation(rawResult); ok {
				res.OK = true
				res.TargetURI = uri
				res.TargetLine = line
				_ = writeLSPMessage(stdin, map[string]any{"jsonrpc": "2.0", "id": reqID + 1, "method": "shutdown"})
				return finish(res, start)
			}
		}

		reqID++
		select {
		case <-ctx.Done():
			res.Error = fmt.Sprintf("definition stayed empty until timeout (stderr: %s)", tailString(stderr.String(), 500))
			return finish(res, start)
		case <-time.After(750 * time.Millisecond):
		}
	}
}

func finish(res Result, start time.Time) Result {
	res.Duration = time.Since(start)
	res.DurationMs = res.Duration.Milliseconds()
	return res
}

// systemdLikeEnv strips direnv and shell-injected variables to simulate a clean systemd user unit.
func systemdLikeEnv(workDir string) []string {
	home, _ := os.UserHomeDir()
	user := os.Getenv("USER")
	nixPath := os.Getenv("NIX_PATH")
	env := []string{
		"HOME=" + home,
		"USER=" + user,
		"PWD=" + workDir,
		"PATH=/run/current-system/sw/bin:/nix/var/nix/profiles/default/bin:" + filepath.Join(home, ".nix-profile/bin"),
		"XDG_CACHE_HOME=" + filepath.Join(home, ".cache"),
		"XDG_CONFIG_HOME=" + filepath.Join(home, ".config"),
		"XDG_DATA_HOME=" + filepath.Join(home, ".local/share"),
		"SSL_CERT_FILE=/etc/ssl/certs/ca-bundle.crt",
	}
	if nixPath != "" {
		env = append(env, "NIX_PATH="+nixPath)
	}
	return env
}

func fileURI(absPath string) string {
	u := url.URL{Scheme: "file", Path: filepath.ToSlash(absPath)}
	return u.String()
}

func writeLSPMessage(w io.Writer, msg any) error {
	b, err := json.Marshal(msg)
	if err != nil {
		return err
	}
	header := fmt.Sprintf("Content-Length: %d\r\n\r\n", len(b))
	if _, err := io.WriteString(w, header); err != nil {
		return err
	}
	_, err = w.Write(b)
	return err
}

func readLSPMessage(r *bufio.Reader) (json.RawMessage, error) {
	contentLen := -1
	for {
		line, err := r.ReadString('\n')
		if err != nil {
			return nil, err
		}
		trimmed := strings.TrimRight(line, "\r\n")
		if trimmed == "" {
			break
		}
		if strings.HasPrefix(strings.ToLower(trimmed), "content-length:") {
			v := strings.TrimSpace(trimmed[len("content-length:"):])
			n, err := strconv.Atoi(v)
			if err != nil {
				return nil, fmt.Errorf("invalid Content-Length %q", v)
			}
			contentLen = n
		}
	}
	if contentLen < 0 {
		return nil, fmt.Errorf("missing Content-Length header")
	}
	buf := make([]byte, contentLen)
	if _, err := io.ReadFull(r, buf); err != nil {
		return nil, err
	}
	return json.RawMessage(buf), nil
}

func waitForResponse(ctx context.Context, wantID int, msgCh <-chan json.RawMessage, errCh <-chan error) (json.RawMessage, bool, error) {
	for {
		select {
		case <-ctx.Done():
			return nil, false, ctx.Err()
		case err := <-errCh:
			return nil, false, err
		case raw := <-msgCh:
			var env struct {
				ID     *int            `json:"id"`
				Result json.RawMessage `json:"result"`
				Error  *struct {
					Code    int    `json:"code"`
					Message string `json:"message"`
				} `json:"error"`
			}
			if err := json.Unmarshal(raw, &env); err != nil {
				continue
			}
			if env.ID == nil || *env.ID != wantID {
				continue
			}
			if env.Error != nil {
				// -32801 (ContentModified) and -32802 (ServerCancelled) are transient warm-up responses in rust-analyzer.
				if env.Error.Code == -32801 || env.Error.Code == -32802 {
					return nil, true, nil
				}
				return nil, false, fmt.Errorf("lsp error %d: %s", env.Error.Code, env.Error.Message)
			}
			return env.Result, false, nil
		}
	}
}

func extractFirstLocation(raw json.RawMessage) (string, int, bool) {
	trimmed := bytes.TrimSpace(raw)
	if len(trimmed) == 0 || bytes.Equal(trimmed, []byte("null")) || bytes.Equal(trimmed, []byte("[]")) {
		return "", 0, false
	}
	type pos struct {
		Line int `json:"line"`
	}
	type rng struct {
		Start pos `json:"start"`
	}
	type loc struct {
		URI            string `json:"uri"`
		Range          rng    `json:"range"`
		TargetURI      string `json:"targetUri"`
		TargetRange    rng    `json:"targetRange"`
		TargetSelRange rng    `json:"targetSelectionRange"`
	}

	var single loc
	if err := json.Unmarshal(trimmed, &single); err == nil {
		if single.URI != "" {
			return single.URI, single.Range.Start.Line, true
		}
		if single.TargetURI != "" {
			return single.TargetURI, single.TargetRange.Start.Line, true
		}
	}

	var list []loc
	if err := json.Unmarshal(trimmed, &list); err == nil && len(list) > 0 {
		if list[0].URI != "" {
			return list[0].URI, list[0].Range.Start.Line, true
		}
		if list[0].TargetURI != "" {
			return list[0].TargetURI, list[0].TargetRange.Start.Line, true
		}
	}
	return "", 0, false
}

func tailString(s string, max int) string {
	s = strings.TrimSpace(s)
	if len(s) <= max {
		return s
	}
	return "..." + s[len(s)-max:]
}
