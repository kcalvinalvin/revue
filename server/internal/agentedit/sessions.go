package agentedit

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"
)

var (
	ErrSessionNotFound        = errors.New("work session not found")
	ErrSessionTurnNotFound    = errors.New("work session turn not found")
	ErrSessionRunning         = errors.New("work session is currently running")
	ErrSessionNotCancellable  = errors.New("work session is not running or queued")
	ErrSessionNotQueued       = errors.New("work session is not queued")
	ErrSessionWorkspaceLocked = errors.New("cannot change repo, workspace mode, baseRef, or branch after workspace is created")
	ErrEmptySessionPrompt     = errors.New("prompt is required")
	ErrInvalidWorkspaceMode   = errors.New("workspaceMode must be 'worktree' or 'local'")
	ErrInvalidBranchName      = errors.New("invalid git branch name")
)

const (
	WorkspaceModeWorktree = "worktree"
	WorkspaceModeLocal    = "local"
)

// WorkSessionTurn is one prompt/response turn inside a feature WorkSession.
type WorkSessionTurn struct {
	ID          string   `json:"id"`
	Prompt      string   `json:"prompt"`
	Response    string   `json:"response,omitempty"`
	Summary     string   `json:"summary,omitempty"`
	Backend     string   `json:"backend"`
	Model       string   `json:"model,omitempty"`
	Effort      string   `json:"effort,omitempty"`
	Status      string   `json:"status"` // queued, running, succeeded, failed, cancelled
	Stage       string   `json:"stage,omitempty"`
	Progress    []string `json:"progress,omitempty"`
	Error       string   `json:"error,omitempty"`
	RunID       string   `json:"runId,omitempty"`
	TurnOrder   int      `json:"turnOrder,omitempty"`
	HeadSHA     string   `json:"headSha,omitempty"`
	ShortHead   string   `json:"shortHead,omitempty"`
	CommitCount int      `json:"commitCount,omitempty"`
	DiffStat    string   `json:"diffStat,omitempty"`
	CreatedAt   string   `json:"createdAt"`
	CompletedAt string   `json:"completedAt,omitempty"`
}

// WorkSession tracks a standalone feature/task session (creating a fresh worktree+branch when needed)
// managed through Revue's T3-Code-style Work Queue tab.
type WorkSession struct {
	ID              string            `json:"id"`
	Title           string            `json:"title"`
	RepoPath        string            `json:"repoPath"`
	RepoName        string            `json:"repoName"`
	RepoDisplayName string            `json:"repoDisplayName"`
	WorkspaceMode   string            `json:"workspaceMode"` // "worktree" or "local"
	BaseRef         string            `json:"baseRef"`
	BaseSHA         string            `json:"baseSha,omitempty"`
	Branch          string            `json:"branch,omitempty"`
	WorktreePath    string            `json:"worktreePath,omitempty"`
	ReviewID        string            `json:"reviewId,omitempty"`
	Backend         string            `json:"backend"`
	Model           string            `json:"model,omitempty"`
	Effort          string            `json:"effort,omitempty"`
	Status          string            `json:"status"` // queued, running, completed, failed, cancelled
	Settled         bool              `json:"settled,omitempty"`
	Stage           string            `json:"stage,omitempty"`
	QueueOrder      int               `json:"queueOrder,omitempty"`
	QueuePosition   int               `json:"queuePosition,omitempty"`
	Progress        []string          `json:"progress,omitempty"`
	Turns           []WorkSessionTurn `json:"turns"`
	CommitCount     int               `json:"commitCount,omitempty"`
	HeadSHA         string            `json:"headSha,omitempty"`
	ShortHead       string            `json:"shortHead,omitempty"`
	DiffStat        string            `json:"diffStat,omitempty"`
	Error           string            `json:"error,omitempty"`
	CreatedAt       string            `json:"createdAt"`
	UpdatedAt       string            `json:"updatedAt"`
	CompletedAt     string            `json:"completedAt,omitempty"`
}

// WorkSessionsState is the durable on-disk representation persisted in <stateDir>/sessions.json.
type WorkSessionsState struct {
	QueuePaused bool          `json:"queuePaused"`
	Sessions    []WorkSession `json:"sessions"`
}

// CreateWorkSessionRequest creates a new feature/task session (either queued or started immediately).
type CreateWorkSessionRequest struct {
	RepoPath      string `json:"repoPath"`
	Title         string `json:"title,omitempty"`
	Prompt        string `json:"prompt"`
	BaseRef       string `json:"baseRef,omitempty"`
	Branch        string `json:"branch,omitempty"`
	WorkspaceMode string `json:"workspaceMode,omitempty"` // "worktree" (default) or "local"
	Backend       string `json:"backend,omitempty"`
	Model         string `json:"model,omitempty"`
	Effort        string `json:"effort,omitempty"`
	StartMode     string `json:"startMode,omitempty"` // "queue" (default) or "now"
}

// UpdateWorkSessionRequest edits a queued session's prompt/title/target/backend before it starts.
type UpdateWorkSessionRequest struct {
	Title         *string `json:"title,omitempty"`
	Prompt        *string `json:"prompt,omitempty"`
	RepoPath      *string `json:"repoPath,omitempty"`
	BaseRef       *string `json:"baseRef,omitempty"`
	Branch        *string `json:"branch,omitempty"`
	WorkspaceMode *string `json:"workspaceMode,omitempty"`
	Backend       *string `json:"backend,omitempty"`
	Model         *string `json:"model,omitempty"`
	Effort        *string `json:"effort,omitempty"`
}

// ReorderWorkSessionsRequest moves a queued session before beforeSessionId (or to the end when empty).
type ReorderWorkSessionsRequest struct {
	SessionID       string `json:"sessionId"`
	BeforeSessionID string `json:"beforeSessionId,omitempty"`
}

// AddWorkSessionTurnRequest sends or queues a follow-up turn inside an existing WorkSession.
type AddWorkSessionTurnRequest struct {
	Prompt  string `json:"prompt"`
	Backend string `json:"backend,omitempty"`
	Model   string `json:"model,omitempty"`
	Effort  string `json:"effort,omitempty"`
}

// UpdateWorkSessionTurnRequest edits a queued follow-up turn's prompt/backend before it runs.
type UpdateWorkSessionTurnRequest struct {
	Prompt  *string `json:"prompt,omitempty"`
	Backend *string `json:"backend,omitempty"`
	Model   *string `json:"model,omitempty"`
	Effort  *string `json:"effort,omitempty"`
}

// ReorderWorkSessionTurnsRequest reorders queued follow-up turns within a session.
type ReorderWorkSessionTurnsRequest struct {
	TurnID       string `json:"turnId"`
	BeforeTurnID string `json:"beforeTurnId,omitempty"`
}

type pendingSessionAttach struct {
	sessionID string
	turnID    string
}

func newSessionID() string {
	var raw [6]byte
	_, _ = rand.Read(raw[:])
	return "sess_" + hex.EncodeToString(raw[:])
}

func newSessionTurnID() string {
	var raw [6]byte
	_, _ = rand.Read(raw[:])
	return "sturn_" + hex.EncodeToString(raw[:])
}

func (m *Manager) sessionsFilePath() string {
	return filepath.Join(m.stateDir, "sessions.json")
}

func (m *Manager) loadSessionsLocked() (WorkSessionsState, error) {
	b, err := os.ReadFile(m.sessionsFilePath())
	if err != nil {
		if os.IsNotExist(err) {
			return WorkSessionsState{Sessions: []WorkSession{}}, nil
		}
		return WorkSessionsState{}, err
	}
	var st WorkSessionsState
	if err := json.Unmarshal(b, &st); err != nil {
		return WorkSessionsState{}, err
	}
	if st.Sessions == nil {
		st.Sessions = []WorkSession{}
	}
	populateSessionQueuePositions(st.Sessions)
	return st, nil
}

func (m *Manager) saveSessionsLocked(st WorkSessionsState) error {
	if st.Sessions == nil {
		st.Sessions = []WorkSession{}
	}
	populateSessionQueuePositions(st.Sessions)
	return writeJSONAtomic(m.sessionsFilePath(), st)
}

func compareQueuedSessionOrder(a, b WorkSession) bool {
	ao, bo := a.QueueOrder, b.QueueOrder
	if ao > 0 && bo > 0 && ao != bo {
		return ao < bo
	}
	if (ao > 0) != (bo > 0) {
		return ao > 0
	}
	if a.CreatedAt != b.CreatedAt {
		return a.CreatedAt < b.CreatedAt
	}
	return a.ID < b.ID
}

func populateSessionQueuePositions(sessions []WorkSession) {
	var queuedIdxs []int
	for i := range sessions {
		sessions[i].QueuePosition = 0
		if sessions[i].Status == "queued" {
			queuedIdxs = append(queuedIdxs, i)
		}
	}
	if len(queuedIdxs) == 0 {
		return
	}
	sort.SliceStable(queuedIdxs, func(i, j int) bool {
		return compareQueuedSessionOrder(sessions[queuedIdxs[i]], sessions[queuedIdxs[j]])
	})
	for pos, idx := range queuedIdxs {
		sessions[idx].QueuePosition = pos + 1
	}
}

func nextSessionQueueOrderLocked(sessions []WorkSession) int {
	maxOrder := 0
	for _, s := range sessions {
		if s.QueueOrder > maxOrder {
			maxOrder = s.QueueOrder
		}
	}
	return maxOrder + 1
}

func nextSessionTurnOrder(turns []WorkSessionTurn) int {
	maxOrder := len(turns)
	for i, t := range turns {
		ord := t.TurnOrder
		if ord <= 0 {
			ord = i + 1
		}
		if ord > maxOrder {
			maxOrder = ord
		}
	}
	return maxOrder + 1
}

func effectiveSessionTurnOrder(t WorkSessionTurn, idx int) int {
	if t.TurnOrder > 0 {
		return t.TurnOrder
	}
	return idx + 1
}

func compareQueuedSessionTurnOrder(a WorkSessionTurn, idxA int, b WorkSessionTurn, idxB int) bool {
	ao := effectiveSessionTurnOrder(a, idxA)
	bo := effectiveSessionTurnOrder(b, idxB)
	if ao != bo {
		return ao < bo
	}
	if a.CreatedAt != b.CreatedAt {
		return a.CreatedAt < b.CreatedAt
	}
	return idxA < idxB
}

func findSessionIndex(sessions []WorkSession, id string) int {
	for i := range sessions {
		if sessions[i].ID == id {
			return i
		}
	}
	return -1
}

func findSessionTurnIndex(turns []WorkSessionTurn, id string) int {
	for i := range turns {
		if turns[i].ID == id {
			return i
		}
	}
	return -1
}

func (s *WorkSession) appendProgress(msg string) {
	msg = strings.TrimSpace(msg)
	if msg == "" {
		return
	}
	if n := len(s.Progress); n > 0 && s.Progress[n-1] == msg {
		return
	}
	s.Progress = append(s.Progress, msg)
	if len(s.Progress) > 40 {
		s.Progress = s.Progress[len(s.Progress)-40:]
	}
}

func (t *WorkSessionTurn) appendProgress(msg string) {
	msg = strings.TrimSpace(msg)
	if msg == "" {
		return
	}
	if n := len(t.Progress); n > 0 && t.Progress[n-1] == msg {
		return
	}
	t.Progress = append(t.Progress, msg)
	if len(t.Progress) > 40 {
		t.Progress = t.Progress[len(t.Progress)-40:]
	}
}

func (m *Manager) sessionWorkdirKey(sess WorkSession) string {
	if sess.WorkspaceMode == WorkspaceModeLocal {
		return filepath.Clean(sess.RepoPath)
	}
	if sess.WorktreePath != "" {
		return filepath.Clean(sess.WorktreePath)
	}
	return filepath.Clean(filepath.Join(m.stateDir, "session-worktrees", sess.ID))
}

func sessionHasStartedWorkspace(sess WorkSession) bool {
	if strings.TrimSpace(sess.WorktreePath) != "" || strings.TrimSpace(sess.HeadSHA) != "" {
		return true
	}
	for _, t := range sess.Turns {
		if t.Status != "queued" {
			return true
		}
	}
	return false
}

func (m *Manager) isManagedSessionWorktreePath(wtPath string) bool {
	wtPath = strings.TrimSpace(wtPath)
	if wtPath == "" || m.stateDir == "" {
		return false
	}
	base := filepath.Clean(filepath.Join(m.stateDir, "session-worktrees"))
	cleanWT := filepath.Clean(wtPath)
	rel, err := filepath.Rel(base, cleanWT)
	if err != nil {
		return false
	}
	return rel != "." && rel != ".." && !strings.HasPrefix(rel, ".."+string(filepath.Separator))
}

func deriveSessionTitle(explicitTitle, prompt string) string {
	t := strings.TrimSpace(explicitTitle)
	if t != "" {
		return truncateText(strings.Join(strings.Fields(t), " "), 80)
	}
	for _, line := range strings.Split(strings.ReplaceAll(prompt, "\r\n", "\n"), "\n") {
		cleaned := strings.TrimSpace(line)
		cleaned = strings.TrimLeft(cleaned, "#-*•> ")
		cleaned = strings.TrimSpace(cleaned)
		if cleaned != "" {
			cleaned = strings.Join(strings.Fields(cleaned), " ")
			runes := []rune(cleaned)
			if len(runes) > 68 {
				prefix := string(runes[:68])
				if sp := strings.LastIndex(prefix, " "); sp > 24 {
					cleaned = strings.TrimSpace(prefix[:sp]) + "…"
				} else {
					cleaned = strings.TrimSpace(string(runes[:67])) + "…"
				}
			}
			return cleaned
		}
	}
	return "New feature session"
}

func normalizeWorkspaceMode(raw string) (string, error) {
	mode := strings.ToLower(strings.TrimSpace(raw))
	if mode == "" {
		return WorkspaceModeWorktree, nil
	}
	if mode != WorkspaceModeWorktree && mode != WorkspaceModeLocal {
		return "", ErrInvalidWorkspaceMode
	}
	return mode, nil
}

func sanitizeBranchSlug(raw string) string {
	var b strings.Builder
	lastDash := false
	for _, r := range strings.ToLower(strings.TrimSpace(raw)) {
		if (r >= 'a' && r <= 'z') || (r >= '0' && r <= '9') {
			b.WriteRune(r)
			lastDash = false
		} else if !lastDash && b.Len() > 0 {
			b.WriteByte('-')
			lastDash = true
		}
		if b.Len() >= 36 {
			break
		}
	}
	slug := strings.Trim(b.String(), "-")
	if slug == "" {
		return "task"
	}
	return slug
}

func validateRequestedBranchName(ctx context.Context, repoPath, branch string) error {
	branch = strings.TrimSpace(branch)
	if branch == "" {
		return nil
	}
	if strings.HasPrefix(branch, "-") || strings.ContainsAny(branch, " \t\r\n") {
		return fmt.Errorf("%w: %q", ErrInvalidBranchName, branch)
	}
	if _, err := gitRun(ctx, repoPath, nil, "check-ref-format", "--branch", branch); err != nil {
		return fmt.Errorf("%w: %q", ErrInvalidBranchName, branch)
	}
	return nil
}

func trimSessionsPreservingActive(list []WorkSession, maxLen int) []WorkSession {
	if len(list) <= maxLen {
		return list
	}
	keep := make([]bool, len(list))
	kept := 0
	for i, s := range list {
		if s.Status == "running" || s.Status == "queued" || !s.Settled {
			keep[i] = true
			kept++
		}
	}
	for i := len(list) - 1; i >= 0 && kept < maxLen; i-- {
		if keep[i] {
			continue
		}
		keep[i] = true
		kept++
	}
	out := make([]WorkSession, 0, kept)
	for i, s := range list {
		if keep[i] {
			out = append(out, s)
		}
	}
	return out
}

func sortSessionsForList(sessions []WorkSession) []WorkSession {
	if len(sessions) == 0 {
		return []WorkSession{}
	}
	out := append([]WorkSession(nil), sessions...)
	populateSessionQueuePositions(out)
	// Return newest updated first (client groups running, queued by queuePosition, ready, settled).
	sort.SliceStable(out, func(i, j int) bool {
		if out[i].UpdatedAt != out[j].UpdatedAt {
			return out[i].UpdatedAt > out[j].UpdatedAt
		}
		return out[i].CreatedAt > out[j].CreatedAt
	})
	return out
}

// ListWorkSessions returns the current queue pause flag and all persisted feature work sessions.
func (m *Manager) ListWorkSessions() (WorkSessionsState, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	st, err := m.loadSessionsLocked()
	if err != nil {
		return WorkSessionsState{}, err
	}
	st.Sessions = sortSessionsForList(st.Sessions)
	return st, nil
}

// GetWorkSession returns a single WorkSession by ID.
func (m *Manager) GetWorkSession(sessionID string) (WorkSession, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	st, err := m.loadSessionsLocked()
	if err != nil {
		return WorkSession{}, err
	}
	idx := findSessionIndex(st.Sessions, sessionID)
	if idx < 0 {
		return WorkSession{}, ErrSessionNotFound
	}
	return st.Sessions[idx], nil
}

// SetWorkQueuePaused pauses or resumes automatic draining of queued feature sessions.
func (m *Manager) SetWorkQueuePaused(paused bool) (WorkSessionsState, error) {
	m.mu.Lock()
	st, err := m.loadSessionsLocked()
	if err != nil {
		m.mu.Unlock()
		return WorkSessionsState{}, err
	}
	st.QueuePaused = paused
	if err := m.saveSessionsLocked(st); err != nil {
		m.mu.Unlock()
		return WorkSessionsState{}, err
	}
	m.mu.Unlock()

	if !paused {
		m.scheduleSessions()
	}
	m.emit("work_queue_pause_changed", fmt.Sprintf("%v", paused))
	return m.ListWorkSessions()
}

func (m *Manager) cachedModelSnapshot(backend string) BackendModelSnapshot {
	if m.modelCatalog == nil {
		return BackendModelSnapshot{}
	}
	return m.modelCatalog.CachedSnapshot(backend)
}

func findModelOptionInList(models []ModelOption, modelID string) (ModelOption, bool) {
	for _, opt := range models {
		if strings.EqualFold(opt.ID, modelID) {
			return opt, true
		}
	}
	return ModelOption{}, false
}

func (m *Manager) resolveSessionModelAndEffort(
	backend string,
	rawModel string,
	rawEffort string,
	fallbackModel string,
	fallbackEffort string,
	inheritFallback bool,
) (string, string, error) {
	model, err := ValidateModelName(rawModel)
	if err != nil {
		return "", "", err
	}
	effort, err := NormalizeEffort(rawEffort)
	if err != nil {
		return "", "", err
	}

	if IsReadOnlyBackend(backend) {
		return "", "", fmt.Errorf("backend %q is read-only and only supports Ask AI questions", backend)
	}
	if backend != "agy" {
		if effort != "" {
			return "", "", fmt.Errorf("effort %q is supported only for Antigravity (agy)", effort)
		}
		if model == "" && inheritFallback {
			model = strings.TrimSpace(fallbackModel)
		}
		if model == "" && inheritFallback && backend == m.defaultBackend {
			model = m.defaultModel
		}
		return model, "", nil
	}
	if effort == "off" {
		return "", "", fmt.Errorf("effort %q is not supported for Antigravity (agy)", effort)
	}

	snap := m.cachedModelSnapshot("agy")
	if model != "" && len(snap.Models) > 0 {
		model, effort = resolveAgySelectionAgainstCatalog(model, effort, snap.Models, snap.entries)
	} else if model != "" && effort != "" {
		if base, _, ok := splitModelEffortSuffix(model); ok {
			model = base
		}
	}

	if model == "" && effort == "" && inheritFallback {
		model = strings.TrimSpace(fallbackModel)
		effort = strings.ToLower(strings.TrimSpace(fallbackEffort))
		if model == "" && effort == "" && backend == m.defaultBackend {
			model = m.defaultModel
			effort = m.defaultEffort
		}
		if model != "" && len(snap.Models) > 0 {
			model, effort = resolveAgySelectionAgainstCatalog(model, effort, snap.Models, snap.entries)
		}
	} else if model == "" && effort != "" {
		if inheritFallback && strings.TrimSpace(fallbackModel) != "" {
			model = strings.TrimSpace(fallbackModel)
		} else if backend == m.defaultBackend && m.defaultModel != "" {
			model = m.defaultModel
		} else if snap.DefaultModel != "" {
			model = snap.DefaultModel
		}
		if model != "" && len(snap.Models) > 0 {
			model, effort = resolveAgySelectionAgainstCatalog(model, effort, snap.Models, snap.entries)
		}
	}

	if effort != "" && model != "" && len(snap.Models) > 0 {
		if opt, found := findModelOptionInList(snap.Models, model); found {
			if len(opt.Efforts) == 0 {
				return "", "", fmt.Errorf("model %q does not support effort levels", opt.ID)
			}
			if !containsString(opt.Efforts, effort) {
				return "", "", fmt.Errorf("effort %q is not supported for model %q (available: %s)", effort, opt.ID, strings.Join(opt.Efforts, ", "))
			}
		}
	}

	return model, effort, nil
}

func (m *Manager) resolvePatchedModelAndEffort(
	prevBackend string,
	prevModel string,
	prevEffort string,
	newBackend *string,
	newModel *string,
	newEffort *string,
) (string, string, string, error) {
	backend := prevBackend
	if newBackend != nil {
		b, err := NormalizeBackend(*newBackend, prevBackend)
		if err != nil {
			return "", "", "", err
		}
		backend = b
	}
	backendChanged := backend != prevBackend

	targetModel := prevModel
	if newModel != nil {
		targetModel = strings.TrimSpace(*newModel)
	} else if backendChanged {
		targetModel = ""
	}

	targetEffort := prevEffort
	if newEffort != nil {
		targetEffort = strings.TrimSpace(*newEffort)
	} else if backendChanged {
		targetEffort = ""
	} else if newModel != nil && targetModel != strings.TrimSpace(prevModel) {
		// Model was changed without an explicit effort update: keep previous effort only if still valid.
		if targetModel == "" {
			targetEffort = ""
		} else if backend == "agy" && targetEffort != "" {
			snap := m.cachedModelSnapshot("agy")
			resolvedM, resolvedEff := resolveAgySelectionAgainstCatalog(targetModel, "", snap.Models, snap.entries)
			if resolvedEff != "" {
				targetEffort = resolvedEff
			} else if opt, found := findModelOptionInList(snap.Models, resolvedM); found {
				if !containsString(opt.Efforts, strings.ToLower(strings.TrimSpace(targetEffort))) {
					targetEffort = ""
				}
			}
		}
	}

	model, effort, err := m.resolveSessionModelAndEffort(backend, targetModel, targetEffort, "", "", false)
	if err != nil {
		return "", "", "", err
	}
	return backend, model, effort, nil
}

// CreateWorkSession creates a new feature/task session on any discovered/registered repo,
// queuing it in FIFO order by default or launching it immediately when StartMode == "now".
func (m *Manager) CreateWorkSession(ctx context.Context, req CreateWorkSessionRequest) (WorkSession, error) {
	if m.isShuttingDown() {
		return WorkSession{}, ErrDetached
	}
	prompt := strings.TrimSpace(req.Prompt)
	if prompt == "" {
		return WorkSession{}, ErrEmptySessionPrompt
	}

	repoInfo, err := m.reviews.ResolveRepo(ctx, req.RepoPath)
	if err != nil {
		return WorkSession{}, err
	}

	wsMode, err := normalizeWorkspaceMode(req.WorkspaceMode)
	if err != nil {
		return WorkSession{}, err
	}

	backend, err := NormalizeBackend(req.Backend, m.defaultBackend)
	if err != nil {
		return WorkSession{}, err
	}
	model, effort, err := m.resolveSessionModelAndEffort(backend, req.Model, req.Effort, "", "", true)
	if err != nil {
		return WorkSession{}, err
	}

	baseRef := strings.TrimSpace(req.BaseRef)
	if baseRef == "" {
		baseRef = repoInfo.DefaultBaseRef
	}
	if strings.HasPrefix(baseRef, "-") {
		return WorkSession{}, fmt.Errorf("invalid baseRef %q", baseRef)
	}
	if _, err := gitRun(ctx, repoInfo.Path, nil, "rev-parse", "--verify", baseRef+"^{commit}"); err != nil {
		return WorkSession{}, fmt.Errorf("invalid baseRef %q: %w", baseRef, err)
	}

	branch := strings.TrimSpace(req.Branch)
	if wsMode == WorkspaceModeWorktree && branch != "" {
		if err := validateRequestedBranchName(ctx, repoInfo.Path, branch); err != nil {
			return WorkSession{}, err
		}
	}

	startMode := strings.ToLower(strings.TrimSpace(req.StartMode))
	if startMode == "" {
		startMode = "queue"
	}
	if startMode != "queue" && startMode != "now" {
		return WorkSession{}, fmt.Errorf("invalid startMode %q (expected 'queue' or 'now')", req.StartMode)
	}

	now := time.Now().UTC().Format(time.RFC3339)
	sessID := newSessionID()
	turnID := newSessionTurnID()
	title := deriveSessionTitle(req.Title, prompt)

	if wsMode == WorkspaceModeLocal {
		branch = repoInfo.CurrentBranch
	}

	turn := WorkSessionTurn{
		ID:        turnID,
		Prompt:    prompt,
		Backend:   backend,
		Model:     model,
		Effort:    effort,
		Status:    "queued",
		Stage:     "queued",
		Progress:  []string{"Queued — waiting to start..."},
		TurnOrder: 1,
		CreatedAt: now,
	}

	sess := WorkSession{
		ID:              sessID,
		Title:           title,
		RepoPath:        repoInfo.Path,
		RepoName:        repoInfo.Name,
		RepoDisplayName: repoInfo.DisplayName,
		WorkspaceMode:   wsMode,
		BaseRef:         baseRef,
		Branch:          branch,
		Backend:         backend,
		Model:           model,
		Effort:          effort,
		Status:          "queued",
		Stage:           "queued",
		Progress:        []string{"Queued in Work Queue"},
		Turns:           []WorkSessionTurn{turn},
		CreatedAt:       now,
		UpdatedAt:       now,
	}

	var (
		launchNow bool
		runCtx    context.Context
		cancel    context.CancelFunc
	)

	m.mu.Lock()
	if m.isShuttingDown() {
		m.mu.Unlock()
		return WorkSession{}, ErrDetached
	}
	st, err := m.loadSessionsLocked()
	if err != nil {
		m.mu.Unlock()
		return WorkSession{}, err
	}
	sess.QueueOrder = nextSessionQueueOrderLocked(st.Sessions)

	workdirKey := m.sessionWorkdirKey(sess)
	canStartWorkdir := !m.isRepoBusyLocked(workdirKey)

	if startMode == "now" && canStartWorkdir {
		launchNow = true
	} else if startMode == "queue" && !st.QueuePaused && len(m.activeSessions) == 0 && canStartWorkdir {
		launchNow = true
	}

	if launchNow {
		runCtx, cancel = m.newSessionRunContext()
		sess.Status = "running"
		sess.Stage = "preparing"
		sess.QueueOrder = 0
		sess.QueuePosition = 0
		sess.Progress = []string{fmt.Sprintf("Starting %s in %s...", backend, repoInfo.DisplayName)}
		sess.Turns[0].Status = "running"
		sess.Turns[0].Stage = "preparing"
		sess.Turns[0].Progress = []string{fmt.Sprintf("Starting %s in %s...", backend, repoInfo.DisplayName)}
		m.activeSessions[sessID] = true
		m.sessionCancels[sessID] = cancel
		m.activeSessionWorkdir[workdirKey] = sessID
		m.watcherWG.Add(1)
	}

	st.Sessions = append(st.Sessions, sess)
	st.Sessions = trimSessionsPreservingActive(st.Sessions, 120)
	if err := m.saveSessionsLocked(st); err != nil {
		if launchNow {
			m.clearActiveSessionLocked(sessID, workdirKey)
			m.watcherWG.Done()
			cancel()
		}
		m.mu.Unlock()
		return WorkSession{}, err
	}
	// Reload saved copy with populated queuePosition.
	if idx := findSessionIndex(st.Sessions, sessID); idx >= 0 {
		sess = st.Sessions[idx]
	}
	m.mu.Unlock()

	if launchNow {
		m.emit("work_session_started", sessID)
		go m.executeWorkSessionTurn(runCtx, cancel, sessID, turnID, false)
	} else {
		m.emit("work_session_queued", sessID)
	}
	return sess, nil
}

// StartQueuedWorkSession promotes a queued WorkSession to run immediately (bypassing pause / FIFO wait).
func (m *Manager) StartQueuedWorkSession(sessionID string) (WorkSession, error) {
	if m.isShuttingDown() {
		return WorkSession{}, ErrDetached
	}
	now := time.Now().UTC().Format(time.RFC3339)

	m.mu.Lock()
	if m.isShuttingDown() {
		m.mu.Unlock()
		return WorkSession{}, ErrDetached
	}
	st, err := m.loadSessionsLocked()
	if err != nil {
		m.mu.Unlock()
		return WorkSession{}, err
	}
	idx := findSessionIndex(st.Sessions, sessionID)
	if idx < 0 {
		m.mu.Unlock()
		return WorkSession{}, ErrSessionNotFound
	}
	sess := &st.Sessions[idx]
	if sess.Status != "queued" {
		m.mu.Unlock()
		return WorkSession{}, ErrSessionNotQueued
	}
	workdirKey := m.sessionWorkdirKey(*sess)
	if m.isRepoBusyLocked(workdirKey) {
		m.mu.Unlock()
		return WorkSession{}, ErrEditInProgress
	}
	turnIdx := nextQueuedSessionTurnIndex(sess.Turns)
	if turnIdx < 0 {
		m.mu.Unlock()
		return WorkSession{}, ErrSessionTurnNotFound
	}

	runCtx, cancel := m.newSessionRunContext()
	turnID := sess.Turns[turnIdx].ID
	startMsg := fmt.Sprintf("Starting %s in %s...", sess.Turns[turnIdx].Backend, sess.RepoDisplayName)
	sess.Status = "running"
	sess.Stage = "preparing"
	sess.Backend = sess.Turns[turnIdx].Backend
	sess.Model = sess.Turns[turnIdx].Model
	sess.Effort = sess.Turns[turnIdx].Effort
	sess.QueueOrder = 0
	sess.QueuePosition = 0
	sess.UpdatedAt = now
	sess.appendProgress(startMsg)
	sess.Turns[turnIdx].Status = "running"
	sess.Turns[turnIdx].Stage = "preparing"
	sess.Turns[turnIdx].appendProgress(startMsg)

	m.activeSessions[sessionID] = true
	m.sessionCancels[sessionID] = cancel
	m.activeSessionWorkdir[workdirKey] = sessionID
	m.watcherWG.Add(1)

	if err := m.saveSessionsLocked(st); err != nil {
		m.clearActiveSessionLocked(sessionID, workdirKey)
		m.watcherWG.Done()
		cancel()
		m.mu.Unlock()
		return WorkSession{}, err
	}
	out := *sess
	m.mu.Unlock()

	m.emit("work_session_started", sessionID)
	go m.executeWorkSessionTurn(runCtx, cancel, sessionID, turnID, false)
	return out, nil
}

// UpdateQueuedWorkSession edits a queued WorkSession before it starts running.
func (m *Manager) UpdateQueuedWorkSession(ctx context.Context, sessionID string, req UpdateWorkSessionRequest) (WorkSession, error) {
	if m.isShuttingDown() {
		return WorkSession{}, ErrDetached
	}

	// Pre-validate optional repo/base/branch outside m.mu.
	var (
		newRepoPath        string
		newRepoName        string
		newRepoDisplayName string
		newDefaultBase     string
		newCurrentBranch   string
	)
	if req.RepoPath != nil {
		info, err := m.reviews.ResolveRepo(ctx, *req.RepoPath)
		if err != nil {
			return WorkSession{}, err
		}
		newRepoPath = info.Path
		newRepoName = info.Name
		newRepoDisplayName = info.DisplayName
		newDefaultBase = info.DefaultBaseRef
		newCurrentBranch = info.CurrentBranch
	}

	// Read current repoPath for validating baseRef/branch if repo didn't change.
	m.mu.Lock()
	curSt, err := m.loadSessionsLocked()
	if err != nil {
		m.mu.Unlock()
		return WorkSession{}, err
	}
	curIdx := findSessionIndex(curSt.Sessions, sessionID)
	if curIdx < 0 {
		m.mu.Unlock()
		return WorkSession{}, ErrSessionNotFound
	}
	curSess := curSt.Sessions[curIdx]
	if curSess.Status != "queued" {
		m.mu.Unlock()
		return WorkSession{}, ErrSessionNotQueued
	}
	effectiveRepoPath := curSess.RepoPath
	effectiveMode := curSess.WorkspaceMode
	wasStarted := sessionHasStartedWorkspace(curSess)
	m.mu.Unlock()

	if newRepoPath != "" {
		effectiveRepoPath = newRepoPath
	}
	if req.WorkspaceMode != nil {
		mode, err := normalizeWorkspaceMode(*req.WorkspaceMode)
		if err != nil {
			return WorkSession{}, err
		}
		effectiveMode = mode
	}
	if wasStarted {
		if (newRepoPath != "" && newRepoPath != curSess.RepoPath) ||
			(req.WorkspaceMode != nil && effectiveMode != curSess.WorkspaceMode) ||
			(req.BaseRef != nil && strings.TrimSpace(*req.BaseRef) != curSess.BaseRef) ||
			(req.Branch != nil && strings.TrimSpace(*req.Branch) != curSess.Branch) {
			return WorkSession{}, ErrSessionWorkspaceLocked
		}
	}
	if req.BaseRef != nil && !wasStarted {
		br := strings.TrimSpace(*req.BaseRef)
		if br != "" {
			if strings.HasPrefix(br, "-") {
				return WorkSession{}, fmt.Errorf("invalid baseRef %q", br)
			}
			if _, err := gitRun(ctx, effectiveRepoPath, nil, "rev-parse", "--verify", br+"^{commit}"); err != nil {
				return WorkSession{}, fmt.Errorf("invalid baseRef %q: %w", br, err)
			}
		}
	}
	if req.Branch != nil && effectiveMode == WorkspaceModeWorktree && !wasStarted {
		if err := validateRequestedBranchName(ctx, effectiveRepoPath, *req.Branch); err != nil {
			return WorkSession{}, err
		}
	}
	if effectiveMode == WorkspaceModeLocal && newCurrentBranch == "" && !wasStarted &&
		(req.WorkspaceMode != nil || req.Branch != nil) {
		if b, bErr := gitRun(ctx, effectiveRepoPath, nil, "rev-parse", "--abbrev-ref", "HEAD"); bErr == nil {
			newCurrentBranch = strings.TrimSpace(b)
		}
	}

	now := time.Now().UTC().Format(time.RFC3339)
	m.mu.Lock()
	defer m.mu.Unlock()

	st, err := m.loadSessionsLocked()
	if err != nil {
		return WorkSession{}, err
	}
	idx := findSessionIndex(st.Sessions, sessionID)
	if idx < 0 {
		return WorkSession{}, ErrSessionNotFound
	}
	sess := &st.Sessions[idx]
	if sess.Status != "queued" {
		return WorkSession{}, ErrSessionNotQueued
	}
	startedNow := sessionHasStartedWorkspace(*sess)
	if startedNow {
		if (newRepoPath != "" && newRepoPath != sess.RepoPath) ||
			(req.WorkspaceMode != nil && effectiveMode != sess.WorkspaceMode) ||
			(req.BaseRef != nil && strings.TrimSpace(*req.BaseRef) != sess.BaseRef) ||
			(req.Branch != nil && strings.TrimSpace(*req.Branch) != sess.Branch) {
			return WorkSession{}, ErrSessionWorkspaceLocked
		}
	}

	if !startedNow {
		if newRepoPath != "" {
			sess.RepoPath = newRepoPath
			sess.RepoName = newRepoName
			sess.RepoDisplayName = newRepoDisplayName
			if req.BaseRef == nil {
				sess.BaseRef = newDefaultBase
			}
		}
		if req.WorkspaceMode != nil {
			sess.WorkspaceMode = effectiveMode
		}
		if req.BaseRef != nil {
			br := strings.TrimSpace(*req.BaseRef)
			if br == "" && newDefaultBase != "" {
				br = newDefaultBase
			}
			if br != "" {
				sess.BaseRef = br
			}
		}
		if sess.WorkspaceMode == WorkspaceModeLocal {
			if newCurrentBranch != "" {
				sess.Branch = newCurrentBranch
			}
		} else if req.Branch != nil {
			sess.Branch = strings.TrimSpace(*req.Branch)
		}
	}

	nextTurnIdx := nextQueuedSessionTurnIndex(sess.Turns)
	if req.Prompt != nil {
		trimmedPrompt := strings.TrimSpace(*req.Prompt)
		if trimmedPrompt == "" {
			return WorkSession{}, ErrEmptySessionPrompt
		}
		if nextTurnIdx < 0 {
			return WorkSession{}, ErrSessionTurnNotFound
		}
		oldAuto := deriveSessionTitle("", sess.Turns[nextTurnIdx].Prompt)
		sess.Turns[nextTurnIdx].Prompt = trimmedPrompt
		if nextTurnIdx == 0 && req.Title == nil && sess.Title == oldAuto {
			sess.Title = deriveSessionTitle("", trimmedPrompt)
		}
	}
	if req.Title != nil {
		seedPrompt := ""
		if len(sess.Turns) > 0 {
			seedPrompt = sess.Turns[0].Prompt
		}
		sess.Title = deriveSessionTitle(*req.Title, seedPrompt)
	}
	if req.Backend != nil || req.Model != nil || req.Effort != nil {
		prevBackend, prevModel, prevEffort := sess.Backend, sess.Model, sess.Effort
		if nextTurnIdx >= 0 {
			prevBackend = sess.Turns[nextTurnIdx].Backend
			prevModel = sess.Turns[nextTurnIdx].Model
			prevEffort = sess.Turns[nextTurnIdx].Effort
		}
		b, mod, eff, err := m.resolvePatchedModelAndEffort(
			prevBackend,
			prevModel,
			prevEffort,
			req.Backend,
			req.Model,
			req.Effort,
		)
		if err != nil {
			return WorkSession{}, err
		}
		sess.Backend = b
		sess.Model = mod
		sess.Effort = eff
		if nextTurnIdx >= 0 {
			sess.Turns[nextTurnIdx].Backend = b
			sess.Turns[nextTurnIdx].Model = mod
			sess.Turns[nextTurnIdx].Effort = eff
		}
	}
	sess.UpdatedAt = now
	if err := m.saveSessionsLocked(st); err != nil {
		return WorkSession{}, err
	}
	out := st.Sessions[idx]
	return out, nil
}

// ReorderQueuedWorkSessions reorders top-level queued sessions in the Work Queue.
func (m *Manager) ReorderQueuedWorkSessions(req ReorderWorkSessionsRequest) (WorkSessionsState, error) {
	sessionID := strings.TrimSpace(req.SessionID)
	beforeID := strings.TrimSpace(req.BeforeSessionID)
	if sessionID == "" {
		return WorkSessionsState{}, fmt.Errorf("sessionId is required")
	}

	m.mu.Lock()
	defer m.mu.Unlock()
	st, err := m.loadSessionsLocked()
	if err != nil {
		return WorkSessionsState{}, err
	}

	var queuedIdxs []int
	for i := range st.Sessions {
		if st.Sessions[i].Status == "queued" {
			queuedIdxs = append(queuedIdxs, i)
		}
	}
	sort.SliceStable(queuedIdxs, func(i, j int) bool {
		return compareQueuedSessionOrder(st.Sessions[queuedIdxs[i]], st.Sessions[queuedIdxs[j]])
	})

	movePos := -1
	for pos, idx := range queuedIdxs {
		if st.Sessions[idx].ID == sessionID {
			movePos = pos
			break
		}
	}
	if movePos < 0 {
		if findSessionIndex(st.Sessions, sessionID) >= 0 {
			return WorkSessionsState{}, ErrSessionNotQueued
		}
		return WorkSessionsState{}, ErrSessionNotFound
	}
	if beforeID != "" && beforeID != sessionID {
		foundBefore := false
		for _, idx := range queuedIdxs {
			if st.Sessions[idx].ID == beforeID {
				foundBefore = true
				break
			}
		}
		if !foundBefore {
			return WorkSessionsState{}, ErrSessionNotQueued
		}
	}

	movingIdx := queuedIdxs[movePos]
	without := append(append([]int(nil), queuedIdxs[:movePos]...), queuedIdxs[movePos+1:]...)
	insertAt := len(without)
	if beforeID != "" && beforeID != sessionID {
		for pos, idx := range without {
			if st.Sessions[idx].ID == beforeID {
				insertAt = pos
				break
			}
		}
	}
	reordered := make([]int, 0, len(queuedIdxs))
	reordered = append(reordered, without[:insertAt]...)
	reordered = append(reordered, movingIdx)
	reordered = append(reordered, without[insertAt:]...)

	now := time.Now().UTC().Format(time.RFC3339)
	for pos, idx := range reordered {
		st.Sessions[idx].QueueOrder = pos + 1
		st.Sessions[idx].UpdatedAt = now
	}
	if err := m.saveSessionsLocked(st); err != nil {
		return WorkSessionsState{}, err
	}
	st.Sessions = sortSessionsForList(st.Sessions)
	return st, nil
}

// CancelWorkSession cancels a running or queued WorkSession (and any queued follow-up turns on it).
func (m *Manager) CancelWorkSession(sessionID string) (WorkSession, error) {
	now := time.Now().UTC().Format(time.RFC3339)

	m.mu.Lock()
	st, err := m.loadSessionsLocked()
	if err != nil {
		m.mu.Unlock()
		return WorkSession{}, err
	}
	idx := findSessionIndex(st.Sessions, sessionID)
	if idx < 0 {
		m.mu.Unlock()
		return WorkSession{}, ErrSessionNotFound
	}
	sess := &st.Sessions[idx]
	if sess.Status == "queued" {
		sess.Status = "cancelled"
		sess.Stage = "cancelled"
		sess.QueueOrder = 0
		sess.QueuePosition = 0
		sess.UpdatedAt = now
		sess.CompletedAt = now
		sess.appendProgress("Cancelled from Work Queue")
		for i := range sess.Turns {
			if sess.Turns[i].Status == "queued" {
				sess.Turns[i].Status = "cancelled"
				sess.Turns[i].Stage = "cancelled"
				sess.Turns[i].Error = "cancelled by user"
				sess.Turns[i].CompletedAt = now
			}
		}
		if err := m.saveSessionsLocked(st); err != nil {
			m.mu.Unlock()
			return WorkSession{}, err
		}
		out := *sess
		m.mu.Unlock()
		m.emit("work_session_cancelled", sessionID)
		return out, nil
	}
	if sess.Status != "running" {
		m.mu.Unlock()
		return WorkSession{}, ErrSessionNotCancellable
	}

	// Cancel running turn and mark remaining queued turns cancelled so the session stops cleanly.
	var runningRunID string
	for i := range sess.Turns {
		switch sess.Turns[i].Status {
		case "running":
			runningRunID = sess.Turns[i].RunID
			sess.Turns[i].Stage = "cancelling"
			sess.Turns[i].appendProgress("Cancellation requested...")
		case "queued":
			sess.Turns[i].Status = "cancelled"
			sess.Turns[i].Stage = "cancelled"
			sess.Turns[i].Error = "cancelled by user"
			sess.Turns[i].CompletedAt = now
		}
	}
	sess.Stage = "cancelling"
	sess.UpdatedAt = now
	sess.appendProgress("Cancellation requested...")
	cancelFn := m.sessionCancels[sessionID]
	_ = m.saveSessionsLocked(st)
	out := *sess
	m.mu.Unlock()

	if cancelFn != nil {
		cancelFn()
	}
	if runningRunID != "" && m.detached != nil {
		m.detached.CancelRun(m.detached.RunDir(runningRunID))
	}
	m.emit("work_session_cancelling", sessionID)
	return out, nil
}

// SetWorkSessionSettled marks a non-running session as settled/archived (T3-Code style) or active again.
func (m *Manager) SetWorkSessionSettled(sessionID string, settled bool) (WorkSession, error) {
	now := time.Now().UTC().Format(time.RFC3339)
	m.mu.Lock()
	defer m.mu.Unlock()
	st, err := m.loadSessionsLocked()
	if err != nil {
		return WorkSession{}, err
	}
	idx := findSessionIndex(st.Sessions, sessionID)
	if idx < 0 {
		return WorkSession{}, ErrSessionNotFound
	}
	sess := &st.Sessions[idx]
	if settled && (sess.Status == "running" || sess.Status == "queued") {
		return WorkSession{}, ErrSessionRunning
	}
	sess.Settled = settled
	sess.UpdatedAt = now
	if err := m.saveSessionsLocked(st); err != nil {
		return WorkSession{}, err
	}
	return *sess, nil
}

// DeleteWorkSession removes a non-running WorkSession and optionally removes its isolated worktree & inbox registration.
func (m *Manager) DeleteWorkSession(sessionID string, removeWorktree bool) error {
	m.mu.Lock()
	st, err := m.loadSessionsLocked()
	if err != nil {
		m.mu.Unlock()
		return err
	}
	idx := findSessionIndex(st.Sessions, sessionID)
	if idx < 0 {
		m.mu.Unlock()
		return ErrSessionNotFound
	}
	sess := st.Sessions[idx]
	if sess.Status == "running" || m.activeSessions[sessionID] {
		m.mu.Unlock()
		return ErrSessionRunning
	}
	workdirKey := m.sessionWorkdirKey(sess)
	if removeWorktree && m.activeRepo[workdirKey] != "" {
		m.mu.Unlock()
		return ErrEditInProgress
	}
	st.Sessions = append(st.Sessions[:idx], st.Sessions[idx+1:]...)
	if err := m.saveSessionsLocked(st); err != nil {
		m.mu.Unlock()
		return err
	}
	m.mu.Unlock()

	if removeWorktree && sess.WorkspaceMode == WorkspaceModeWorktree && m.isManagedSessionWorktreePath(sess.WorktreePath) {
		m.removeDetachedWorktree(sess.RepoPath, sess.WorktreePath)
		if sess.ReviewID != "" {
			_ = m.reviews.Unregister(sess.ReviewID)
		}
	}
	m.emit("work_session_deleted", sessionID)
	return nil
}

// AddWorkSessionTurn appends a follow-up prompt to a WorkSession:
// queues it in FIFO order when the session is running/queued, or launches it immediately when idle.
func (m *Manager) AddWorkSessionTurn(ctx context.Context, sessionID string, req AddWorkSessionTurnRequest) (WorkSession, error) {
	if m.isShuttingDown() {
		return WorkSession{}, ErrDetached
	}
	prompt := strings.TrimSpace(req.Prompt)
	if prompt == "" {
		return WorkSession{}, ErrEmptySessionPrompt
	}

	now := time.Now().UTC().Format(time.RFC3339)
	turnID := newSessionTurnID()

	var (
		launchNow bool
		runCtx    context.Context
		cancel    context.CancelFunc
	)

	m.mu.Lock()
	if m.isShuttingDown() {
		m.mu.Unlock()
		return WorkSession{}, ErrDetached
	}
	st, err := m.loadSessionsLocked()
	if err != nil {
		m.mu.Unlock()
		return WorkSession{}, err
	}
	idx := findSessionIndex(st.Sessions, sessionID)
	if idx < 0 {
		m.mu.Unlock()
		return WorkSession{}, ErrSessionNotFound
	}
	sess := &st.Sessions[idx]

	fallbackBackend := sess.Backend
	if fallbackBackend == "" {
		fallbackBackend = m.defaultBackend
	}
	backend, err := NormalizeBackend(req.Backend, fallbackBackend)
	if err != nil {
		m.mu.Unlock()
		return WorkSession{}, err
	}
	fallbackModel, fallbackEffort := "", ""
	if backend == sess.Backend {
		fallbackModel = sess.Model
		fallbackEffort = sess.Effort
	}
	model, effort, err := m.resolveSessionModelAndEffort(
		backend,
		req.Model,
		req.Effort,
		fallbackModel,
		fallbackEffort,
		true,
	)
	if err != nil {
		m.mu.Unlock()
		return WorkSession{}, err
	}

	order := nextSessionTurnOrder(sess.Turns)
	turn := WorkSessionTurn{
		ID:        turnID,
		Prompt:    prompt,
		Backend:   backend,
		Model:     model,
		Effort:    effort,
		Status:    "queued",
		Stage:     "queued",
		Progress:  []string{"Queued — waiting for current turn to finish..."},
		TurnOrder: order,
		CreatedAt: now,
	}

	if sess.Status == "running" || sess.Status == "queued" {
		sess.Turns = append(sess.Turns, turn)
		sess.UpdatedAt = now
		if err := m.saveSessionsLocked(st); err != nil {
			m.mu.Unlock()
			return WorkSession{}, err
		}
		out := *sess
		m.mu.Unlock()
		m.emit("work_session_turn_queued", sessionID+":"+turnID)
		return out, nil
	}

	// Session is idle (completed/failed/cancelled): start this follow-up immediately if checkout is free.
	workdirKey := m.sessionWorkdirKey(*sess)
	canStartWorkdir := !m.isRepoBusyLocked(workdirKey)

	sess.Settled = false
	sess.Error = ""
	sess.Backend = backend
	sess.Model = model
	sess.Effort = effort
	sess.UpdatedAt = now

	if canStartWorkdir {
		launchNow = true
		runCtx, cancel = m.newSessionRunContext()
		startMsg := fmt.Sprintf("Starting follow-up with %s...", backend)
		turn.Status = "running"
		turn.Stage = "preparing"
		turn.Progress = []string{startMsg}
		sess.Turns = append(sess.Turns, turn)
		sess.Status = "running"
		sess.Stage = "preparing"
		sess.appendProgress(startMsg)
		m.activeSessions[sessionID] = true
		m.sessionCancels[sessionID] = cancel
		m.activeSessionWorkdir[workdirKey] = sessionID
		m.watcherWG.Add(1)
	} else {
		sess.Turns = append(sess.Turns, turn)
		sess.Status = "queued"
		sess.Stage = "queued"
		sess.QueueOrder = nextSessionQueueOrderLocked(st.Sessions)
		sess.appendProgress("Queued — waiting for checkout to become free...")
	}

	if err := m.saveSessionsLocked(st); err != nil {
		if launchNow {
			m.clearActiveSessionLocked(sessionID, workdirKey)
			m.watcherWG.Done()
			cancel()
		}
		m.mu.Unlock()
		return WorkSession{}, err
	}
	out := *sess
	m.mu.Unlock()

	if launchNow {
		m.emit("work_session_started", sessionID)
		go m.executeWorkSessionTurn(runCtx, cancel, sessionID, turnID, false)
	} else {
		m.emit("work_session_turn_queued", sessionID+":"+turnID)
	}
	return out, nil
}

// UpdateQueuedWorkSessionTurn edits a queued follow-up turn's prompt and/or backend before it runs.
func (m *Manager) UpdateQueuedWorkSessionTurn(sessionID, turnID string, req UpdateWorkSessionTurnRequest) (WorkSession, error) {
	now := time.Now().UTC().Format(time.RFC3339)
	m.mu.Lock()
	defer m.mu.Unlock()
	st, err := m.loadSessionsLocked()
	if err != nil {
		return WorkSession{}, err
	}
	sIdx := findSessionIndex(st.Sessions, sessionID)
	if sIdx < 0 {
		return WorkSession{}, ErrSessionNotFound
	}
	sess := &st.Sessions[sIdx]
	tIdx := findSessionTurnIndex(sess.Turns, turnID)
	if tIdx < 0 {
		return WorkSession{}, ErrSessionTurnNotFound
	}
	turn := &sess.Turns[tIdx]
	if turn.Status != "queued" {
		return WorkSession{}, ErrNotQueued
	}
	if req.Prompt != nil {
		trimmed := strings.TrimSpace(*req.Prompt)
		if trimmed == "" {
			return WorkSession{}, ErrEmptySessionPrompt
		}
		oldAuto := deriveSessionTitle("", turn.Prompt)
		turn.Prompt = trimmed
		if tIdx == 0 && sess.Title == oldAuto {
			sess.Title = deriveSessionTitle("", trimmed)
		}
	}
	if req.Backend != nil || req.Model != nil || req.Effort != nil {
		b, mod, eff, err := m.resolvePatchedModelAndEffort(
			turn.Backend,
			turn.Model,
			turn.Effort,
			req.Backend,
			req.Model,
			req.Effort,
		)
		if err != nil {
			return WorkSession{}, err
		}
		turn.Backend = b
		turn.Model = mod
		turn.Effort = eff
		if tIdx == 0 {
			sess.Backend = b
			sess.Model = mod
			sess.Effort = eff
		}
	}
	sess.UpdatedAt = now
	if err := m.saveSessionsLocked(st); err != nil {
		return WorkSession{}, err
	}
	return *sess, nil
}

// CancelWorkSessionTurn removes a queued turn (or cancels a running turn).
func (m *Manager) CancelWorkSessionTurn(sessionID, turnID string) (WorkSession, error) {
	now := time.Now().UTC().Format(time.RFC3339)
	m.mu.Lock()
	st, err := m.loadSessionsLocked()
	if err != nil {
		m.mu.Unlock()
		return WorkSession{}, err
	}
	sIdx := findSessionIndex(st.Sessions, sessionID)
	if sIdx < 0 {
		m.mu.Unlock()
		return WorkSession{}, ErrSessionNotFound
	}
	sess := &st.Sessions[sIdx]
	tIdx := findSessionTurnIndex(sess.Turns, turnID)
	if tIdx < 0 {
		m.mu.Unlock()
		return WorkSession{}, ErrSessionTurnNotFound
	}
	turn := &sess.Turns[tIdx]
	if turn.Status == "queued" {
		// Removing the only queued turn on a brand-new queued session cancels the session cleanly
		// while preserving Turn 1 in history for Retry Prompt.
		if sess.Status == "queued" && len(sess.Turns) == 1 {
			m.mu.Unlock()
			return m.CancelWorkSession(sessionID)
		}
		sess.Turns = append(sess.Turns[:tIdx], sess.Turns[tIdx+1:]...)
		if sess.Status == "queued" {
			if nextIdx := nextQueuedSessionTurnIndex(sess.Turns); nextIdx < 0 {
				// No queued turns remain on a re-queued session that already had prior turns:
				// restore its terminal status instead of stranding it in "queued".
				restoredStatus := "cancelled"
				restoredStage := "cancelled"
				for i := len(sess.Turns) - 1; i >= 0; i-- {
					switch sess.Turns[i].Status {
					case "succeeded":
						restoredStatus = "completed"
						restoredStage = "done"
					case "failed":
						restoredStatus = "failed"
						restoredStage = "failed"
					case "cancelled":
						restoredStatus = "cancelled"
						restoredStage = "cancelled"
					default:
						continue
					}
					break
				}
				sess.Status = restoredStatus
				sess.Stage = restoredStage
				sess.QueueOrder = 0
				sess.QueuePosition = 0
			} else {
				sess.Backend = sess.Turns[nextIdx].Backend
				sess.Model = sess.Turns[nextIdx].Model
				sess.Effort = sess.Turns[nextIdx].Effort
			}
		}
		sess.UpdatedAt = now
		if err := m.saveSessionsLocked(st); err != nil {
			m.mu.Unlock()
			return WorkSession{}, err
		}
		out := *sess
		m.mu.Unlock()
		return out, nil
	}
	if turn.Status != "running" {
		m.mu.Unlock()
		return WorkSession{}, ErrSessionNotCancellable
	}
	runID := turn.RunID
	turn.Stage = "cancelling"
	turn.appendProgress("Cancellation requested...")
	sess.Stage = "cancelling"
	sess.UpdatedAt = now
	cancelFn := m.sessionCancels[sessionID]
	_ = m.saveSessionsLocked(st)
	out := *sess
	m.mu.Unlock()

	if cancelFn != nil {
		cancelFn()
	}
	if runID != "" && m.detached != nil {
		m.detached.CancelRun(m.detached.RunDir(runID))
	}
	return out, nil
}

// ReorderWorkSessionTurns reorders queued follow-up turns within a single WorkSession.
func (m *Manager) ReorderWorkSessionTurns(sessionID string, req ReorderWorkSessionTurnsRequest) (WorkSession, error) {
	turnID := strings.TrimSpace(req.TurnID)
	beforeID := strings.TrimSpace(req.BeforeTurnID)
	if turnID == "" {
		return WorkSession{}, fmt.Errorf("turnId is required")
	}

	m.mu.Lock()
	defer m.mu.Unlock()
	st, err := m.loadSessionsLocked()
	if err != nil {
		return WorkSession{}, err
	}
	sIdx := findSessionIndex(st.Sessions, sessionID)
	if sIdx < 0 {
		return WorkSession{}, ErrSessionNotFound
	}
	sess := &st.Sessions[sIdx]

	var queuedIdxs []int
	maxFixedOrder := 0
	for i, t := range sess.Turns {
		if t.Status == "queued" {
			queuedIdxs = append(queuedIdxs, i)
		} else if ord := effectiveSessionTurnOrder(t, i); ord > maxFixedOrder {
			maxFixedOrder = ord
		}
	}
	sort.SliceStable(queuedIdxs, func(i, j int) bool {
		return compareQueuedSessionTurnOrder(sess.Turns[queuedIdxs[i]], queuedIdxs[i], sess.Turns[queuedIdxs[j]], queuedIdxs[j])
	})

	movePos := -1
	for pos, idx := range queuedIdxs {
		if sess.Turns[idx].ID == turnID {
			movePos = pos
			break
		}
	}
	if movePos < 0 {
		if findSessionTurnIndex(sess.Turns, turnID) >= 0 {
			return WorkSession{}, ErrNotQueued
		}
		return WorkSession{}, ErrSessionTurnNotFound
	}
	if beforeID != "" && beforeID != turnID {
		found := false
		for _, idx := range queuedIdxs {
			if sess.Turns[idx].ID == beforeID {
				found = true
				break
			}
		}
		if !found {
			return WorkSession{}, ErrNotQueued
		}
	}

	movingIdx := queuedIdxs[movePos]
	without := append(append([]int(nil), queuedIdxs[:movePos]...), queuedIdxs[movePos+1:]...)
	insertAt := len(without)
	if beforeID != "" && beforeID != turnID {
		for pos, idx := range without {
			if sess.Turns[idx].ID == beforeID {
				insertAt = pos
				break
			}
		}
	}
	reordered := make([]int, 0, len(queuedIdxs))
	reordered = append(reordered, without[:insertAt]...)
	reordered = append(reordered, movingIdx)
	reordered = append(reordered, without[insertAt:]...)

	for pos, idx := range reordered {
		sess.Turns[idx].TurnOrder = maxFixedOrder + pos + 1
	}
	sess.UpdatedAt = time.Now().UTC().Format(time.RFC3339)
	if err := m.saveSessionsLocked(st); err != nil {
		return WorkSession{}, err
	}
	return *sess, nil
}

func nextQueuedSessionTurnIndex(turns []WorkSessionTurn) int {
	bestIdx := -1
	for i := range turns {
		if turns[i].Status != "queued" {
			continue
		}
		if bestIdx < 0 || compareQueuedSessionTurnOrder(turns[i], i, turns[bestIdx], bestIdx) {
			bestIdx = i
		}
	}
	return bestIdx
}

func (m *Manager) newSessionRunContext() (context.Context, context.CancelFunc) {
	if m.detached != nil {
		return context.WithCancel(context.Background())
	}
	return context.WithTimeout(context.Background(), m.timeout)
}

func (m *Manager) scheduleSessions() {
	if m.isShuttingDown() {
		return
	}
	for {
		var (
			launchSessID string
			launchTurnID string
			runCtx       context.Context
			cancel       context.CancelFunc
		)

		m.mu.Lock()
		if m.isShuttingDown() || len(m.activeSessions) > 0 {
			m.mu.Unlock()
			return
		}
		st, err := m.loadSessionsLocked()
		if err != nil || st.QueuePaused {
			m.mu.Unlock()
			return
		}

		var queuedIdxs []int
		for i := range st.Sessions {
			if st.Sessions[i].Status == "queued" {
				queuedIdxs = append(queuedIdxs, i)
			}
		}
		if len(queuedIdxs) == 0 {
			m.mu.Unlock()
			return
		}
		sort.SliceStable(queuedIdxs, func(i, j int) bool {
			return compareQueuedSessionOrder(st.Sessions[queuedIdxs[i]], st.Sessions[queuedIdxs[j]])
		})

		pickedIdx := -1
		for _, idx := range queuedIdxs {
			s := st.Sessions[idx]
			if m.isRepoBusyLocked(m.sessionWorkdirKey(s)) {
				continue
			}
			if nextQueuedSessionTurnIndex(s.Turns) < 0 {
				continue
			}
			pickedIdx = idx
			break
		}
		if pickedIdx < 0 {
			m.mu.Unlock()
			return
		}

		sess := &st.Sessions[pickedIdx]
		tIdx := nextQueuedSessionTurnIndex(sess.Turns)
		workdirKey := m.sessionWorkdirKey(*sess)
		now := time.Now().UTC().Format(time.RFC3339)
		runCtx, cancel = m.newSessionRunContext()
		launchSessID = sess.ID
		launchTurnID = sess.Turns[tIdx].ID
		startMsg := fmt.Sprintf("Starting %s in %s...", sess.Turns[tIdx].Backend, sess.RepoDisplayName)

		sess.Status = "running"
		sess.Stage = "preparing"
		sess.Backend = sess.Turns[tIdx].Backend
		sess.Model = sess.Turns[tIdx].Model
		sess.Effort = sess.Turns[tIdx].Effort
		sess.QueueOrder = 0
		sess.QueuePosition = 0
		sess.UpdatedAt = now
		sess.appendProgress(startMsg)
		sess.Turns[tIdx].Status = "running"
		sess.Turns[tIdx].Stage = "preparing"
		sess.Turns[tIdx].appendProgress(startMsg)

		m.activeSessions[launchSessID] = true
		m.sessionCancels[launchSessID] = cancel
		m.activeSessionWorkdir[workdirKey] = launchSessID
		m.watcherWG.Add(1)

		if err := m.saveSessionsLocked(st); err != nil {
			m.clearActiveSessionLocked(launchSessID, workdirKey)
			m.watcherWG.Done()
			cancel()
			m.mu.Unlock()
			return
		}
		m.mu.Unlock()

		m.emit("work_session_started", launchSessID)
		go m.executeWorkSessionTurn(runCtx, cancel, launchSessID, launchTurnID, false)
		return
	}
}

func (m *Manager) executeWorkSessionTurn(
	ctx context.Context,
	cancel context.CancelFunc,
	sessionID string,
	turnID string,
	reattached bool,
) {
	defer m.watcherWG.Done()
	defer cancel()

	detachedShutdown := false
	detachedRunDir := ""
	nextTurnID := ""
	var (
		nextRunCtx context.Context
		nextCancel context.CancelFunc
	)

	// Load current session snapshot.
	m.mu.Lock()
	st, err := m.loadSessionsLocked()
	if err != nil {
		m.clearActiveSessionLocked(sessionID, "")
		m.mu.Unlock()
		return
	}
	sIdx := findSessionIndex(st.Sessions, sessionID)
	if sIdx < 0 {
		m.clearActiveSessionLocked(sessionID, "")
		m.mu.Unlock()
		return
	}
	sessSnap := st.Sessions[sIdx]
	workdirKey := m.sessionWorkdirKey(sessSnap)
	tIdx := findSessionTurnIndex(sessSnap.Turns, turnID)
	if tIdx < 0 {
		m.clearActiveSessionLocked(sessionID, workdirKey)
		m.mu.Unlock()
		return
	}
	turnSnap := sessSnap.Turns[tIdx]
	m.mu.Unlock()

	defer func() {
		if detachedShutdown {
			m.mu.Lock()
			m.clearActiveSessionLocked(sessionID, workdirKey)
			m.mu.Unlock()
			return
		}
		if detachedRunDir != "" {
			_ = os.RemoveAll(detachedRunDir)
		}
		if nextTurnID != "" && nextRunCtx != nil && nextCancel != nil {
			go m.executeWorkSessionTurn(nextRunCtx, nextCancel, sessionID, nextTurnID, false)
			return
		}
		m.scheduleRepo(workdirKey)
		m.scheduleSessions()
	}()

	updateProgress := func(stage, msg string) {
		now := time.Now().UTC().Format(time.RFC3339)
		m.mu.Lock()
		st, err := m.loadSessionsLocked()
		if err == nil {
			if si := findSessionIndex(st.Sessions, sessionID); si >= 0 {
				s := &st.Sessions[si]
				if stage != "" {
					s.Stage = stage
				}
				s.appendProgress(msg)
				s.UpdatedAt = now
				if ti := findSessionTurnIndex(s.Turns, turnID); ti >= 0 {
					if stage != "" {
						s.Turns[ti].Stage = stage
					}
					s.Turns[ti].appendProgress(msg)
				}
				_ = m.saveSessionsLocked(st)
			}
		}
		m.mu.Unlock()
	}

	failTurn := func(errMsg string, cancelled bool) {
		now := time.Now().UTC().Format(time.RFC3339)
		m.mu.Lock()
		st, err := m.loadSessionsLocked()
		if err == nil {
			if si := findSessionIndex(st.Sessions, sessionID); si >= 0 {
				s := &st.Sessions[si]
				ti := findSessionTurnIndex(s.Turns, turnID)
				if cancelled {
					if ti >= 0 {
						s.Turns[ti].Status = "cancelled"
						s.Turns[ti].Stage = "cancelled"
						s.Turns[ti].Error = errMsg
						s.Turns[ti].CompletedAt = now
						s.Turns[ti].appendProgress("Cancelled")
					}
					// If another queued turn remains (single-turn cancel), promote it now!
					if nti := nextQueuedSessionTurnIndex(s.Turns); nti >= 0 && !m.isShuttingDown() {
						candCtx, candCancel := m.newSessionRunContext()
						candTurnID := s.Turns[nti].ID
						startMsg := fmt.Sprintf("Starting queued turn with %s...", s.Turns[nti].Backend)
						s.Status = "running"
						s.Stage = "preparing"
						s.Backend = s.Turns[nti].Backend
						s.Model = s.Turns[nti].Model
						s.Effort = s.Turns[nti].Effort
						s.UpdatedAt = now
						s.appendProgress(startMsg)
						s.Turns[nti].Status = "running"
						s.Turns[nti].Stage = "preparing"
						s.Turns[nti].appendProgress(startMsg)
						if saveErr := m.saveSessionsLocked(st); saveErr == nil {
							nextRunCtx, nextCancel = candCtx, candCancel
							nextTurnID = candTurnID
							m.sessionCancels[sessionID] = nextCancel
							m.watcherWG.Add(1)
							m.mu.Unlock()
							return
						}
						candCancel()
					}
					s.Status = "cancelled"
					s.Stage = "cancelled"
					s.Error = errMsg
					s.UpdatedAt = now
					s.CompletedAt = now
					s.appendProgress("Cancelled")
				} else {
					if ti >= 0 {
						s.Turns[ti].Status = "failed"
						s.Turns[ti].Stage = "failed"
						s.Turns[ti].Error = errMsg
						s.Turns[ti].CompletedAt = now
						s.Turns[ti].appendProgress("Failed: " + truncateText(errMsg, 180))
					}
					s.Status = "failed"
					s.Stage = "failed"
					s.Error = errMsg
					s.UpdatedAt = now
					s.CompletedAt = now
					s.appendProgress("Failed: " + truncateText(errMsg, 180))
				}
				_ = m.saveSessionsLocked(st)
			}
		}
		m.clearActiveSessionLocked(sessionID, workdirKey)
		m.mu.Unlock()
		if cancelled {
			m.emit("work_session_cancelled", sessionID)
		} else {
			m.emit("work_session_failed", sessionID)
		}
	}

	if m.isShuttingDown() {
		detachedShutdown = true
		return
	}
	if ctx.Err() != nil {
		failTurn("cancelled by user", true)
		return
	}

	// Step 1: Ensure isolated worktree / local checkout and branch exist.
	workdir := sessSnap.WorktreePath
	branch := sessSnap.Branch
	baseSHA := sessSnap.BaseSHA
	reviewID := sessSnap.ReviewID

	if !reattached || workdir == "" || !fileExists(workdir) {
		updateProgress("worktree", fmt.Sprintf("Preparing %s workspace from %s...", sessSnap.WorkspaceMode, sessSnap.BaseRef))
		ws, wsErr := m.ensureSessionWorkspace(ctx, sessSnap)
		if wsErr != nil {
			failTurn(wsErr.Error(), errors.Is(wsErr, context.Canceled) || ctx.Err() == context.Canceled)
			return
		}
		workdir = ws.workdir
		branch = ws.branch
		baseSHA = ws.baseSHA
		reviewID = ws.reviewID

		m.mu.Lock()
		if st, err := m.loadSessionsLocked(); err == nil {
			if si := findSessionIndex(st.Sessions, sessionID); si >= 0 {
				st.Sessions[si].WorktreePath = workdir
				st.Sessions[si].Branch = branch
				st.Sessions[si].BaseSHA = baseSHA
				st.Sessions[si].ReviewID = reviewID
				st.Sessions[si].UpdatedAt = time.Now().UTC().Format(time.RFC3339)
				sessSnap = st.Sessions[si]
				_ = m.saveSessionsLocked(st)
			}
		}
		m.mu.Unlock()
	}

	if m.isShuttingDown() {
		detachedShutdown = true
		return
	}
	if ctx.Err() != nil {
		failTurn("cancelled by user", true)
		return
	}

	// Step 2: Execute agent CLI (via detached worker when available so runs survive revued restarts).
	promptText := buildWorkSessionPrompt(sessSnap, turnSnap)
	var (
		runRes RunResult
		runErr error
	)

	if m.detached != nil {
		runID := turnSnap.RunID
		var runDir string
		if reattached && runID != "" {
			runDir = m.detached.RunDir(runID)
			detachedRunDir = runDir
			if err := m.detached.EnsureWorkerRunning(ctx, m.shutdownCh, runDir); err != nil {
				if errors.Is(err, ErrDetached) {
					detachedShutdown = true
					return
				}
				failTurn(err.Error(), errors.Is(err, context.Canceled) || ctx.Err() == context.Canceled)
				return
			}
		} else {
			updateProgress("running", fmt.Sprintf("Launching %s on branch %s...", turnSnap.Backend, branch))
			spec, dir, prepErr := m.detached.PrepareRun("session", RunRequest{
				Backend:  turnSnap.Backend,
				Model:    turnSnap.Model,
				Effort:   turnSnap.Effort,
				Workdir:  workdir,
				Prompt:   promptText,
				ReadOnly: false,
			}, m.timeout)
			if prepErr != nil {
				failTurn(prepErr.Error(), false)
				return
			}
			runID = spec.RunID
			runDir = dir
			detachedRunDir = dir

			m.mu.Lock()
			if st, err := m.loadSessionsLocked(); err == nil {
				if si := findSessionIndex(st.Sessions, sessionID); si >= 0 {
					if ti := findSessionTurnIndex(st.Sessions[si].Turns, turnID); ti >= 0 {
						st.Sessions[si].Turns[ti].RunID = runID
						st.Sessions[si].Turns[ti].Stage = "running"
					}
					st.Sessions[si].Stage = "running"
					st.Sessions[si].UpdatedAt = time.Now().UTC().Format(time.RFC3339)
					_ = m.saveSessionsLocked(st)
				}
			}
			m.mu.Unlock()

			if m.isShuttingDown() {
				detachedShutdown = true
				return
			}
			if ctx.Err() != nil {
				failTurn("cancelled by user", true)
				return
			}
			if launchErr := m.detached.LaunchWorker(runDir, spec); launchErr != nil {
				failTurn(launchErr.Error(), false)
				return
			}
		}

		runRes, runErr = m.detached.AttachRun(ctx, m.shutdownCh, runDir, func(line string) {
			updateProgress("running", line)
		}, reattached)
		if errors.Is(runErr, ErrDetached) {
			detachedShutdown = true
			return
		}
	} else {
		updateProgress("running", fmt.Sprintf("Running %s on branch %s...", turnSnap.Backend, branch))
		runRes, runErr = m.runner.Run(ctx, RunRequest{
			Backend:  turnSnap.Backend,
			Model:    turnSnap.Model,
			Effort:   turnSnap.Effort,
			Workdir:  workdir,
			Prompt:   promptText,
			ReadOnly: false,
			OnProgress: func(line string) {
				updateProgress("running", line)
			},
		})
	}

	if runErr != nil {
		cancelled := errors.Is(runErr, context.Canceled) || ctx.Err() == context.Canceled
		errMsg := runErr.Error()
		if cancelled {
			errMsg = "cancelled by user"
		}
		failTurn(errMsg, cancelled)
		return
	}
	if ctx.Err() != nil {
		failTurn("cancelled by user", true)
		return
	}

	// Step 3: Post-turn git finalization (critical section so revued shutdown waits for commit + inbox refresh).
	m.criticalWG.Add(1)
	defer m.criticalWG.Done()

	finCtx, finCancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer finCancel()

	updateProgress("committing", "Checking commits and refreshing review...")
	gitSnap, gitErr := m.finalizeSessionGitState(finCtx, sessSnap, turnSnap, workdir, branch, baseSHA)
	if gitErr != nil {
		failTurn(gitErr.Error(), false)
		return
	}

	now := time.Now().UTC().Format(time.RFC3339)
	respText := strings.TrimSpace(runRes.Response)
	if respText == "" {
		respText = strings.TrimSpace(runRes.Summary)
	}
	summaryText := strings.TrimSpace(runRes.Summary)
	if summaryText == "" {
		summaryText = truncateText(respText, 300)
	}

	if gitSnap.branch != "" {
		branch = gitSnap.branch
	}
	doneMsg := fmt.Sprintf("Turn complete (%d commit%s on %s)", gitSnap.commitCount, pluralS(gitSnap.commitCount), branch)
	if gitSnap.autoCommitted {
		doneMsg = fmt.Sprintf("Auto-committed changes (%d commit%s on %s)", gitSnap.commitCount, pluralS(gitSnap.commitCount), branch)
	}

	m.mu.Lock()
	if st, err := m.loadSessionsLocked(); err == nil {
		if si := findSessionIndex(st.Sessions, sessionID); si >= 0 {
			s := &st.Sessions[si]
			if ti := findSessionTurnIndex(s.Turns, turnID); ti >= 0 {
				s.Turns[ti].Status = "succeeded"
				s.Turns[ti].Stage = "done"
				s.Turns[ti].Response = respText
				s.Turns[ti].Summary = summaryText
				s.Turns[ti].HeadSHA = gitSnap.headSHA
				s.Turns[ti].ShortHead = shortSHA(gitSnap.headSHA)
				s.Turns[ti].CommitCount = gitSnap.commitCount
				s.Turns[ti].DiffStat = gitSnap.diffStat
				s.Turns[ti].CompletedAt = now
				s.Turns[ti].appendProgress(doneMsg)
			}
			s.Branch = branch
			s.HeadSHA = gitSnap.headSHA
			s.ShortHead = shortSHA(gitSnap.headSHA)
			s.CommitCount = gitSnap.commitCount
			s.DiffStat = gitSnap.diffStat
			if gitSnap.reviewID != "" {
				s.ReviewID = gitSnap.reviewID
			}
			s.Error = ""
			s.UpdatedAt = now
			s.appendProgress(doneMsg)

			// Check if this session has a queued follow-up turn to run next.
			if nti := nextQueuedSessionTurnIndex(s.Turns); nti >= 0 && !m.isShuttingDown() {
				candCtx, candCancel := m.newSessionRunContext()
				candTurnID := s.Turns[nti].ID
				startMsg := fmt.Sprintf("Starting queued follow-up with %s...", s.Turns[nti].Backend)
				s.Status = "running"
				s.Stage = "preparing"
				s.Backend = s.Turns[nti].Backend
				s.Model = s.Turns[nti].Model
				s.Effort = s.Turns[nti].Effort
				s.appendProgress(startMsg)
				s.Turns[nti].Status = "running"
				s.Turns[nti].Stage = "preparing"
				s.Turns[nti].appendProgress(startMsg)
				if saveErr := m.saveSessionsLocked(st); saveErr == nil {
					nextRunCtx, nextCancel = candCtx, candCancel
					nextTurnID = candTurnID
					m.sessionCancels[sessionID] = nextCancel
					m.watcherWG.Add(1)
					m.mu.Unlock()
					m.emit("work_session_turn_succeeded", sessionID+":"+turnID)
					return
				}
				candCancel()
			}

			s.Status = "completed"
			s.Stage = "done"
			s.CompletedAt = now
			_ = m.saveSessionsLocked(st)
		}
	}
	m.clearActiveSessionLocked(sessionID, workdirKey)
	m.mu.Unlock()
	m.emit("work_session_completed", sessionID)
}

func (m *Manager) clearActiveSessionLocked(sessionID, workdirKey string) {
	delete(m.activeSessions, sessionID)
	delete(m.sessionCancels, sessionID)
	if workdirKey != "" {
		cleanKey := filepath.Clean(workdirKey)
		if m.activeSessionWorkdir[cleanKey] == sessionID {
			delete(m.activeSessionWorkdir, cleanKey)
		}
	} else {
		for k, v := range m.activeSessionWorkdir {
			if v == sessionID {
				delete(m.activeSessionWorkdir, k)
			}
		}
	}
}

type preparedSessionWorkspace struct {
	workdir  string
	branch   string
	baseSHA  string
	reviewID string
}

func (m *Manager) ensureSessionWorkspace(ctx context.Context, sess WorkSession) (preparedSessionWorkspace, error) {
	repoKey := filepath.Clean(sess.RepoPath)
	rmu := m.repoMutex(repoKey)
	rmu.Lock()
	defer rmu.Unlock()

	if sess.WorkspaceMode == WorkspaceModeLocal {
		branch, err := gitRun(ctx, repoKey, nil, "rev-parse", "--abbrev-ref", "HEAD")
		if err != nil {
			return preparedSessionWorkspace{}, fmt.Errorf("detect branch: %w", err)
		}
		branch = strings.TrimSpace(branch)
		// Preserve the initial anchor BaseSHA across follow-up turns so earlier commits remain in the diff range.
		baseSHA := strings.TrimSpace(sess.BaseSHA)
		if baseSHA == "" {
			baseRef := sess.BaseRef
			if baseRef == "" {
				baseRef = branch
			}
			resolved, err := gitRun(ctx, repoKey, nil, "rev-parse", "--verify", baseRef+"^{commit}")
			if err != nil {
				resolved, err = gitRun(ctx, repoKey, nil, "rev-parse", "--verify", "HEAD^{commit}")
				if err != nil {
					return preparedSessionWorkspace{}, fmt.Errorf("resolve base commit: %w", err)
				}
			}
			baseSHA = strings.TrimSpace(resolved)
		}
		reviewID := sess.ReviewID
		if reg, rErr := m.reviews.RegisterNamed(ctx, repoKey, sess.RepoName, branch, baseSHA, ""); rErr == nil {
			reviewID = reg.ID
		}
		return preparedSessionWorkspace{
			workdir:  repoKey,
			branch:   branch,
			baseSHA:  baseSHA,
			reviewID: reviewID,
		}, nil
	}

	// Isolated worktree mode.
	// Preserve the original branch point BaseSHA across follow-up turns even if BaseRef moves later.
	baseSHA := strings.TrimSpace(sess.BaseSHA)
	if baseSHA == "" {
		baseRef := strings.TrimSpace(sess.BaseRef)
		if baseRef == "" {
			baseRef = "HEAD"
		}
		resolved, err := gitRun(ctx, repoKey, nil, "rev-parse", "--verify", baseRef+"^{commit}")
		if err != nil {
			return preparedSessionWorkspace{}, fmt.Errorf("resolve baseRef %q: %w", baseRef, err)
		}
		baseSHA = strings.TrimSpace(resolved)
	}

	wtDir := sess.WorktreePath
	if wtDir == "" {
		wtDir = filepath.Join(m.stateDir, "session-worktrees", sess.ID)
	}
	branch := strings.TrimSpace(sess.Branch)
	if fileExists(filepath.Join(wtDir, ".git")) {
		if b, bErr := gitRun(ctx, wtDir, nil, "rev-parse", "--abbrev-ref", "HEAD"); bErr == nil && strings.TrimSpace(b) != "" {
			branch = strings.TrimSpace(b)
		}
		reviewID := sess.ReviewID
		if reg, rErr := m.reviews.RegisterNamed(ctx, wtDir, sess.RepoName, branch, baseSHA, ""); rErr == nil {
			reviewID = reg.ID
		}
		return preparedSessionWorkspace{
			workdir:  wtDir,
			branch:   branch,
			baseSHA:  baseSHA,
			reviewID: reviewID,
		}, nil
	}

	if err := os.MkdirAll(filepath.Dir(wtDir), 0700); err != nil {
		return preparedSessionWorkspace{}, fmt.Errorf("create session-worktrees dir: %w", err)
	}

	if branch == "" {
		datePrefix := time.Now().Format("20060102")
		branch = fmt.Sprintf("revue/%s-%s", datePrefix, sanitizeBranchSlug(sess.Title))
	}
	branch = ensureUniqueBranchName(ctx, repoKey, branch, sess.ID)

	if _, err := gitRun(ctx, repoKey, nil, "worktree", "add", "-b", branch, wtDir, baseSHA); err != nil {
		// Clean up any partial worktree directory if creation failed or was cancelled mid-flight.
		if sess.WorktreePath == "" && m.isManagedSessionWorktreePath(wtDir) {
			m.removeDetachedWorktree(repoKey, wtDir)
		}
		return preparedSessionWorkspace{}, fmt.Errorf("create git worktree for %s: %w", branch, err)
	}
	if ctx.Err() != nil {
		if sess.WorktreePath == "" && m.isManagedSessionWorktreePath(wtDir) {
			m.removeDetachedWorktree(repoKey, wtDir)
		}
		return preparedSessionWorkspace{}, ctx.Err()
	}

	reviewID := sess.ReviewID
	if reg, rErr := m.reviews.RegisterNamed(ctx, wtDir, sess.RepoName, branch, baseSHA, ""); rErr == nil {
		reviewID = reg.ID
	}
	return preparedSessionWorkspace{
		workdir:  wtDir,
		branch:   branch,
		baseSHA:  baseSHA,
		reviewID: reviewID,
	}, nil
}

func ensureUniqueBranchName(ctx context.Context, repoPath, desired, sessID string) string {
	candidate := desired
	for attempt := 0; attempt < 16; attempt++ {
		if _, err := gitRun(ctx, repoPath, nil, "show-ref", "--verify", "--quiet", "refs/heads/"+candidate); err != nil {
			return candidate
		}
		candidate = fmt.Sprintf("%s-%d", desired, attempt+2)
	}
	suffix := sessID
	if len(suffix) > 6 {
		suffix = suffix[len(suffix)-6:]
	}
	return fmt.Sprintf("%s-%s", desired, suffix)
}

type sessionGitSnapshot struct {
	branch        string
	headSHA       string
	commitCount   int
	diffStat      string
	reviewID      string
	autoCommitted bool
}

func (m *Manager) finalizeSessionGitState(
	ctx context.Context,
	sess WorkSession,
	turn WorkSessionTurn,
	workdir string,
	branch string,
	baseSHA string,
) (sessionGitSnapshot, error) {
	snap := sessionGitSnapshot{branch: branch}

	// Auto-commit leftover working tree changes if the agent edited files without committing them.
	if statusOut, err := gitRun(ctx, workdir, nil, "status", "--porcelain"); err == nil && strings.TrimSpace(statusOut) != "" {
		if _, addErr := gitRun(ctx, workdir, nil, "add", "-A"); addErr != nil {
			return snap, fmt.Errorf("stage session changes: %w", addErr)
		}
		if staged, _ := gitRun(ctx, workdir, nil, "diff", "--cached", "--name-only"); strings.TrimSpace(staged) != "" {
			cName, cEmail := resolveCommitterIdentity(ctx, workdir, commitMeta{})
			env := []string{
				"GIT_AUTHOR_NAME=" + cName,
				"GIT_AUTHOR_EMAIL=" + cEmail,
				"GIT_COMMITTER_NAME=" + cName,
				"GIT_COMMITTER_EMAIL=" + cEmail,
			}
			msg := deriveSessionTitle(sess.Title, turn.Prompt)
			if _, cErr := gitRun(ctx, workdir, env, "-c", "commit.gpgsign=false", "commit", "-m", msg); cErr != nil {
				return snap, fmt.Errorf("auto-commit session changes: %w", cErr)
			}
			snap.autoCommitted = true
		}
	}

	if curBranch, err := gitRun(ctx, workdir, nil, "rev-parse", "--abbrev-ref", "HEAD"); err == nil {
		curBranch = strings.TrimSpace(curBranch)
		if curBranch != "" && curBranch != "HEAD" {
			snap.branch = curBranch
		}
	}

	headOut, err := gitRun(ctx, workdir, nil, "rev-parse", "--verify", "HEAD^{commit}")
	if err != nil {
		return snap, fmt.Errorf("read session HEAD: %w", err)
	}
	snap.headSHA = strings.TrimSpace(headOut)

	if baseSHA != "" {
		if cntOut, err := gitRun(ctx, workdir, nil, "rev-list", "--count", baseSHA+".."+snap.headSHA); err == nil {
			_, _ = fmt.Sscanf(strings.TrimSpace(cntOut), "%d", &snap.commitCount)
		}
		if statOut, err := gitRun(ctx, workdir, nil, "diff", "--stat", baseSHA+".."+snap.headSHA); err == nil {
			snap.diffStat = compactDiffStatLine(statOut)
			if strings.TrimSpace(statOut) == "" {
				snap.diffStat = ""
			}
		}
	}

	if reg, rErr := m.reviews.RegisterNamed(ctx, workdir, sess.RepoName, snap.branch, baseSHA, ""); rErr == nil {
		snap.reviewID = reg.ID
	}
	return snap, nil
}

func buildWorkSessionPrompt(sess WorkSession, turn WorkSessionTurn) string {
	var b strings.Builder
	b.WriteString("You are working on a coding task started from Revue's Work Queue.\n")
	fmt.Fprintf(&b, "Repository: %s\n", sess.RepoDisplayName)
	fmt.Fprintf(&b, "Branch: %s (branched from %s)\n", sess.Branch, sess.BaseRef)
	if sess.WorkspaceMode == WorkspaceModeWorktree {
		b.WriteString("Workspace: isolated git worktree dedicated to this feature branch.\n")
	}
	b.WriteString("\nInstructions:\n")
	b.WriteString("- Implement the user's request cleanly and thoroughly in this repository.\n")
	b.WriteString("- Run focused tests/builds when quick and appropriate to verify your changes.\n")
	b.WriteString("- Commit your completed changes cleanly to the current git branch with clear, descriptive commit message(s) so the user can review them in Revue.\n")
	b.WriteString("- Do NOT push to any remote unless explicitly instructed.\n")
	b.WriteString("- Conclude with a concise summary of what you built, which tests you ran, and any open questions.\n")

	type priorTurn struct {
		turn WorkSessionTurn
		idx  int
	}
	var priors []priorTurn
	for i, pt := range sess.Turns {
		if pt.ID == turn.ID || pt.Status != "succeeded" {
			continue
		}
		priors = append(priors, priorTurn{turn: pt, idx: i})
	}
	sort.SliceStable(priors, func(i, j int) bool {
		ci, cj := priors[i].turn.CompletedAt, priors[j].turn.CompletedAt
		if ci != "" && cj != "" && ci != cj {
			return ci < cj
		}
		return compareQueuedSessionTurnOrder(priors[i].turn, priors[i].idx, priors[j].turn, priors[j].idx)
	})
	if len(priors) > 0 {
		b.WriteString("\nPrior conversation turns in this session:\n")
		for i, p := range priors {
			pt := p.turn
			fmt.Fprintf(&b, "\n[Turn %d User]: %s\n", i+1, truncateText(pt.Prompt, 1200))
			if pt.Summary != "" {
				fmt.Fprintf(&b, "[Turn %d Assistant Summary]: %s\n", i+1, truncateText(pt.Summary, 1200))
			} else if pt.Response != "" {
				fmt.Fprintf(&b, "[Turn %d Assistant]: %s\n", i+1, truncateText(pt.Response, 1200))
			}
		}
	}

	b.WriteString("\nCurrent Request:\n")
	b.WriteString(turn.Prompt)
	b.WriteString("\n")
	return b.String()
}

func (m *Manager) reattachRunningSessions() ([]pendingSessionAttach, map[string]bool) {
	m.mu.Lock()
	defer m.mu.Unlock()

	reposToSchedule := make(map[string]bool)
	st, err := m.loadSessionsLocked()
	if err != nil {
		return nil, reposToSchedule
	}
	now := time.Now().UTC().Format(time.RFC3339)
	changed := false
	var toAttach []pendingSessionAttach

	for i := range st.Sessions {
		s := &st.Sessions[i]
		if s.Status != "running" {
			continue
		}
		var runningTurn *WorkSessionTurn
		for j := range s.Turns {
			if s.Turns[j].Status == "running" {
				runningTurn = &s.Turns[j]
				break
			}
		}
		workdirKey := m.sessionWorkdirKey(*s)
		if runningTurn != nil && runningTurn.RunID != "" && m.detached != nil &&
			fileExists(filepath.Join(m.detached.RunDir(runningTurn.RunID), "spec.json")) &&
			s.WorktreePath != "" && fileExists(s.WorktreePath) {
			m.activeSessions[s.ID] = true
			m.activeSessionWorkdir[workdirKey] = s.ID
			toAttach = append(toAttach, pendingSessionAttach{sessionID: s.ID, turnID: runningTurn.ID})
			continue
		}

		// Interrupted during preparation before worker spawned: re-queue cleanly so it restarts on boot.
		if runningTurn != nil && runningTurn.RunID == "" && (runningTurn.Stage == "preparing" || runningTurn.Stage == "worktree") {
			runningTurn.Status = "queued"
			runningTurn.Stage = "queued"
			runningTurn.appendProgress("Re-queued after revued restart")
			s.Status = "queued"
			s.Stage = "queued"
			s.QueueOrder = 1
			s.UpdatedAt = now
			s.appendProgress("Re-queued after revued restart")
			changed = true
			reposToSchedule[workdirKey] = true
			continue
		}

		if runningTurn != nil {
			if runningTurn.RunID != "" && m.detached != nil {
				_ = os.RemoveAll(m.detached.RunDir(runningTurn.RunID))
			}
			runningTurn.Status = "failed"
			runningTurn.Stage = "failed"
			runningTurn.Error = "agent session stopped before completion"
			runningTurn.CompletedAt = now
		}
		s.Status = "failed"
		s.Stage = "failed"
		s.Error = "agent session stopped before completion"
		s.UpdatedAt = now
		s.CompletedAt = now
		changed = true
		reposToSchedule[workdirKey] = true
	}

	if changed {
		_ = m.saveSessionsLocked(st)
	}
	return toAttach, reposToSchedule
}

func (m *Manager) collectActiveSessionRunIDs(activeRuns map[string]bool) {
	b, err := os.ReadFile(m.sessionsFilePath())
	if err != nil {
		return
	}
	var st WorkSessionsState
	if json.Unmarshal(b, &st) != nil {
		return
	}
	for _, s := range st.Sessions {
		if s.Status == "running" || s.Status == "queued" {
			for _, t := range s.Turns {
				if (t.Status == "running" || t.Status == "queued") && t.RunID != "" {
					activeRuns[t.RunID] = true
				}
			}
		}
	}
}
