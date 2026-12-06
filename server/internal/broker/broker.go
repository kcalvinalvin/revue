package broker

import (
	"bufio"
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"
)

// DefinitionTarget describes where a tapped symbol is defined.
type DefinitionTarget struct {
	Path             string   `json:"path"`
	AbsolutePath     string   `json:"absolutePath,omitempty"`
	InRepo           bool     `json:"inRepo"`
	Line             int      `json:"line"`      // 1-based
	Character        int      `json:"character"` // 0-based
	SnippetStartLine int      `json:"snippetStartLine"`
	SnippetLines     []string `json:"snippetLines"`
}

// PeekResponse is returned by live LSP hover + definition queries.
type PeekResponse struct {
	Found       bool              `json:"found"`
	Source      string            `json:"source"` // e.g. "gopls at 7fd50798"
	Language    string            `json:"language"`
	Hover       string            `json:"hover,omitempty"`
	Definition  *DefinitionTarget `json:"definition,omitempty"`
	LatencyMs   int64             `json:"latencyMs"`
}

// ReferenceSite is one call/reference site returned by References.
type ReferenceSite struct {
	Path             string   `json:"path"`
	InChange         bool     `json:"inChange"`
	Line             int      `json:"line"`      // 1-based
	Character        int      `json:"character"` // 0-based
	SnippetStartLine int      `json:"snippetStartLine"`
	SnippetLines     []string `json:"snippetLines"`
}

// ReferencesResponse is returned by live textDocument/references queries.
type ReferencesResponse struct {
	Source    string          `json:"source"`
	Count     int             `json:"count"`
	Sites     []ReferenceSite `json:"sites"`
	LatencyMs int64           `json:"latencyMs"`
}

// Broker keeps warm language servers per (repoPath, language) on managed detached worktrees.
type Broker struct {
	StateDir  string
	ShellsDir string

	mu       sync.Mutex
	sessions map[string]*lspSession
}

// NewBroker constructs a Broker storing managed worktrees under stateDir/worktrees.
func NewBroker(stateDir, shellsDir string) *Broker {
	return &Broker{
		StateDir:  stateDir,
		ShellsDir: shellsDir,
		sessions:  make(map[string]*lspSession),
	}
}

// Close shuts down all running language servers.
func (b *Broker) Close() {
	b.mu.Lock()
	defer b.mu.Unlock()
	for k, s := range b.sessions {
		s.close()
		delete(b.sessions, k)
	}
}

// Peek queries hover + definition for (repoPath, commitSHA, relPath, line0, char0).
func (b *Broker) Peek(ctx context.Context, repoPath, commitSHA, relPath string, line0, char0 int) (*PeekResponse, error) {
	start := time.Now()
	lang, serverName, lspCmd, err := detectLanguageServer(relPath)
	if err != nil {
		return &PeekResponse{
			Found:     false,
			Source:    "no language server for file",
			Language:  lang,
			LatencyMs: time.Since(start).Milliseconds(),
		}, nil
	}

	sess, err := b.getSession(ctx, repoPath, lang, serverName, lspCmd)
	if err != nil {
		return nil, err
	}

	return sess.peek(ctx, commitSHA, relPath, line0, char0, start)
}

// References queries textDocument/references for (repoPath, commitSHA, relPath, line0, char0).
func (b *Broker) References(ctx context.Context, repoPath, commitSHA, relPath string, line0, char0 int, changedFiles map[string]bool) (*ReferencesResponse, error) {
	start := time.Now()
	lang, serverName, lspCmd, err := detectLanguageServer(relPath)
	if err != nil {
		return &ReferencesResponse{
			Source:    "no language server for file",
			LatencyMs: time.Since(start).Milliseconds(),
		}, nil
	}

	sess, err := b.getSession(ctx, repoPath, lang, serverName, lspCmd)
	if err != nil {
		return nil, err
	}

	return sess.references(ctx, commitSHA, relPath, line0, char0, changedFiles, start)
}

func detectLanguageServer(relPath string) (lang, serverName, lspCmd string, err error) {
	switch strings.ToLower(filepath.Ext(relPath)) {
	case ".go":
		return "go", "gopls", "gopls", nil
	case ".rs":
		return "rust", "rust-analyzer", "rust-analyzer", nil
	case ".py":
		return "python", "pylsp", "pylsp", nil
	case ".c", ".cc", ".cpp", ".cxx", ".h", ".hh", ".hpp":
		return "cpp", "clangd", "clangd", nil
	case ".lean":
		return "lean", "leanls", "lake serve", nil
	default:
		return "text", "", "", fmt.Errorf("unsupported language for %s", relPath)
	}
}

func (b *Broker) shellFor(repoPath, lang string) string {
	// Prefer server-owned shells for languages where local repo shells may be stale or worktree-hostile,
	// falling back to repo shell.nix if present.
	switch lang {
	case "go":
		if p := filepath.Join(b.ShellsDir, "go.nix"); fileExists(p) {
			return p
		}
	case "rust":
		if p := filepath.Join(b.ShellsDir, "rust.nix"); fileExists(p) {
			return p
		}
	case "python":
		if p := filepath.Join(b.ShellsDir, "python.nix"); fileExists(p) {
			return p
		}
	case "cpp":
		if p := filepath.Join(b.ShellsDir, "bitcoin-core.nix"); fileExists(p) {
			return p
		}
	}
	if repoShell := filepath.Join(repoPath, "shell.nix"); fileExists(repoShell) {
		return repoShell
	}
	return ""
}

func (b *Broker) getSession(ctx context.Context, repoPath, lang, serverName, lspCmd string) (*lspSession, error) {
	cleanRepo := filepath.Clean(repoPath)
	key := cleanRepo + "::" + lang

	b.mu.Lock()
	if s, ok := b.sessions[key]; ok && s.alive() {
		b.mu.Unlock()
		return s, nil
	}
	b.mu.Unlock()

	workDir, err := b.ensureWorktree(ctx, cleanRepo)
	if err != nil {
		return nil, err
	}
	shellFile := b.shellFor(cleanRepo, lang)
	sess, err := startLSPSession(ctx, cleanRepo, workDir, lang, serverName, lspCmd, shellFile)
	if err != nil {
		return nil, err
	}

	b.mu.Lock()
	if old, ok := b.sessions[key]; ok {
		old.close()
	}
	b.sessions[key] = sess
	b.mu.Unlock()
	return sess, nil
}

func (b *Broker) ensureWorktree(ctx context.Context, repoPath string) (string, error) {
	h := sha256.Sum256([]byte(repoPath))
	workDir := filepath.Join(b.StateDir, "worktrees", hex.EncodeToString(h[:8]), "reader")
	if fileExists(filepath.Join(workDir, ".git")) {
		return workDir, nil
	}
	if err := os.MkdirAll(filepath.Dir(workDir), 0700); err != nil {
		return "", err
	}
	// Create a detached worktree at HEAD so we never disturb the user's working checkout.
	cmd := exec.CommandContext(ctx, "git", "-C", repoPath, "worktree", "add", "--detach", "--force", workDir, "HEAD")
	cmd.Env = cleanEnv(repoPath)
	if out, err := cmd.CombinedOutput(); err != nil {
		return "", fmt.Errorf("git worktree add %s: %w: %s", workDir, err, strings.TrimSpace(string(out)))
	}
	return workDir, nil
}

// lspSession owns one warm JSON-RPC stdio language server process on one detached worktree.
type lspSession struct {
	repoPath   string
	workDir    string
	lang       string
	serverName string

	mu         sync.Mutex
	cmd        *exec.Cmd
	stdin      io.WriteCloser
	nextID     int
	pending    map[int]chan rpcResp
	currentSHA string
	openedDocs map[string]int // uri -> version
	closed     bool
}

type rpcResp struct {
	result json.RawMessage
	err    *rpcErr
}

type rpcErr struct {
	Code    int    `json:"code"`
	Message string `json:"message"`
}

func startLSPSession(ctx context.Context, repoPath, workDir, lang, serverName, lspCmd, shellFile string) (*lspSession, error) {
	var cmd *exec.Cmd
	if shellFile != "" {
		cmd = exec.Command("nix-shell", shellFile, "--run", lspCmd)
	} else {
		parts := strings.Fields(lspCmd)
		cmd = exec.Command(parts[0], parts[1:]...)
	}
	cmd.Dir = workDir
	cmd.Env = cleanEnv(workDir)

	stdin, err := cmd.StdinPipe()
	if err != nil {
		return nil, err
	}
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		return nil, err
	}
	cmd.Stderr = io.Discard

	if err := cmd.Start(); err != nil {
		return nil, fmt.Errorf("start %s: %w", serverName, err)
	}

	s := &lspSession{
		repoPath:   repoPath,
		workDir:    workDir,
		lang:       lang,
		serverName: serverName,
		cmd:        cmd,
		stdin:      stdin,
		nextID:     1,
		pending:    make(map[int]chan rpcResp),
		openedDocs: make(map[string]int),
	}

	go s.readLoop(bufio.NewReaderSize(stdout, 512*1024))

	initCtx, cancel := context.WithTimeout(ctx, 45*time.Second)
	defer cancel()
	_, err = s.call(initCtx, "initialize", map[string]any{
		"processId": os.Getpid(),
		"rootUri":   fileURI(workDir),
		"capabilities": map[string]any{
			"textDocument": map[string]any{
				"hover":      map[string]any{"contentFormat": []string{"markdown", "plaintext"}},
				"definition": map[string]any{"linkSupport": true},
				"references": map[string]any{},
			},
		},
	})
	if err != nil {
		s.close()
		return nil, fmt.Errorf("initialize %s: %w", serverName, err)
	}
	_ = s.notify("initialized", map[string]any{})
	return s, nil
}

func (s *lspSession) alive() bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	return !s.closed
}

func (s *lspSession) close() {
	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		return
	}
	s.closed = true
	_ = s.stdin.Close()
	if s.cmd != nil && s.cmd.Process != nil {
		_ = s.cmd.Process.Kill()
	}
	for id, ch := range s.pending {
		close(ch)
		delete(s.pending, id)
	}
	s.mu.Unlock()
	if s.cmd != nil {
		_ = s.cmd.Wait()
	}
}

func (s *lspSession) readLoop(r *bufio.Reader) {
	defer s.close()
	for {
		raw, err := readMessage(r)
		if err != nil {
			return
		}
		var env struct {
			ID     *int            `json:"id"`
			Method string          `json:"method"`
			Result json.RawMessage `json:"result"`
			Error  *rpcErr         `json:"error"`
		}
		if err := json.Unmarshal(raw, &env); err != nil {
			continue
		}
		// Reply cleanly to server->client requests (e.g. window/workDoneProgress/create) so server never blocks.
		if env.ID != nil && env.Method != "" {
			_ = s.writeRaw(map[string]any{"jsonrpc": "2.0", "id": *env.ID, "result": nil})
			continue
		}
		if env.ID != nil {
			s.mu.Lock()
			ch, ok := s.pending[*env.ID]
			if ok {
				delete(s.pending, *env.ID)
			}
			s.mu.Unlock()
			if ok {
				ch <- rpcResp{result: env.Result, err: env.Error}
			}
		}
	}
}

func (s *lspSession) writeRaw(v any) error {
	b, err := json.Marshal(v)
	if err != nil {
		return err
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed {
		return io.ErrClosedPipe
	}
	if _, err := fmt.Fprintf(s.stdin, "Content-Length: %d\r\n\r\n", len(b)); err != nil {
		return err
	}
	_, err = s.stdin.Write(b)
	return err
}

func (s *lspSession) notify(method string, params any) error {
	return s.writeRaw(map[string]any{
		"jsonrpc": "2.0",
		"method":  method,
		"params":  params,
	})
}

func (s *lspSession) call(ctx context.Context, method string, params any) (json.RawMessage, error) {
	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		return nil, io.ErrClosedPipe
	}
	id := s.nextID
	s.nextID++
	ch := make(chan rpcResp, 1)
	s.pending[id] = ch
	s.mu.Unlock()

	if err := s.writeRaw(map[string]any{
		"jsonrpc": "2.0",
		"id":      id,
		"method":  method,
		"params":  params,
	}); err != nil {
		s.mu.Lock()
		delete(s.pending, id)
		s.mu.Unlock()
		return nil, err
	}

	select {
	case <-ctx.Done():
		s.mu.Lock()
		delete(s.pending, id)
		s.mu.Unlock()
		return nil, ctx.Err()
	case resp, ok := <-ch:
		if !ok {
			return nil, io.EOF
		}
		if resp.err != nil {
			return nil, fmt.Errorf("lsp error %d: %s", resp.err.Code, resp.err.Message)
		}
		return resp.result, nil
	}
}

func (s *lspSession) ensureCommitAndDoc(ctx context.Context, commitSHA, relPath string) (string, error) {
	s.mu.Lock()
	needSwitch := commitSHA != "" && commitSHA != s.currentSHA
	s.mu.Unlock()

	if needSwitch {
		cmd := exec.CommandContext(ctx, "git", "-C", s.workDir, "checkout", "--detach", "--force", commitSHA)
		cmd.Env = cleanEnv(s.workDir)
		if out, err := cmd.CombinedOutput(); err != nil {
			return "", fmt.Errorf("checkout %s in worktree: %w: %s", commitSHA, err, strings.TrimSpace(string(out)))
		}
		s.mu.Lock()
		// Close previously opened documents so fresh versions reload cleanly on the new commit.
		for uri := range s.openedDocs {
			delete(s.openedDocs, uri)
			_ = s.notifyUnlocked("textDocument/didClose", map[string]any{
				"textDocument": map[string]any{"uri": uri},
			})
		}
		s.currentSHA = commitSHA
		s.mu.Unlock()
	}

	absPath := filepath.Join(s.workDir, filepath.FromSlash(relPath))
	data, err := os.ReadFile(absPath)
	if err != nil {
		return "", fmt.Errorf("read %s at %s: %w", relPath, commitSHA, err)
	}
	uri := fileURI(absPath)

	s.mu.Lock()
	ver := s.openedDocs[uri]
	if ver == 0 {
		s.openedDocs[uri] = 1
		err = s.notifyUnlocked("textDocument/didOpen", map[string]any{
			"textDocument": map[string]any{
				"uri":        uri,
				"languageId": s.lang,
				"version":    1,
				"text":       string(data),
			},
		})
	}
	s.mu.Unlock()
	return uri, err
}

func (s *lspSession) notifyUnlocked(method string, params any) error {
	if s.closed {
		return io.ErrClosedPipe
	}
	b, err := json.Marshal(map[string]any{
		"jsonrpc": "2.0",
		"method":  method,
		"params":  params,
	})
	if err != nil {
		return err
	}
	if _, err := fmt.Fprintf(s.stdin, "Content-Length: %d\r\n\r\n", len(b)); err != nil {
		return err
	}
	_, err = s.stdin.Write(b)
	return err
}

func (s *lspSession) peek(ctx context.Context, commitSHA, relPath string, line0, char0 int, start time.Time) (*PeekResponse, error) {
	uri, err := s.ensureCommitAndDoc(ctx, commitSHA, relPath)
	if err != nil {
		return nil, err
	}
	params := map[string]any{
		"textDocument": map[string]any{"uri": uri},
		"position":     map[string]any{"line": line0, "character": char0},
	}

	// Retry up to a few times if rust-analyzer/gopls is still warming up (-32801 / empty).
	var hoverText string
	var defTarget *DefinitionTarget
	deadline := time.Now().Add(8 * time.Second)
	for attempt := 0; attempt < 6; attempt++ {
		hoverRaw, _ := s.call(ctx, "textDocument/hover", params)
		defRaw, _ := s.call(ctx, "textDocument/definition", params)

		hoverText = extractHoverText(hoverRaw)
		if defURI, defLine0, defChar0, ok := extractFirstLoc(defRaw); ok {
			defTarget = s.buildDefinitionTarget(defURI, defLine0, defChar0)
		}
		if hoverText != "" || defTarget != nil || time.Now().After(deadline) {
			break
		}
		select {
		case <-ctx.Done():
			return nil, ctx.Err()
		case <-time.After(350 * time.Millisecond):
		}
	}

	short := commitSHA
	if len(short) > 8 {
		short = short[:8]
	}
	return &PeekResponse{
		Found:      hoverText != "" || defTarget != nil,
		Source:     fmt.Sprintf("%s at %s", s.serverName, short),
		Language:   s.lang,
		Hover:      hoverText,
		Definition: defTarget,
		LatencyMs:  time.Since(start).Milliseconds(),
	}, nil
}

func (s *lspSession) references(ctx context.Context, commitSHA, relPath string, line0, char0 int, changedFiles map[string]bool, start time.Time) (*ReferencesResponse, error) {
	uri, err := s.ensureCommitAndDoc(ctx, commitSHA, relPath)
	if err != nil {
		return nil, err
	}
	params := map[string]any{
		"textDocument": map[string]any{"uri": uri},
		"position":     map[string]any{"line": line0, "character": char0},
		"context":      map[string]any{"includeDeclaration": true},
	}
	raw, err := s.call(ctx, "textDocument/references", params)
	if err != nil {
		return nil, err
	}

	locs := extractAllLocs(raw)
	sites := make([]ReferenceSite, 0, len(locs))
	for _, l := range locs {
		absPath := uriToPath(l.uri)
		if absPath == "" {
			continue
		}
		rel, inRepo := s.relPathFor(absPath)
		displayPath := absPath
		if inRepo {
			displayPath = rel
		}
		snipStart, snipLines := readSnippet(absPath, l.line0, 1, 3)
		sites = append(sites, ReferenceSite{
			Path:             displayPath,
			InChange:         changedFiles[displayPath],
			Line:             l.line0 + 1,
			Character:        l.char0,
			SnippetStartLine: snipStart,
			SnippetLines:     snipLines,
		})
	}

	// Sort changed-file sites first, then by path & line.
	sort.Slice(sites, func(i, j int) bool {
		if sites[i].InChange != sites[j].InChange {
			return sites[i].InChange
		}
		if sites[i].Path != sites[j].Path {
			return sites[i].Path < sites[j].Path
		}
		return sites[i].Line < sites[j].Line
	})

	short := commitSHA
	if len(short) > 8 {
		short = short[:8]
	}
	return &ReferencesResponse{
		Source:    fmt.Sprintf("%s at %s", s.serverName, short),
		Count:     len(sites),
		Sites:     sites,
		LatencyMs: time.Since(start).Milliseconds(),
	}, nil
}

func (s *lspSession) buildDefinitionTarget(defURI string, line0, char0 int) *DefinitionTarget {
	absPath := uriToPath(defURI)
	if absPath == "" {
		return nil
	}
	rel, inRepo := s.relPathFor(absPath)
	displayPath := absPath
	if inRepo {
		displayPath = rel
	}
	snipStart, snipLines := readSnippet(absPath, line0, 2, 24)
	return &DefinitionTarget{
		Path:             displayPath,
		AbsolutePath:     absPath,
		InRepo:           inRepo,
		Line:             line0 + 1,
		Character:        char0,
		SnippetStartLine: snipStart,
		SnippetLines:     snipLines,
	}
}

func (s *lspSession) relPathFor(absPath string) (string, bool) {
	rel, err := filepath.Rel(s.workDir, absPath)
	if err != nil || strings.HasPrefix(rel, "..") {
		return absPath, false
	}
	return filepath.ToSlash(rel), true
}

func readSnippet(absPath string, targetLine0, beforeLines, maxLines int) (int, []string) {
	b, err := os.ReadFile(absPath)
	if err != nil {
		return targetLine0 + 1, nil
	}
	all := strings.Split(string(b), "\n")
	start := targetLine0 - beforeLines
	if start < 0 {
		start = 0
	}
	end := start + maxLines
	if end > len(all) {
		end = len(all)
	}
	out := make([]string, 0, end-start)
	for i := start; i < end; i++ {
		out = append(out, strings.TrimRight(all[i], "\r"))
	}
	return start + 1, out
}

type simpleLoc struct {
	uri   string
	line0 int
	char0 int
}

func extractFirstLoc(raw json.RawMessage) (string, int, int, bool) {
	locs := extractAllLocs(raw)
	if len(locs) == 0 {
		return "", 0, 0, false
	}
	return locs[0].uri, locs[0].line0, locs[0].char0, true
}

func extractAllLocs(raw json.RawMessage) []simpleLoc {
	trimmed := bytes.TrimSpace(raw)
	if len(trimmed) == 0 || bytes.Equal(trimmed, []byte("null")) || bytes.Equal(trimmed, []byte("[]")) {
		return nil
	}
	type pos struct {
		Line      int `json:"line"`
		Character int `json:"character"`
	}
	type rng struct {
		Start pos `json:"start"`
	}
	type loc struct {
		URI         string `json:"uri"`
		Range       rng    `json:"range"`
		TargetURI   string `json:"targetUri"`
		TargetRange rng    `json:"targetSelectionRange"`
		TargetFull  rng    `json:"targetRange"`
	}
	toSimple := func(l loc) (simpleLoc, bool) {
		if l.URI != "" {
			return simpleLoc{uri: l.URI, line0: l.Range.Start.Line, char0: l.Range.Start.Character}, true
		}
		if l.TargetURI != "" {
			r := l.TargetRange
			if r.Start.Line == 0 && l.TargetFull.Start.Line > 0 {
				r = l.TargetFull
			}
			return simpleLoc{uri: l.TargetURI, line0: r.Start.Line, char0: r.Start.Character}, true
		}
		return simpleLoc{}, false
	}

	var single loc
	if err := json.Unmarshal(trimmed, &single); err == nil {
		if sl, ok := toSimple(single); ok {
			return []simpleLoc{sl}
		}
	}
	var list []loc
	if err := json.Unmarshal(trimmed, &list); err == nil {
		out := make([]simpleLoc, 0, len(list))
		for _, item := range list {
			if sl, ok := toSimple(item); ok {
				out = append(out, sl)
			}
		}
		return out
	}
	return nil
}

func extractHoverText(raw json.RawMessage) string {
	trimmed := bytes.TrimSpace(raw)
	if len(trimmed) == 0 || bytes.Equal(trimmed, []byte("null")) {
		return ""
	}
	var h struct {
		Contents json.RawMessage `json:"contents"`
	}
	if err := json.Unmarshal(trimmed, &h); err != nil || len(h.Contents) == 0 {
		return ""
	}
	// MarkupContent: {kind, value}
	var mc struct {
		Value string `json:"value"`
	}
	if err := json.Unmarshal(h.Contents, &mc); err == nil && mc.Value != "" {
		return strings.TrimSpace(mc.Value)
	}
	// Plain string
	var s string
	if err := json.Unmarshal(h.Contents, &s); err == nil && s != "" {
		return strings.TrimSpace(s)
	}
	// Array of MarkedString
	var arr []json.RawMessage
	if err := json.Unmarshal(h.Contents, &arr); err == nil {
		var parts []string
		for _, el := range arr {
			var str string
			if json.Unmarshal(el, &str) == nil && str != "" {
				parts = append(parts, str)
				continue
			}
			var obj struct {
				Value string `json:"value"`
			}
			if json.Unmarshal(el, &obj) == nil && obj.Value != "" {
				parts = append(parts, obj.Value)
			}
		}
		return strings.TrimSpace(strings.Join(parts, "\n\n"))
	}
	return ""
}

func readMessage(r *bufio.Reader) (json.RawMessage, error) {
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
				return nil, err
			}
			contentLen = n
		}
	}
	if contentLen < 0 {
		return nil, fmt.Errorf("missing Content-Length")
	}
	buf := make([]byte, contentLen)
	if _, err := io.ReadFull(r, buf); err != nil {
		return nil, err
	}
	return json.RawMessage(buf), nil
}

func cleanEnv(workDir string) []string {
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
		"GIT_CONFIG_NOSYSTEM=1",
		"GIT_CONFIG_GLOBAL=/dev/null",
		"GIT_TERMINAL_PROMPT=0",
	}
	if nixPath != "" {
		env = append(env, "NIX_PATH="+nixPath)
	}
	return env
}

func fileURI(absPath string) string {
	return (&url.URL{Scheme: "file", Path: filepath.ToSlash(absPath)}).String()
}

func uriToPath(rawURI string) string {
	u, err := url.Parse(rawURI)
	if err != nil || u.Scheme != "file" {
		return ""
	}
	return filepath.FromSlash(u.Path)
}

func fileExists(p string) bool {
	_, err := os.Stat(p)
	return err == nil
}
