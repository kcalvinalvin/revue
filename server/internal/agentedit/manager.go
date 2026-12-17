package agentedit

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/kcalvinalvin/revue/server/internal/review"
)

var (
	ErrJobNotFound    = errors.New("agent edit job not found")
	ErrEditInProgress = errors.New("an agent edit is already running for this repository")
	ErrNotRevertible  = errors.New("edit job cannot be reverted")
	ErrNotCancellable = errors.New("edit job is not running")
)

// QuestionContextTurn captures one completed read-only Q&A exchange carried into a fix edit prompt.
type QuestionContextTurn struct {
	Question string `json:"question"`
	Answer   string `json:"answer"`
}

// PriorFixSummary captures a completed fix previously applied from the same Q&A thread.
type PriorFixSummary struct {
	JobID          string `json:"jobId"`
	TargetShortSHA string `json:"targetShortSha,omitempty"`
	NewShortSHA    string `json:"newShortSha,omitempty"`
	Instruction    string `json:"instruction,omitempty"`
	Summary        string `json:"summary,omitempty"`
	DiffStat       string `json:"diffStat,omitempty"`
	Status         string `json:"status,omitempty"`
}

// Job tracks the lifecycle and outcome of one in-app agent commit edit.
type Job struct {
	ID               string                `json:"id"`
	ReviewID         string                `json:"reviewId"`
	RepoPath         string                `json:"repoPath"`
	Branch           string                `json:"branch"`
	Backend          string                `json:"backend"`
	Model            string                `json:"model,omitempty"`
	TargetSHA           string                `json:"targetSha"`
	TargetShortSHA      string                `json:"targetShortSha"`
	TargetSubject       string                `json:"targetSubject"`
	TargetCommitKey     string                `json:"targetCommitKey,omitempty"`
	OldHeadSHA          string                `json:"oldHeadSha"`
	NewCommitSHA        string                `json:"newCommitSha,omitempty"`
	NewShortSHA         string                `json:"newShortSha,omitempty"`
	NewHeadSHA          string                `json:"newHeadSha,omitempty"`
	BackupRef           string                `json:"backupRef,omitempty"`
	RebasedCommits      int                   `json:"rebasedCommits,omitempty"`
	CommentIDs          []string              `json:"commentIds"`
	Comments            []review.LineComment  `json:"comments"`
	SourceQuestionID    string                `json:"sourceQuestionId,omitempty"`
	QuestionContext     []QuestionContextTurn `json:"questionContext,omitempty"`
	PriorFixes          []PriorFixSummary     `json:"priorFixes,omitempty"`
	Status              string                `json:"status"` // queued, running, succeeded, failed, cancelled, reverted
	Stage               string                `json:"stage,omitempty"`
	Progress            []string              `json:"progress,omitempty"`
	Summary             string                `json:"summary,omitempty"`
	DiffStat            string                `json:"diffStat,omitempty"`
	Error               string                `json:"error,omitempty"`
	Revertible          bool                  `json:"revertible"`
	RunID               string                `json:"runId,omitempty"`
	MsgFileName         string                `json:"msgFileName,omitempty"`
	QueueOrder          int                   `json:"queueOrder,omitempty"`
	QueuePosition       int                   `json:"queuePosition,omitempty"`
	ThreadOrder         int                   `json:"threadOrder,omitempty"`
	ExplicitInstruction bool                  `json:"explicitInstruction,omitempty"`
	CreatedAt           string                `json:"createdAt"`
	UpdatedAt           string                `json:"updatedAt"`
	CompletedAt         string                `json:"completedAt,omitempty"`
}

// ReviewAgentCounts reports how many edit jobs and read-only questions are currently active or queued for a review.
type ReviewAgentCounts struct {
	RunningEdits     int
	RunningQuestions int
	QueuedEdits      int
	QueuedQuestions  int
}

// StartEditRequest launches an agent edit on a target commit using either an inline comment,
// existing queued comment IDs, or both. When SourceQuestionID is set, completed turns from that
// read-only Q&A thread are carried into the edit prompt as diagnosis context.
type StartEditRequest struct {
	CommitSHA        string   `json:"commitSha"`
	ExpectedHeadSHA  string   `json:"expectedHeadSha,omitempty"`
	Backend          string   `json:"backend,omitempty"`
	Model            string   `json:"model,omitempty"`
	CommentIDs       []string `json:"commentIds,omitempty"`
	SourceQuestionID string   `json:"sourceQuestionId,omitempty"`

	// Optional inline comment created atomically with the job.
	FilePath    string `json:"filePath,omitempty"`
	Line        int    `json:"line,omitempty"`
	OldLine     int    `json:"oldLine,omitempty"`
	NewLine     int    `json:"newLine,omitempty"`
	Side        string `json:"side,omitempty"`
	LineText            string `json:"lineText,omitempty"`
	TokenText           string `json:"tokenText,omitempty"`
	Instruction         string `json:"instruction,omitempty"`
	ExplicitInstruction *bool  `json:"-"`
}

// EditCommitMessageRequest directly rewrites a commit's message without invoking an LLM.
type EditCommitMessageRequest struct {
	CommitSHA       string `json:"commitSha"`
	ExpectedHeadSHA string `json:"expectedHeadSha,omitempty"`
	Message         string `json:"message"`
}

// Config configures an agentedit Manager.
type Config struct {
	StateDir       string
	Reviews        *review.Manager
	Runner         Runner
	DetachedRunner *DetachedRunner
	Qwen           QwenConfig
	ModelCatalog   ModelCatalog
	DefaultBackend string
	DefaultModel   string
	DefaultEffort  string
	Timeout        time.Duration
	OnEvent        func(kind, message string)
}

// Manager coordinates isolated worktree agent edits, commit rewriting, job persistence, and reverts.
type Manager struct {
	stateDir       string
	reviews        *review.Manager
	runner         Runner
	detached       *DetachedRunner
	qwenRunner     *QwenRunner
	modelCatalog   ModelCatalog
	defaultBackend string
	defaultModel   string
	defaultEffort  string
	timeout        time.Duration
	onEvent        func(kind, message string)

	shutdownOnce sync.Once
	shutdownCh   chan struct{}
	watcherWG    sync.WaitGroup
	criticalWG   sync.WaitGroup

	mu                     sync.Mutex
	activeRepo             map[string]string             // repoPath -> running edit jobID
	activeEditReviews      map[string]string             // edit jobID -> reviewID
	queuedEditReviews      map[string]string             // queued edit jobID -> reviewID
	cancels                map[string]context.CancelFunc // edit jobID -> cancel func
	activeQuestions        map[string]bool               // questionID -> currently running
	activeQuestionReviews  map[string]string             // questionID -> reviewID
	queuedTurnReviews      map[string]string             // queued turnID -> reviewID
	questionCancels        map[string]context.CancelFunc // questionID -> cancel func
	activeSessions       map[string]bool               // sessionID -> currently running
	activeSessionWorkdir map[string]string             // cleaned checkout dir (local repo or session worktree) -> running sessionID
	sessionCancels       map[string]context.CancelFunc // sessionID -> cancel func
	repoOps                map[string]*sync.Mutex        // repoPath -> serialized git mutation lock
}

// NewManager creates an agent edit Manager and reattaches to any detached agent workers
// still running (or recently completed) across a revued restart.
func NewManager(cfg Config) (*Manager, error) {
	if cfg.Reviews == nil {
		return nil, fmt.Errorf("review manager is required")
	}
	stateDir := cfg.StateDir
	if stateDir == "" {
		stateDir = cfg.Reviews.StateDir
	}
	if err := os.MkdirAll(filepath.Join(stateDir, "edits"), 0700); err != nil {
		return nil, err
	}
	if err := os.MkdirAll(filepath.Join(stateDir, "questions"), 0700); err != nil {
		return nil, err
	}
	if err := os.MkdirAll(filepath.Join(stateDir, "agent-runs"), 0700); err != nil {
		return nil, err
	}
	if err := os.MkdirAll(filepath.Join(stateDir, "session-worktrees"), 0700); err != nil {
		return nil, err
	}
	defBackend, err := NormalizeBackend(cfg.DefaultBackend, "agy")
	if err != nil {
		return nil, err
	}
	defModel, err := ValidateModelName(cfg.DefaultModel)
	if err != nil {
		return nil, err
	}
	defEffort, err := NormalizeEffort(cfg.DefaultEffort)
	if err != nil {
		return nil, err
	}
	runner := cfg.Runner
	detached := cfg.DetachedRunner
	modelCatalog := cfg.ModelCatalog
	var liveCatalog *LiveModelCatalog
	if modelCatalog == nil && detached == nil && runner == nil {
		liveCatalog = NewLiveModelCatalog()
		modelCatalog = liveCatalog
	}
	if detached == nil && runner == nil {
		detached = newDetachedRunner(stateDir)
	}
	if runner == nil {
		runner = CLIRunner{}
	}
	var qwenRunner *QwenRunner
	if cfg.Qwen.Enabled() {
		qwenRunner = NewQwenRunner(cfg.Qwen)
	}
	timeout := cfg.Timeout
	if timeout <= 0 {
		timeout = 10 * time.Minute
	}

	m := &Manager{
		stateDir:              stateDir,
		reviews:               cfg.Reviews,
		runner:                runner,
		detached:              detached,
		qwenRunner:            qwenRunner,
		modelCatalog:          modelCatalog,
		defaultBackend:        defBackend,
		defaultModel:          defModel,
		defaultEffort:         defEffort,
		timeout:               timeout,
		onEvent:               cfg.OnEvent,
		shutdownCh:            make(chan struct{}),
		activeRepo:            make(map[string]string),
		activeEditReviews:     make(map[string]string),
		queuedEditReviews:     make(map[string]string),
		cancels:               make(map[string]context.CancelFunc),
		activeQuestions:        make(map[string]bool),
		activeQuestionReviews:  make(map[string]string),
		queuedTurnReviews:      make(map[string]string),
		questionCancels:        make(map[string]context.CancelFunc),
		activeSessions:       make(map[string]bool),
		activeSessionWorkdir: make(map[string]string),
		sessionCancels:       make(map[string]context.CancelFunc),
		repoOps:                make(map[string]*sync.Mutex),
	}
	editAttaches, reposToSched, qToSchedFromEdits := m.reattachRunningJobs()
	questionAttaches, reposFromQs, qToSched := m.reattachRunningQuestions()
	sessionAttaches, reposFromSessions := m.reattachRunningSessions()
	for r := range reposFromQs {
		reposToSched[r] = true
	}
	for r := range reposFromSessions {
		reposToSched[r] = true
	}
	for repoKey, qs := range qToSchedFromEdits {
		if qToSched[repoKey] == nil {
			qToSched[repoKey] = make(map[string]bool)
		}
		for qid := range qs {
			qToSched[repoKey][qid] = true
		}
	}
	m.pruneOrphanedRunDirs()
	for _, item := range editAttaches {
		cancelCtx, cancel := context.WithCancel(context.Background())
		m.mu.Lock()
		m.cancels[item.job.ID] = cancel
		m.watcherWG.Add(1)
		m.mu.Unlock()
		go m.executeJob(cancelCtx, cancel, item.reg, item.meta, item.job, true)
	}
	for _, item := range questionAttaches {
		cancelCtx, cancel := context.WithCancel(context.Background())
		m.mu.Lock()
		m.questionCancels[item.questionID] = cancel
		m.watcherWG.Add(1)
		m.mu.Unlock()
		go m.executeQuestionTurn(cancelCtx, cancel, item.reg, item.meta, item.questionID, item.turnID, true)
	}
	for _, item := range sessionAttaches {
		cancelCtx, cancel := context.WithCancel(context.Background())
		m.mu.Lock()
		m.sessionCancels[item.sessionID] = cancel
		m.watcherWG.Add(1)
		m.mu.Unlock()
		go m.executeWorkSessionTurn(cancelCtx, cancel, item.sessionID, item.turnID, true)
	}
	m.scheduleAllPending(reposToSched, qToSched)
	m.scheduleSessions()
	if liveCatalog != nil {
		liveCatalog.WarmAsync()
	}
	return m, nil
}

// Shutdown detaches from all running external agent workers WITHOUT cancelling or killing them,
// while waiting for brief in-flight git-apply critical sections and watcher detach to finish.
func (m *Manager) Shutdown(ctx context.Context) {
	m.mu.Lock()
	m.shutdownOnce.Do(func() {
		close(m.shutdownCh)
	})
	m.mu.Unlock()
	if closer, ok := m.modelCatalog.(interface{ Close() }); ok {
		closer.Close()
	}
	done := make(chan struct{})
	go func() {
		m.criticalWG.Wait()
		m.watcherWG.Wait()
		close(done)
	}()
	select {
	case <-done:
	case <-ctx.Done():
	}
}

func (m *Manager) isShuttingDown() bool {
	select {
	case <-m.shutdownCh:
		return true
	default:
		return false
	}
}

func (m *Manager) isRepoBusyLocked(repoKey string) bool {
	repoKey = filepath.Clean(repoKey)
	return m.activeRepo[repoKey] != "" || m.activeSessionWorkdir[repoKey] != ""
}

// IsCheckoutBusy reports whether an active agent edit job or work session is currently mutating repoPath.
func (m *Manager) IsCheckoutBusy(repoPath string) bool {
	if m == nil || strings.TrimSpace(repoPath) == "" {
		return false
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.isRepoBusyLocked(repoPath)
}

// AcquireCheckoutLock reserves repoPath exclusively (blocking concurrent agent edits,
// reverts, work sessions, and pushes on that checkout) until the returned release function is called.
func (m *Manager) AcquireCheckoutLock(repoPath, owner string) (func(), error) {
	if m == nil || strings.TrimSpace(repoPath) == "" {
		return func() {}, nil
	}
	repoKey := filepath.Clean(repoPath)
	token := "lock:" + strings.TrimSpace(owner)
	if token == "lock:" {
		token = fmt.Sprintf("lock:%d", time.Now().UnixNano())
	}

	m.mu.Lock()
	if busyID, busy := m.activeRepo[repoKey]; busy {
		m.mu.Unlock()
		return nil, fmt.Errorf("%w (%s)", ErrEditInProgress, busyID)
	}
	if sessID, busy := m.activeSessionWorkdir[repoKey]; busy {
		m.mu.Unlock()
		return nil, fmt.Errorf("%w (session %s)", ErrEditInProgress, sessID)
	}
	m.activeRepo[repoKey] = token
	m.mu.Unlock()

	var once sync.Once
	return func() {
		once.Do(func() {
			m.mu.Lock()
			if m.activeRepo[repoKey] == token {
				delete(m.activeRepo, repoKey)
			}
			m.mu.Unlock()
			m.scheduleRepo(repoKey)
			m.scheduleSessions()
		})
	}, nil
}

// ActiveCountsByReview returns a snapshot of currently running and queued edit jobs and questions per reviewID.
func (m *Manager) ActiveCountsByReview() map[string]ReviewAgentCounts {
	m.mu.Lock()
	defer m.mu.Unlock()
	out := make(map[string]ReviewAgentCounts)
	for _, revID := range m.activeEditReviews {
		if revID == "" {
			continue
		}
		c := out[revID]
		c.RunningEdits++
		out[revID] = c
	}
	for _, revID := range m.activeQuestionReviews {
		if revID == "" {
			continue
		}
		c := out[revID]
		c.RunningQuestions++
		out[revID] = c
	}
	for _, revID := range m.queuedEditReviews {
		if revID == "" {
			continue
		}
		c := out[revID]
		c.QueuedEdits++
		out[revID] = c
	}
	for _, revID := range m.queuedTurnReviews {
		if revID == "" {
			continue
		}
		c := out[revID]
		c.QueuedQuestions++
		out[revID] = c
	}
	return out
}

// SetEventHandler sets or replaces the server event publication callback.
func (m *Manager) SetEventHandler(fn func(kind, message string)) {
	m.mu.Lock()
	m.onEvent = fn
	m.mu.Unlock()
}

// Backends lists all supported coding agent CLIs and marks the configured default.
func (m *Manager) Backends() []BackendInfo {
	return m.BackendsWithRefresh(context.Background(), false)
}

// BackendsWithRefresh lists all supported coding agent CLIs and discovers available models/efforts.
func (m *Manager) BackendsWithRefresh(ctx context.Context, forceRefresh bool) []BackendInfo {
	return listBackendsWithCatalog(ctx, m.defaultBackend, m.defaultModel, m.defaultEffort, m.modelCatalog, m.qwenRunner.Config(), forceRefresh)
}

// DefaultBackend returns the configured default backend ID (e.g. "agy").
func (m *Manager) DefaultBackend() string {
	return m.defaultBackend
}

// StartEdit validates git preconditions, persists a Job, and starts the isolated edit asynchronously
// (or queues it in FIFO order if another edit is already running on the repository or if a linked
// Q&A thread is still producing an answer).
func (m *Manager) StartEdit(ctx context.Context, reviewID string, req StartEditRequest) (Job, error) {
	if m.isShuttingDown() {
		return Job{}, ErrDetached
	}
	reg, err := m.reviews.ResolveReview(ctx, reviewID)
	if err != nil {
		return Job{}, err
	}

	backend, err := NormalizeBackend(req.Backend, m.defaultBackend)
	if err != nil {
		return Job{}, err
	}
	if IsReadOnlyBackend(backend) {
		return Job{}, fmt.Errorf("backend %q is read-only and only supports Ask AI questions", backend)
	}
	model := strings.TrimSpace(req.Model)
	if model == "" && backend == m.defaultBackend {
		model = m.defaultModel
	}

	repoKey := filepath.Clean(reg.RepoPath)

	// Reject detached HEAD cleanly.
	if reg.Branch == "" || reg.Branch == "HEAD" {
		return Job{}, ErrDetachedHead
	}

	// Snapshot whether the repo was already busy BEFORE git preflight so we never run directly
	// against a potentially stale HEAD if an in-flight edit completes during preflight.
	m.mu.Lock()
	wasRepoBusy := m.isRepoBusyLocked(repoKey)
	priorJobsSnapshot, _ := m.loadJobsLocked(repoKey)
	m.mu.Unlock()

	// Verify branch HEAD and clean worktree under repoMutex so we never observe an in-flight applyBranchHead reset.
	repoMu := m.repoMutex(repoKey)
	repoMu.Lock()
	oldHeadSHA, headErr := gitRun(ctx, reg.RepoPath, nil, "rev-parse", "--verify", "refs/heads/"+reg.Branch)
	var cleanErr error
	if headErr == nil {
		if wtPath, checkedOut, wtErr := findBranchWorktree(ctx, reg.RepoPath, reg.Branch); wtErr != nil {
			cleanErr = fmt.Errorf("inspect worktrees: %w", wtErr)
		} else if checkedOut {
			cleanErr = ensureWorktreeClean(ctx, wtPath)
		}
	}
	repoMu.Unlock()

	if headErr != nil {
		return Job{}, fmt.Errorf("resolve branch %q: %w", reg.Branch, headErr)
	}
	oldHeadSHA = strings.TrimSpace(oldHeadSHA)
	if exp := strings.TrimSpace(req.ExpectedHeadSHA); exp != "" && exp != oldHeadSHA {
		// Allow when branch HEAD moved solely via Revue's own recent agent edits (e.g. a queued edit
		// just landed milliseconds before the client refreshed), while still rejecting external moves.
		m.mu.Lock()
		latestJobs, _ := m.loadJobsLocked(repoKey)
		knownChain := isKnownRecentHeadChainLocked(latestJobs, reviewID, exp, oldHeadSHA)
		if knownChain {
			priorJobsSnapshot = latestJobs
		}
		m.mu.Unlock()
		if !knownChain {
			return Job{}, fmt.Errorf("%w: expected %s, current %s", review.ErrHeadMoved, shortSHA(exp), shortSHA(oldHeadSHA))
		}
	}
	if cleanErr != nil {
		return Job{}, cleanErr
	}

	// Optional source read-only Q&A thread being escalated into a write-and-fix edit.
	// When the Q&A thread is still running, this edit will queue cleanly behind it.
	var (
		srcQuestion     *Question
		wasSrcQBusy     bool
		questionContext []QuestionContextTurn
		priorFixes      []PriorFixSummary
	)
	if srcQID := strings.TrimSpace(req.SourceQuestionID); srcQID != "" {
		q, err := m.GetQuestion(ctx, reviewID, srcQID)
		if err != nil {
			return Job{}, err
		}
		srcQuestion = &q
		wasSrcQBusy = hasInFlightQuestionTurn(q)
		questionContext = extractQuestionContextTurns(q)
		priorFixes = m.loadPriorFixesForQuestion(repoKey, reviewID, q)
	}

	// Collect comments (queued IDs + optional inline comment).
	var comments []review.LineComment
	if len(req.CommentIDs) > 0 {
		existing, err := m.reviews.GetCommentsByIDs(ctx, reviewID, req.CommentIDs)
		if err != nil {
			return Job{}, err
		}
		for _, c := range existing {
			if c.Status == "running" || c.Status == "queued" {
				return Job{}, ErrCommentInUse
			}
		}
		comments = append(comments, existing...)
	}

	targetArg := strings.TrimSpace(req.CommitSHA)
	if strings.HasPrefix(targetArg, "-") {
		return Job{}, fmt.Errorf("invalid target commit %q", targetArg)
	}
	if targetArg == "" && len(comments) > 0 {
		targetArg = comments[0].CommitSHA
	}
	if targetArg == "" && srcQuestion != nil && srcQuestion.TargetSHA != "" {
		targetArg = srcQuestion.TargetSHA
	}
	if targetArg == "" {
		targetArg = oldHeadSHA
	}
	resolveTargetOnBranch := func(rawArg string) (string, error) {
		sha, err := gitRun(ctx, reg.RepoPath, nil, "rev-parse", "--verify", rawArg+"^{commit}")
		if err == nil {
			sha = strings.TrimSpace(sha)
			if _, ancErr := gitRun(ctx, reg.RepoPath, nil, "merge-base", "--is-ancestor", sha, oldHeadSHA); ancErr == nil {
				return sha, nil
			}
		}
		// Walk recent Revue edit rewrites in case a prior queued edit just amended targetArg.
		if remapped := remapTargetThroughRecentJobsLocked(priorJobsSnapshot, reviewID, rawArg); remapped != "" && remapped != rawArg {
			if sha2, err2 := gitRun(ctx, reg.RepoPath, nil, "rev-parse", "--verify", remapped+"^{commit}"); err2 == nil {
				sha2 = strings.TrimSpace(sha2)
				if _, ancErr := gitRun(ctx, reg.RepoPath, nil, "merge-base", "--is-ancestor", sha2, oldHeadSHA); ancErr == nil {
					return sha2, nil
				}
			}
		}
		// If rawArg was a descendant commit rebased by an earlier Revue edit, map it by content-addressed CommitKey.
		if err == nil && sha != "" {
			if rawKey, keyErr := review.ComputeCommitKey(ctx, reg.RepoPath, sha); keyErr == nil && rawKey != "" {
				if remapped := resolveBranchCommitByKey(ctx, reg.RepoPath, reg.BaseRef, oldHeadSHA, rawKey); remapped != "" {
					return remapped, nil
				}
			}
		}
		if srcQuestion != nil && srcQuestion.CommitKey != "" {
			if remapped := resolveBranchCommitByKey(ctx, reg.RepoPath, reg.BaseRef, oldHeadSHA, srcQuestion.CommitKey); remapped != "" {
				return remapped, nil
			}
		}
		if len(comments) > 0 && comments[0].CommitKey != "" {
			if remapped := resolveBranchCommitByKey(ctx, reg.RepoPath, reg.BaseRef, oldHeadSHA, comments[0].CommitKey); remapped != "" {
				return remapped, nil
			}
		}
		if err != nil {
			return "", fmt.Errorf("resolve target commit %q: %w", rawArg, err)
		}
		return "", review.ErrCommitNotInBranch
	}

	targetSHA, err := resolveTargetOnBranch(targetArg)
	if err != nil {
		return Job{}, err
	}

	meta, err := readCommitMeta(ctx, reg.RepoPath, targetSHA)
	if err != nil {
		return Job{}, err
	}
	if len(meta.Parents) > 1 {
		return Job{}, ErrMergeCommitTarget
	}
	if mergesOut, err := gitRun(ctx, reg.RepoPath, nil, "rev-list", "--merges", targetSHA+".."+oldHeadSHA); err == nil && strings.TrimSpace(mergesOut) != "" {
		return Job{}, ErrMergeCommitInRange
	}

	targetKey, _ := review.ComputeCommitKey(ctx, reg.RepoPath, targetSHA)
	for _, c := range comments {
		if c.CommitSHA != targetSHA && (targetKey == "" || c.CommitKey != targetKey) {
			return Job{}, fmt.Errorf("comment %s belongs to commit %s, not %s", c.ID, shortSHA(c.CommitSHA), shortSHA(targetSHA))
		}
	}

	var createdCommentID string
	cleanupCreatedComment := func() {
		if createdCommentID != "" {
			_ = m.reviews.DeleteComment(context.Background(), reviewID, createdCommentID)
		}
	}

	if strings.TrimSpace(req.Instruction) != "" {
		cmtIn := review.CreateCommentInput{
			CommitSHA: targetSHA,
			FilePath:  req.FilePath,
			Line:      req.Line,
			OldLine:   req.OldLine,
			NewLine:   req.NewLine,
			Side:      req.Side,
			LineText:  req.LineText,
			TokenText: req.TokenText,
			Body:      req.Instruction,
		}
		if srcQuestion != nil && strings.TrimSpace(cmtIn.FilePath) == "" && strings.TrimSpace(cmtIn.Side) == "" {
			switch {
			case srcQuestion.IsCommitMessage():
				cmtIn.FilePath = review.CommitMessageFilePath
				cmtIn.Side = review.CommitMessageSide
				cmtIn.Line = srcQuestion.Line
				cmtIn.LineText = srcQuestion.LineText
			case srcQuestion.IsCommitLevel():
				cmtIn.FilePath = ""
				cmtIn.Side = review.CommitSide
				cmtIn.Line = 0
				cmtIn.LineText = srcQuestion.LineText
			default:
				cmtIn.FilePath = srcQuestion.FilePath
				cmtIn.Side = srcQuestion.Side
				cmtIn.Line = srcQuestion.Line
				cmtIn.OldLine = srcQuestion.OldLine
				cmtIn.NewLine = srcQuestion.NewLine
				cmtIn.LineText = srcQuestion.LineText
				cmtIn.TokenText = srcQuestion.TokenText
			}
		}
		created, err := m.reviews.CreateComment(ctx, reviewID, cmtIn)
		if err != nil {
			return Job{}, err
		}
		createdCommentID = created.ID
		comments = append(comments, created)
	}

	if len(comments) == 0 {
		return Job{}, fmt.Errorf("provide an instruction or at least one commentId")
	}

	commentIDs := make([]string, 0, len(comments))
	for _, c := range comments {
		commentIDs = append(commentIDs, c.ID)
	}

	explicitInstr := true
	if req.ExplicitInstruction != nil {
		explicitInstr = *req.ExplicitInstruction
	}

	jobID := newJobID()
	now := time.Now().UTC().Format(time.RFC3339)
	srcQID := ""
	if srcQuestion != nil {
		srcQID = srcQuestion.ID
	}

	job := Job{
		ID:                  jobID,
		ReviewID:            reviewID,
		RepoPath:            repoKey,
		Branch:              reg.Branch,
		Backend:             backend,
		Model:               model,
		TargetSHA:           targetSHA,
		TargetShortSHA:      shortSHA(targetSHA),
		TargetSubject:       meta.Subject,
		TargetCommitKey:     targetKey,
		OldHeadSHA:          oldHeadSHA,
		BackupRef:           fmt.Sprintf("refs/revue/backups/%s/%s", reviewID, jobID),
		CommentIDs:          commentIDs,
		Comments:            comments,
		SourceQuestionID:    srcQID,
		QuestionContext:     questionContext,
		PriorFixes:          priorFixes,
		ExplicitInstruction: explicitInstr,
		CreatedAt:           now,
		UpdatedAt:           now,
	}

	// Atomically decide whether to run immediately or enqueue under m.mu.
	m.mu.Lock()
	if m.isShuttingDown() {
		m.mu.Unlock()
		cleanupCreatedComment()
		return Job{}, ErrDetached
	}
	jobsList, _ := m.loadJobsLocked(repoKey)
	if len(commentIDs) > 0 {
		wantedComments := make(map[string]bool, len(commentIDs))
		for _, cid := range commentIDs {
			wantedComments[cid] = true
		}
		for _, existingJob := range jobsList {
			if existingJob.Status != "running" && existingJob.Status != "queued" {
				continue
			}
			for _, cid := range existingJob.CommentIDs {
				if wantedComments[cid] {
					m.mu.Unlock()
					cleanupCreatedComment()
					return Job{}, ErrCommentInUse
				}
			}
		}
	}
	questionsList, _ := m.loadQuestionsLocked(repoKey)
	qByID := make(map[string]Question, len(questionsList))
	srcQIdx := -1
	for i := range questionsList {
		qByID[questionsList[i].ID] = questionsList[i]
		if srcQID != "" && questionsList[i].ID == srcQID {
			srcQIdx = i
		}
	}
	if srcQID != "" && srcQIdx >= 0 {
		job.ThreadOrder = nextThreadOrderLocked(questionsList[srcQIdx], jobsList)
	}

	// If another edit completed during our git preflight or a source Q&A turn was in-flight when
	// we read it, enqueue so prepareAndExecuteQueuedJob re-reads fresh HEAD and Q&A context.
	headMutatedDuringPreflight := hasNewHeadMutationLocked(priorJobsSnapshot, jobsList, reviewID)
	blockedByQ := m.isEditBlockedByQuestionLocked(job, qByID, jobsList)
	repoBusyNow := m.isRepoBusyLocked(repoKey)
	hasPriorEligible := m.hasEligibleQueuedEditLocked(jobsList, questionsList)
	canStartNow := !wasRepoBusy && !repoBusyNow && !blockedByQ && !hasPriorEligible && !wasSrcQBusy && !headMutatedDuringPreflight

	var (
		runCtx context.Context
		cancel context.CancelFunc
	)
	if canStartNow {
		startProgress := fmt.Sprintf("Starting %s edit on %s (%d comment%s)...", backend, shortSHA(targetSHA), len(comments), pluralS(len(comments)))
		if srcQID != "" {
			startProgress = fmt.Sprintf("Starting %s fix from Q&A on %s...", backend, shortSHA(targetSHA))
		}
		job.Status = "running"
		job.Stage = "preparing"
		job.Progress = []string{startProgress}
		if m.detached != nil {
			runCtx, cancel = context.WithCancel(context.Background())
		} else {
			runCtx, cancel = context.WithTimeout(context.Background(), m.timeout)
		}
	} else {
		job.Status = "queued"
		job.Stage = "queued"
		job.QueueOrder = nextQueueOrderLocked(jobsList)
	}

	jobsList = append(jobsList, job)
	jobsList = trimJobsPreservingActive(jobsList, 60)
	if !canStartNow {
		populateQueuePositions(jobsList)
		for i := range jobsList {
			if jobsList[i].ID == jobID {
				pos := jobsList[i].QueuePosition
				var qMsg string
				if blockedByQ {
					qMsg = fmt.Sprintf("Queued (#%d) — waiting for Q&A answer...", pos)
				} else {
					qMsg = fmt.Sprintf("Queued (#%d) — waiting for active edit to finish...", pos)
				}
				jobsList[i].Progress = []string{qMsg}
				job = jobsList[i]
				break
			}
		}
	}

	if err := m.saveJobsLocked(repoKey, jobsList); err != nil {
		m.mu.Unlock()
		if cancel != nil {
			cancel()
		}
		cleanupCreatedComment()
		return Job{}, err
	}

	linkedQUpdated := false
	if srcQID != "" && srcQIdx >= 0 {
		alreadyLinked := false
		for _, eid := range questionsList[srcQIdx].EditJobIDs {
			if eid == jobID {
				alreadyLinked = true
				break
			}
		}
		if !alreadyLinked {
			questionsList[srcQIdx].EditJobIDs = append(questionsList[srcQIdx].EditJobIDs, jobID)
			questionsList[srcQIdx].UpdatedAt = now
			_ = m.saveQuestionsLocked(repoKey, questionsList)
			linkedQUpdated = true
		}
	}

	if canStartNow {
		m.activeRepo[repoKey] = jobID
		m.activeEditReviews[jobID] = reviewID
		m.cancels[jobID] = cancel
		m.watcherWG.Add(1)
	} else {
		m.queuedEditReviews[jobID] = reviewID
	}
	m.mu.Unlock()

	if linkedQUpdated {
		m.emit("agent_question_updated", reviewID+":"+srcQID)
	}

	if canStartNow {
		_ = m.reviews.UpdateCommentsStatus(context.Background(), reviewID, commentIDs, "running", jobID, "", "")
		m.emit("agent_edit_started", reviewID+":"+jobID)
		go m.executeJob(runCtx, cancel, reg, meta, job, false)
		return job, nil
	}

	_ = m.reviews.MarkCommentsQueued(context.Background(), reviewID, commentIDs, jobID)
	m.emit("agent_edit_queued", reviewID+":"+jobID)
	// If the repo became idle during preflight (or a source Q&A turn finished), promote immediately with fresh preflight.
	if !blockedByQ {
		m.scheduleRepo(repoKey)
		if fresh, err := m.GetJob(ctx, reviewID, jobID); err == nil {
			return fresh, nil
		}
	}
	return job, nil
}

// EditCommitMessage synchronously amends a target commit's message in an isolated worktree,
// rebases descendants preserving authorship/dates, records a backup ref for 1-tap Revert and
// Interdiff, and persists a completed direct Job record.
func (m *Manager) EditCommitMessage(ctx context.Context, reviewID string, req EditCommitMessageRequest) (Job, error) {
	reg, err := m.reviews.ResolveReview(ctx, reviewID)
	if err != nil {
		return Job{}, err
	}

	newMsg := normalizeCommitMessage(req.Message)
	if newMsg == "" {
		return Job{}, ErrEmptyCommitMessage
	}

	repoKey := filepath.Clean(reg.RepoPath)

	m.mu.Lock()
	if existingID, busy := m.activeRepo[repoKey]; busy {
		m.mu.Unlock()
		return Job{}, fmt.Errorf("%w (job %s)", ErrEditInProgress, existingID)
	}
	if sessID, busy := m.activeSessionWorkdir[repoKey]; busy {
		m.mu.Unlock()
		return Job{}, fmt.Errorf("%w (session %s)", ErrEditInProgress, sessID)
	}
	jobID := newJobID()
	m.activeRepo[repoKey] = jobID
	m.mu.Unlock()
	defer func() {
		m.mu.Lock()
		if m.activeRepo[repoKey] == jobID {
			delete(m.activeRepo, repoKey)
		}
		m.mu.Unlock()
		m.scheduleRepo(repoKey)
		m.scheduleSessions()
	}()

	if reg.Branch == "" || reg.Branch == "HEAD" {
		return Job{}, ErrDetachedHead
	}

	oldHeadSHA, err := gitRun(ctx, repoKey, nil, "rev-parse", "--verify", "refs/heads/"+reg.Branch)
	if err != nil {
		return Job{}, fmt.Errorf("resolve branch %q: %w", reg.Branch, err)
	}
	oldHeadSHA = strings.TrimSpace(oldHeadSHA)
	if exp := strings.TrimSpace(req.ExpectedHeadSHA); exp != "" && exp != oldHeadSHA {
		return Job{}, fmt.Errorf("%w: expected %s, current %s", review.ErrHeadMoved, shortSHA(exp), shortSHA(oldHeadSHA))
	}

	if wtPath, checkedOut, err := findBranchWorktree(ctx, repoKey, reg.Branch); err != nil {
		return Job{}, fmt.Errorf("inspect worktrees: %w", err)
	} else if checkedOut {
		if err := ensureWorktreeClean(ctx, wtPath); err != nil {
			return Job{}, err
		}
	}

	targetArg := strings.TrimSpace(req.CommitSHA)
	if targetArg == "" {
		targetArg = oldHeadSHA
	}
	targetSHA, err := gitRun(ctx, repoKey, nil, "rev-parse", "--verify", targetArg+"^{commit}")
	if err != nil {
		return Job{}, fmt.Errorf("resolve target commit %q: %w", targetArg, err)
	}
	targetSHA = strings.TrimSpace(targetSHA)
	if _, err := gitRun(ctx, repoKey, nil, "merge-base", "--is-ancestor", targetSHA, oldHeadSHA); err != nil {
		return Job{}, review.ErrCommitNotInBranch
	}

	meta, err := readCommitMeta(ctx, repoKey, targetSHA)
	if err != nil {
		return Job{}, err
	}
	if len(meta.Parents) > 1 {
		return Job{}, ErrMergeCommitTarget
	}
	if mergesOut, err := gitRun(ctx, repoKey, nil, "rev-list", "--merges", targetSHA+".."+oldHeadSHA); err == nil && strings.TrimSpace(mergesOut) != "" {
		return Job{}, ErrMergeCommitInRange
	}
	if normalizeCommitMessage(meta.Body) == newMsg {
		return Job{}, ErrNoMessageChanges
	}

	oldKey, _ := review.ComputeCommitKey(ctx, repoKey, targetSHA)

	// Create isolated detached worktree at targetSHA, amend commit message, and replay descendants.
	wtBase := filepath.Join(m.stateDir, "edit-worktrees")
	if err := os.MkdirAll(wtBase, 0700); err != nil {
		return Job{}, fmt.Errorf("create worktree dir: %w", err)
	}
	wtDir := filepath.Join(wtBase, jobID)
	if err := m.addDetachedWorktree(ctx, repoKey, wtDir, targetSHA); err != nil {
		return Job{}, fmt.Errorf("create isolated worktree: %w", err)
	}
	defer m.removeDetachedWorktree(repoKey, wtDir)

	amendEnv := amendCommitEnv(ctx, repoKey, meta)
	if _, err := gitRunWithStdin(ctx, wtDir, amendEnv, newMsg, "-c", "commit.gpgsign=false", "commit", "--amend", "--allow-empty", "-F", "-"); err != nil {
		return Job{}, fmt.Errorf("amend commit message: %w", err)
	}
	amendedSHA, err := gitRun(ctx, wtDir, nil, "rev-parse", "HEAD")
	if err != nil {
		return Job{}, fmt.Errorf("read amended commit: %w", err)
	}
	amendedSHA = strings.TrimSpace(amendedSHA)

	rebaseEnv := rebaseCommitterEnv(ctx, repoKey, meta)
	newHeadSHA, rebasedCount, err := replayDescendants(ctx, repoKey, wtDir, targetSHA, amendedSHA, oldHeadSHA, rebaseEnv)
	if err != nil {
		return Job{}, err
	}

	backupRef := fmt.Sprintf("refs/revue/backups/%s/%s", reviewID, jobID)
	repoMu := m.repoMutex(repoKey)
	repoMu.Lock()
	applyCtx, applyCancel := context.WithTimeout(context.Background(), 30*time.Second)
	applyErr := applyBranchHead(applyCtx, repoKey, reg.Branch, oldHeadSHA, newHeadSHA, backupRef)
	applyCancel()
	repoMu.Unlock()
	if applyErr != nil {
		return Job{}, applyErr
	}

	baseSHA, _ := gitRun(context.Background(), repoKey, nil, "merge-base", reg.BaseRef, newHeadSHA)
	baseSHA = strings.TrimSpace(baseSHA)
	now := time.Now().UTC().Format(time.RFC3339)
	_ = m.reviews.RecordHead(repoKey, review.HeadHistoryRecord{
		At:       now,
		ReviewID: reviewID,
		Branch:   reg.Branch,
		HeadSHA:  oldHeadSHA,
		BaseSHA:  baseSHA,
		Event:    "pre_agent_edit",
	})
	_ = m.reviews.RecordHead(repoKey, review.HeadHistoryRecord{
		At:       now,
		ReviewID: reviewID,
		Branch:   reg.Branch,
		HeadSHA:  newHeadSHA,
		BaseSHA:  baseSHA,
		Event:    "agent_edit",
	})

	newKey, _ := review.ComputeCommitKey(context.Background(), repoKey, amendedSHA)
	_ = m.reviews.RemapOpenCommentsForCommit(context.Background(), reviewID, targetSHA, oldKey, amendedSHA, newKey)

	newSubject := strings.TrimSpace(strings.SplitN(newMsg, "\n", 2)[0])
	m.remapQuestionsForCommit(repoKey, reviewID, targetSHA, oldKey, amendedSHA, newKey, newSubject)
	m.remapQueuedJobsForCommit(repoKey, reviewID, targetSHA, oldKey, amendedSHA, newKey, newSubject)
	if rebasedCount > 0 {
		m.remapRebasedDescendants(context.Background(), repoKey, reviewID, targetSHA, oldHeadSHA, amendedSHA, newHeadSHA)
	}
	summary := "Updated commit message."
	if newSubject != "" && newSubject != meta.Subject {
		summary = fmt.Sprintf("Updated commit message: %s", truncateText(newSubject, 120))
	}

	progress := []string{
		fmt.Sprintf("Amended commit message on %s -> %s", shortSHA(targetSHA), shortSHA(amendedSHA)),
	}
	if rebasedCount > 0 {
		progress = append(progress, fmt.Sprintf("Rebased %d descendant commit%s cleanly", rebasedCount, pluralS(rebasedCount)))
	}

	job := Job{
		ID:             jobID,
		ReviewID:       reviewID,
		RepoPath:       repoKey,
		Branch:         reg.Branch,
		Backend:        "direct",
		TargetSHA:      targetSHA,
		TargetShortSHA: shortSHA(targetSHA),
		TargetSubject:  meta.Subject,
		OldHeadSHA:     oldHeadSHA,
		NewCommitSHA:   amendedSHA,
		NewShortSHA:    shortSHA(amendedSHA),
		NewHeadSHA:     newHeadSHA,
		BackupRef:      backupRef,
		RebasedCommits: rebasedCount,
		CommentIDs:     []string{},
		Comments:       []review.LineComment{},
		Status:         "succeeded",
		Stage:          "done",
		Progress:       progress,
		Summary:        summary,
		DiffStat:       "commit message updated",
		Revertible:     true,
		CreatedAt:      now,
		UpdatedAt:      now,
		CompletedAt:    now,
	}

	if err := m.saveJob(repoKey, job); err != nil {
		return Job{}, err
	}
	m.emit("agent_edit_completed", reviewID+":"+job.ID)
	return job, nil
}

// ListJobs lists agent edit jobs for reviewID (newest first), dynamically computing Revertible.
func (m *Manager) ListJobs(ctx context.Context, reviewID string) ([]Job, error) {
	reg, err := m.reviews.ResolveReview(ctx, reviewID)
	if err != nil {
		return nil, err
	}
	repoKey := filepath.Clean(reg.RepoPath)
	curHead, _ := gitRun(ctx, repoKey, nil, "rev-parse", "--verify", "refs/heads/"+reg.Branch)
	curHead = strings.TrimSpace(curHead)

	m.mu.Lock()
	all, _ := m.loadJobsLocked(repoKey)
	m.mu.Unlock()
	populateQueuePositions(all)

	out := make([]Job, 0, len(all))
	for _, j := range all {
		if j.ReviewID != reviewID {
			continue
		}
		j.Revertible = isJobRevertible(j, curHead)
		out = append(out, j)
	}
	sort.SliceStable(out, func(i, j int) bool {
		return out[i].CreatedAt > out[j].CreatedAt
	})
	return out, nil
}

// GetJob returns a single edit job for reviewID.
func (m *Manager) GetJob(ctx context.Context, reviewID, jobID string) (Job, error) {
	reg, err := m.reviews.ResolveReview(ctx, reviewID)
	if err != nil {
		return Job{}, err
	}
	repoKey := filepath.Clean(reg.RepoPath)
	curHead, _ := gitRun(ctx, repoKey, nil, "rev-parse", "--verify", "refs/heads/"+reg.Branch)
	curHead = strings.TrimSpace(curHead)

	m.mu.Lock()
	all, _ := m.loadJobsLocked(repoKey)
	m.mu.Unlock()
	populateQueuePositions(all)

	for _, j := range all {
		if j.ReviewID == reviewID && j.ID == jobID {
			j.Revertible = isJobRevertible(j, curHead)
			return j, nil
		}
	}
	return Job{}, ErrJobNotFound
}

// CancelJob cancels an actively running or queued agent edit job without modifying the real branch.
func (m *Manager) CancelJob(ctx context.Context, reviewID, jobID string) (Job, error) {
	reg, err := m.reviews.ResolveReview(ctx, reviewID)
	if err != nil {
		return Job{}, err
	}
	repoKey := filepath.Clean(reg.RepoPath)

	m.mu.Lock()
	list, _ := m.loadJobsLocked(repoKey)
	idx := -1
	for i := range list {
		if list[i].ReviewID == reviewID && list[i].ID == jobID {
			idx = i
			break
		}
	}
	if idx < 0 {
		m.mu.Unlock()
		return Job{}, ErrJobNotFound
	}
	j := &list[idx]
	if j.Status == "queued" {
		now := time.Now().UTC().Format(time.RFC3339)
		j.Status = "cancelled"
		j.Stage = "cancelled"
		j.QueueOrder = 0
		j.QueuePosition = 0
		j.Error = "cancelled by reviewer"
		j.CompletedAt = now
		j.UpdatedAt = now
		j.appendProgress("Cancelled from queue")
		updated := *j
		commentIDs := append([]string(nil), j.CommentIDs...)
		srcQID := j.SourceQuestionID
		delete(m.queuedEditReviews, jobID)
		_ = m.saveJobsLocked(repoKey, list)
		m.mu.Unlock()

		_ = m.reviews.UpdateCommentsStatus(context.Background(), reviewID, commentIDs, "open", jobID, "", "")
		m.emit("agent_edit_cancelled", reviewID+":"+jobID)
		m.scheduleAfterEdit(repoKey, srcQID)
		return updated, nil
	}
	if j.Status != "running" {
		m.mu.Unlock()
		return Job{}, ErrNotCancellable
	}
	cancel := m.cancels[jobID]
	j.Stage = "cancelling"
	j.appendProgress("Cancellation requested...")
	j.UpdatedAt = time.Now().UTC().Format(time.RFC3339)
	_ = m.saveJobsLocked(repoKey, list)
	m.mu.Unlock()

	if cancel != nil {
		cancel()
	}
	return m.GetJob(ctx, reviewID, jobID)
}

// RevertJob restores the branch back to OldHeadSHA using the job's pre-edit backup ref.
func (m *Manager) RevertJob(ctx context.Context, reviewID, jobID string) (Job, error) {
	reg, err := m.reviews.ResolveReview(ctx, reviewID)
	if err != nil {
		return Job{}, err
	}
	repoKey := filepath.Clean(reg.RepoPath)

	scheduleAfterRevert := false
	defer func() {
		if scheduleAfterRevert {
			m.scheduleRepo(repoKey)
			m.scheduleSessions()
		}
	}()

	repoMu := m.repoMutex(repoKey)
	repoMu.Lock()
	defer repoMu.Unlock()

	m.mu.Lock()
	if busyID, busy := m.activeRepo[repoKey]; busy {
		m.mu.Unlock()
		return Job{}, fmt.Errorf("%w (job %s)", ErrEditInProgress, busyID)
	}
	if sessID, busy := m.activeSessionWorkdir[repoKey]; busy {
		m.mu.Unlock()
		return Job{}, fmt.Errorf("%w (session %s)", ErrEditInProgress, sessID)
	}
	revertToken := "revert:" + jobID
	m.activeRepo[repoKey] = revertToken
	m.mu.Unlock()
	scheduleAfterRevert = true
	defer func() {
		m.mu.Lock()
		if m.activeRepo[repoKey] == revertToken {
			delete(m.activeRepo, repoKey)
		}
		m.mu.Unlock()
	}()

	job, err := m.GetJob(ctx, reviewID, jobID)
	if err != nil {
		return Job{}, err
	}
	if job.Status != "succeeded" || job.OldHeadSHA == "" || job.NewHeadSHA == "" {
		return Job{}, ErrNotRevertible
	}

	if err := applyBranchHead(ctx, repoKey, reg.Branch, job.NewHeadSHA, job.OldHeadSHA, ""); err != nil {
		return Job{}, err
	}

	baseSHA, _ := gitRun(ctx, repoKey, nil, "merge-base", reg.BaseRef, job.OldHeadSHA)
	_ = m.reviews.RecordHead(repoKey, review.HeadHistoryRecord{
		At:       time.Now().UTC().Format(time.RFC3339),
		ReviewID: reviewID,
		Branch:   reg.Branch,
		HeadSHA:  job.OldHeadSHA,
		BaseSHA:  strings.TrimSpace(baseSHA),
		Event:    "revert_agent_edit",
	})

	origKey, _ := review.ComputeCommitKey(ctx, repoKey, job.TargetSHA)
	_ = m.reviews.UpdateCommentsStatus(ctx, reviewID, job.CommentIDs, "open", jobID, job.TargetSHA, origKey)
	if job.NewCommitSHA != "" {
		newCommitKey, _ := review.ComputeCommitKey(ctx, repoKey, job.NewCommitSHA)
		_ = m.reviews.RemapOpenCommentsForCommit(ctx, reviewID, job.NewCommitSHA, newCommitKey, job.TargetSHA, origKey)
		m.remapQuestionsForCommit(repoKey, reviewID, job.NewCommitSHA, newCommitKey, job.TargetSHA, origKey, job.TargetSubject)
		m.remapQueuedJobsForCommit(repoKey, reviewID, job.NewCommitSHA, newCommitKey, job.TargetSHA, origKey, job.TargetSubject)
		if job.NewHeadSHA != "" && job.OldHeadSHA != "" && job.NewHeadSHA != job.NewCommitSHA {
			m.remapRebasedDescendants(ctx, repoKey, reviewID, job.NewCommitSHA, job.NewHeadSHA, job.TargetSHA, job.OldHeadSHA)
		}
	}

	updated := m.updateJob(repoKey, jobID, func(j *Job) {
		j.Status = "reverted"
		j.Stage = "reverted"
		j.Revertible = false
		j.appendProgress(fmt.Sprintf("Reverted branch %s back to %s", reg.Branch, shortSHA(j.OldHeadSHA)))
	})
	m.emit("agent_edit_reverted", reviewID+":"+jobID)
	return updated, nil
}

func (m *Manager) executeJob(ctx context.Context, cancel context.CancelFunc, reg review.RegisteredReview, meta commitMeta, job Job, reattached bool) {
	defer m.watcherWG.Done()
	defer cancel()
	repoKey := job.RepoPath

	var (
		wtDir           string
		runDir          string
		worktreeCreated bool
		detached        bool
		cleanupOnce     sync.Once
		releaseOnce     sync.Once
	)
	cleanupArtifacts := func() {
		cleanupOnce.Do(func() {
			if detached {
				return
			}
			if worktreeCreated && wtDir != "" {
				m.removeDetachedWorktree(repoKey, wtDir)
			}
			if runDir != "" {
				_ = os.RemoveAll(runDir)
			}
		})
	}
	releaseActive := func() {
		releaseOnce.Do(func() {
			m.mu.Lock()
			delete(m.cancels, job.ID)
			delete(m.activeEditReviews, job.ID)
			delete(m.queuedEditReviews, job.ID)
			if m.activeRepo[repoKey] == job.ID {
				delete(m.activeRepo, repoKey)
			}
			m.mu.Unlock()
		})
	}
	// finishAtomically persists the terminal job state AND releases activeRepo/cancels under
	// the same mutex acquisition so scheduled follow-up jobs and Q&A turns observe a consistent state.
	finishAtomically := func(mutate func(j *Job)) {
		cleanupArtifacts()
		releaseOnce.Do(func() {
			m.mu.Lock()
			list, _ := m.loadJobsLocked(repoKey)
			now := time.Now().UTC().Format(time.RFC3339)
			for i := range list {
				if list[i].ID == job.ID {
					mutate(&list[i])
					list[i].QueueOrder = 0
					list[i].UpdatedAt = now
					break
				}
			}
			_ = m.saveJobsLocked(repoKey, list)
			delete(m.cancels, job.ID)
			delete(m.activeEditReviews, job.ID)
			delete(m.queuedEditReviews, job.ID)
			if m.activeRepo[repoKey] == job.ID {
				delete(m.activeRepo, repoKey)
			}
			m.mu.Unlock()
		})
	}
	defer releaseActive()
	defer cleanupArtifacts()

	fail := func(err error, status string) {
		msg := err.Error()
		if errors.Is(err, context.Canceled) || errors.Is(ctx.Err(), context.Canceled) {
			status = "cancelled"
			msg = "cancelled by reviewer"
		} else if errors.Is(err, context.DeadlineExceeded) || errors.Is(ctx.Err(), context.DeadlineExceeded) {
			status = "failed"
			msg = fmt.Sprintf("agent timed out after %s", m.timeout)
		}
		commentStatus := "failed"
		if status == "cancelled" {
			commentStatus = "open"
		}
		_ = m.reviews.UpdateCommentsStatus(context.Background(), job.ReviewID, job.CommentIDs, commentStatus, job.ID, "", "")
		finishAtomically(func(j *Job) {
			j.Status = status
			j.Stage = status
			j.Error = msg
			j.CompletedAt = time.Now().UTC().Format(time.RFC3339)
			j.appendProgress(fmt.Sprintf("Stopped (%s): %s", status, msg))
		})
		evKind := "agent_edit_failed"
		if status == "cancelled" {
			evKind = "agent_edit_cancelled"
		}
		m.emit(evKind, job.ReviewID+":"+job.ID)
		m.scheduleAfterEdit(repoKey, job.SourceQuestionID)
	}

	wtBase := filepath.Join(m.stateDir, "edit-worktrees")
	wtDir = filepath.Join(wtBase, job.ID)
	msgFileName := job.MsgFileName

	var (
		runRes RunResult
		err    error
	)

	if m.detached != nil && reattached && job.RunID != "" {
		// Reattach to an existing detached worker launched before revued restarted.
		worktreeCreated = fileExists(wtDir)
		runDir = m.detached.RunDir(job.RunID)
		if msgFileName == "" {
			msgFileName = chooseCommitMsgFile(ctx, wtDir, job.ID)
		}
		if ensureErr := m.detached.EnsureWorkerRunning(ctx, m.shutdownCh, runDir); ensureErr != nil {
			if errors.Is(ensureErr, ErrDetached) {
				detached = true
				return
			}
			fail(fmt.Errorf("resume detached edit worker: %w", ensureErr), "failed")
			return
		}
		runRes, err = m.detached.AttachRun(ctx, m.shutdownCh, runDir, func(line string) {
			m.recordProgress(repoKey, job.ID, "agent", line)
		}, true)
	} else {
		// 1. Create isolated detached worktree at targetSHA.
		if err := os.MkdirAll(wtBase, 0700); err != nil {
			fail(fmt.Errorf("create worktree dir: %w", err), "failed")
			return
		}
		if reattached && fileExists(wtDir) {
			m.removeDetachedWorktree(repoKey, wtDir)
		}
		m.recordProgress(repoKey, job.ID, "worktree", fmt.Sprintf("Checking out %s in isolated worktree...", job.TargetShortSHA))

		if err := m.addDetachedWorktree(ctx, repoKey, wtDir, job.TargetSHA); err != nil {
			fail(fmt.Errorf("create isolated worktree: %w", err), "failed")
			return
		}
		worktreeCreated = true

		// 2. Prepare commit-message channel file (pre-populated when comments target the commit message)
		// and invoke coding agent.
		msgFileName = chooseCommitMsgFile(ctx, wtDir, job.ID)
		hasMsgComment := hasCommitMessageComment(job.Comments)
		hasCodeComment := hasCodeLineComment(job.Comments)
		if hasMsgComment {
			initialMsg := normalizeCommitMessage(meta.Body)
			if err := os.WriteFile(filepath.Join(wtDir, msgFileName), []byte(initialMsg), 0600); err != nil {
				fail(fmt.Errorf("prepare commit message file: %w", err), "failed")
				return
			}
		}

		prompt := buildEditPrompt(ctx, repoKey, wtDir, reg, meta, job.Comments, job.QuestionContext, job.PriorFixes, msgFileName, hasMsgComment, hasCodeComment)
		runReq := RunRequest{
			Backend: job.Backend,
			Model:   job.Model,
			Workdir: wtDir,
			Prompt:  prompt,
			OnProgress: func(line string) {
				m.recordProgress(repoKey, job.ID, "agent", line)
			},
		}

		if m.detached != nil {
			spec, rd, prepErr := m.detached.PrepareRun("edit", runReq, m.timeout)
			if prepErr != nil {
				fail(prepErr, "failed")
				return
			}
			runDir = rd
			m.updateJob(repoKey, job.ID, func(j *Job) {
				j.RunID = spec.RunID
				j.MsgFileName = msgFileName
				j.Stage = "agent"
				j.appendProgress(fmt.Sprintf("Running %s on %s...", job.Backend, job.TargetShortSHA))
			})
			m.emit("agent_edit_progress", job.ID+":"+fmt.Sprintf("Running %s on %s...", job.Backend, job.TargetShortSHA))

			if m.isShuttingDown() {
				detached = true
				return
			}
			if ctxErr := ctx.Err(); ctxErr != nil {
				fail(ctxErr, "cancelled")
				return
			}
			if launchErr := m.detached.LaunchWorker(runDir, spec); launchErr != nil {
				fail(launchErr, "failed")
				return
			}
			runRes, err = m.detached.AttachRun(ctx, m.shutdownCh, runDir, runReq.OnProgress, false)
		} else {
			m.recordProgress(repoKey, job.ID, "agent", fmt.Sprintf("Running %s on %s...", job.Backend, job.TargetShortSHA))
			runRes, err = m.runner.Run(ctx, runReq)
		}
	}

	if err != nil {
		if errors.Is(err, ErrDetached) {
			detached = true
			return
		}
		if errors.Is(err, context.Canceled) || errors.Is(ctx.Err(), context.Canceled) {
			fail(errors.New("cancelled by reviewer"), "cancelled")
			return
		}
		if errors.Is(err, context.DeadlineExceeded) || errors.Is(ctx.Err(), context.DeadlineExceeded) {
			fail(fmt.Errorf("agent timed out after %s", m.timeout), "failed")
			return
		}
		fail(err, "failed")
		return
	}

	// Hold criticalWG during the brief git amend/rebase/apply critical section so graceful
	// revued shutdown waits for branch update & state persistence to finish cleanly.
	m.criticalWG.Add(1)
	defer m.criticalWG.Done()

	// 3. Amend target commit in isolated worktree (preserving target commit's original author/date).
	m.recordProgress(repoKey, job.ID, "amending", fmt.Sprintf("Amending commit %s...", job.TargetShortSHA))
	amendEnv := amendCommitEnv(ctx, repoKey, meta)
	amendedSHA, err := amendTargetCommit(ctx, wtDir, meta, amendEnv, msgFileName)
	if err != nil {
		if errors.Is(err, ErrNoAgentChanges) && runRes.Summary != "" {
			fail(fmt.Errorf("%w (%s)", err, truncateText(runRes.Summary, 240)), "failed")
			return
		}
		fail(err, "failed")
		return
	}
	diffStat, _ := gitRun(ctx, wtDir, nil, "diff", "--stat", job.TargetSHA, amendedSHA)
	diffStat = strings.TrimSpace(diffStat)
	newMsg, _ := gitRun(ctx, wtDir, nil, "show", "-s", "--format=%B", amendedSHA)
	if normalizeCommitMessage(newMsg) != normalizeCommitMessage(meta.Body) {
		if diffStat == "" {
			diffStat = "commit message updated"
		} else {
			diffStat = "commit message updated\n" + diffStat
		}
	}

	// 4. Replay descendant commits onto amendedSHA (preserving each descendant's own original author/date).
	m.recordProgress(repoKey, job.ID, "rebasing", "Replaying descendant commits onto amended commit...")
	rebaseEnv := rebaseCommitterEnv(ctx, repoKey, meta)
	newHeadSHA, rebasedCount, err := replayDescendants(ctx, repoKey, wtDir, job.TargetSHA, amendedSHA, job.OldHeadSHA, rebaseEnv)
	if err != nil {
		fail(err, "failed")
		return
	}
	if rebasedCount > 0 {
		m.recordProgress(repoKey, job.ID, "rebasing", fmt.Sprintf("Rebased %d descendant commit%s cleanly", rebasedCount, pluralS(rebasedCount)))
	}

	// Abort before mutating the real branch if cancellation or timeout arrived during amend/rebase.
	if err := ctx.Err(); err != nil {
		fail(err, "cancelled")
		return
	}

	// 5. Atomically update branch ref (+ sync checked-out worktree if applicable) and save backup ref.
	// Use a dedicated non-cancellable timeout so cancellation never interrupts git reset --hard mid-flight.
	repoMu := m.repoMutex(repoKey)
	repoMu.Lock()
	m.recordProgress(repoKey, job.ID, "applying", fmt.Sprintf("Updating branch %s to %s...", reg.Branch, shortSHA(newHeadSHA)))
	applyCtx, applyCancel := context.WithTimeout(context.Background(), 30*time.Second)
	applyErr := applyBranchHead(applyCtx, repoKey, reg.Branch, job.OldHeadSHA, newHeadSHA, job.BackupRef)
	applyCancel()
	repoMu.Unlock()
	if applyErr != nil {
		fail(applyErr, "failed")
		return
	}

	// Record pre-edit and post-edit heads in durable history so Revue's Compare Picker shows the interdiff immediately.
	baseSHA, _ := gitRun(context.Background(), repoKey, nil, "merge-base", reg.BaseRef, newHeadSHA)
	baseSHA = strings.TrimSpace(baseSHA)
	now := time.Now().UTC().Format(time.RFC3339)
	_ = m.reviews.RecordHead(repoKey, review.HeadHistoryRecord{
		At:       now,
		ReviewID: job.ReviewID,
		Branch:   reg.Branch,
		HeadSHA:  job.OldHeadSHA,
		BaseSHA:  baseSHA,
		Event:    "pre_agent_edit",
	})
	_ = m.reviews.RecordHead(repoKey, review.HeadHistoryRecord{
		At:       now,
		ReviewID: job.ReviewID,
		Branch:   reg.Branch,
		HeadSHA:  newHeadSHA,
		BaseSHA:  baseSHA,
		Event:    "agent_edit",
	})

	oldKey, _ := review.ComputeCommitKey(context.Background(), repoKey, job.TargetSHA)
	newKey, _ := review.ComputeCommitKey(context.Background(), repoKey, amendedSHA)
	_ = m.reviews.UpdateCommentsStatus(context.Background(), job.ReviewID, job.CommentIDs, "applied", job.ID, amendedSHA, newKey)
	_ = m.reviews.RemapOpenCommentsForCommit(context.Background(), job.ReviewID, job.TargetSHA, oldKey, amendedSHA, newKey)
	newSubject := strings.TrimSpace(strings.SplitN(normalizeCommitMessage(newMsg), "\n", 2)[0])
	m.remapQuestionsForCommit(repoKey, job.ReviewID, job.TargetSHA, oldKey, amendedSHA, newKey, newSubject)
	m.remapQueuedJobsForCommit(repoKey, job.ReviewID, job.TargetSHA, oldKey, amendedSHA, newKey, newSubject)
	if rebasedCount > 0 {
		m.remapRebasedDescendants(context.Background(), repoKey, job.ReviewID, job.TargetSHA, job.OldHeadSHA, amendedSHA, newHeadSHA)
	}

	// Clean up isolated worktree, persist terminal status, and release the per-repo edit lock atomically
	// so immediate follow-up actions (Revert, direct commit-message edit, or queued edits/turns) observe clean state.
	finishAtomically(func(j *Job) {
		j.Status = "succeeded"
		j.Stage = "done"
		j.NewCommitSHA = amendedSHA
		j.NewShortSHA = shortSHA(amendedSHA)
		j.NewHeadSHA = newHeadSHA
		j.RebasedCommits = rebasedCount
		j.Summary = strings.TrimSpace(runRes.Summary)
		j.DiffStat = diffStat
		j.Revertible = true
		j.CompletedAt = now
		j.appendProgress(fmt.Sprintf("Updated %s -> %s (%s)", j.TargetShortSHA, shortSHA(amendedSHA), compactDiffStatLine(diffStat)))
	})
	m.emit("agent_edit_completed", job.ReviewID+":"+job.ID)
	m.scheduleAfterEdit(repoKey, job.SourceQuestionID)
}

func hasCommitMessageComment(comments []review.LineComment) bool {
	for _, c := range comments {
		if c.IsCommitMessage() {
			return true
		}
	}
	return false
}

func hasCodeLineComment(comments []review.LineComment) bool {
	for _, c := range comments {
		if !c.IsCommitMessage() {
			return true
		}
	}
	return false
}

func buildEditPrompt(
	ctx context.Context,
	repoDir, wtDir string,
	reg review.RegisteredReview,
	meta commitMeta,
	comments []review.LineComment,
	questionContext []QuestionContextTurn,
	priorFixes []PriorFixSummary,
	msgFileName string,
	hasMsgComment bool,
	hasCodeComment bool,
) string {
	var b strings.Builder
	fmt.Fprintf(&b, "You are editing an existing git commit directly from a code review in Revue.\n\n")
	fmt.Fprintf(&b, "Repository: %s (branch: %s)\n", reg.RepoName, reg.Branch)
	fmt.Fprintf(&b, "Target commit currently checked out in this worktree: %s\n", meta.SHA)
	fmt.Fprintf(&b, "Commit message:\n%s\n\n", strings.TrimSpace(meta.Body))

	if stat, err := gitRun(ctx, repoDir, nil, "show", "--stat", "--format=", meta.SHA); err == nil && strings.TrimSpace(stat) != "" {
		fmt.Fprintf(&b, "Files touched by this commit:\n%s\n\n", strings.TrimSpace(stat))
	}

	if len(questionContext) > 0 {
		b.WriteString("Prior read-only Q&A discussion on this commit (use these findings as context for the requested fix):\n")
		for i, t := range questionContext {
			fmt.Fprintf(&b, "Q%d: %s\n", i+1, truncateText(t.Question, 1200))
			fmt.Fprintf(&b, "A%d: %s\n\n", i+1, truncateText(t.Answer, 3000))
		}
	}

	if len(priorFixes) > 0 {
		b.WriteString("Earlier fix(es) already applied from this thread:\n")
		for i, f := range priorFixes {
			shaRange := f.TargetShortSHA
			if f.NewShortSHA != "" {
				shaRange = f.TargetShortSHA + " -> " + f.NewShortSHA
			}
			fmt.Fprintf(&b, "- Fix %d (%s): %s\n", i+1, shaRange, truncateText(f.Instruction, 400))
			if f.Summary != "" {
				fmt.Fprintf(&b, "  Summary: %s\n", truncateText(f.Summary, 600))
			}
		}
		b.WriteString("\n")
	}

	includedWholeCommitDiff := false
	fmt.Fprintf(&b, "Reviewer change request(s) to apply to THIS commit:\n\n")
	for i, c := range comments {
		if c.IsCommitMessage() {
			section := "body"
			if c.Line <= 1 {
				section = "subject"
			}
			fmt.Fprintf(&b, "%d. Location: Commit message line %d (%s)\n", i+1, c.Line, section)
			if c.LineText != "" {
				fmt.Fprintf(&b, "   Selected commit message line: `%s`\n", c.LineText)
			}
			if ctxSnippet := extractCommitMessageContext(meta.Body, c.Line, c.LineText); ctxSnippet != "" {
				fmt.Fprintf(&b, "   Commit message context:\n%s\n", ctxSnippet)
			}
			fmt.Fprintf(&b, "   Reviewer instruction: %s\n\n", c.Body)
			continue
		}

		if c.IsCommitLevel() {
			fmt.Fprintf(&b, "%d. Scope: Whole commit (%s)\n", i+1, shortSHA(meta.SHA))
			if !includedWholeCommitDiff {
				includedWholeCommitDiff = true
				if patch, err := gitRun(ctx, repoDir, nil, "show", "--format=", "--patch", meta.SHA); err == nil && strings.TrimSpace(patch) != "" {
					if len(patch) <= 10000 {
						fmt.Fprintf(&b, "   Commit diff:\n```diff\n%s\n```\n", strings.TrimRight(patch, "\n"))
					} else {
						fmt.Fprintf(&b, "   Commit diff is large (%d bytes); inspect files directly or run `git show %s` in this worktree as needed.\n", len(patch), shortSHA(meta.SHA))
					}
				}
			}
			fmt.Fprintf(&b, "   Reviewer instruction: %s\n\n", c.Body)
			continue
		}

		fmt.Fprintf(&b, "%d. Location: %s:%d (side: %s", i+1, c.FilePath, c.Line, c.Side)
		if c.TokenText != "" {
			fmt.Fprintf(&b, ", token: `%s`", c.TokenText)
		}
		fmt.Fprintf(&b, ")\n")
		if c.LineText != "" {
			fmt.Fprintf(&b, "   Selected line: `%s`\n", c.LineText)
		}
		if ctxSnippet := extractLineContext(wtDir, c.FilePath, c.Line, c.Side); ctxSnippet != "" {
			fmt.Fprintf(&b, "   Surrounding lines in %s:\n%s\n", c.FilePath, ctxSnippet)
		}
		fmt.Fprintf(&b, "   Reviewer instruction: %s\n\n", c.Body)
	}

	b.WriteString("Strict rules:\n")
	b.WriteString("- Make ONLY the focused edits requested by the reviewer comment(s) above.\n")
	if len(questionContext) > 0 {
		b.WriteString("- Use the prior Q&A diagnosis above as context, and verify against the actual files in this worktree before editing.\n")
	}
	if hasMsgComment {
		fmt.Fprintf(&b, "- To update the commit message, edit `%s` in the root of this worktree (already pre-populated with the current commit message). Write the complete updated commit message (concise subject on line 1, blank line, then wrapped body paragraphs if any). Revue will apply `%s` as the new commit message and delete the temporary file automatically.\n", msgFileName, msgFileName)
		if !hasCodeComment {
			b.WriteString("- Unless the reviewer explicitly asked to change source code as well, do NOT modify repository source files — only update the commit message file.\n")
		}
	} else {
		fmt.Fprintf(&b, "- If the reviewer also asked to update the commit message, write the complete updated commit message to `%s` in the root of this worktree (Revue will apply it and remove the temporary file before amending).\n", msgFileName)
	}
	b.WriteString("- Keep changes clean, idiomatic, and consistent with the surrounding code and this commit's scope.\n")
	b.WriteString("- If a comment targets a deleted line (`side: old`), apply the requested fix to the current file in the worktree (for example, restoring or adjusting the removed logic).\n")
	b.WriteString("- Do NOT run git commit, git amend, git rebase, git push, or switch branches. Revue will automatically amend this commit and rebase any descendant commits after you finish.\n")
	b.WriteString("- Do NOT leave untracked temporary files behind (other than the commit message file when updating the commit message).\n")
	b.WriteString("- Reply with 1-3 concise sentences summarizing the exact change made.\n")
	return b.String()
}

func extractCommitMessageContext(fullMsg string, targetLine int, targetText string) string {
	norm := strings.ReplaceAll(fullMsg, "\r\n", "\n")
	norm = strings.TrimRight(norm, "\n")
	if norm == "" {
		return ""
	}
	lines := strings.Split(norm, "\n")
	chosen := targetLine
	wantText := strings.TrimSpace(targetText)
	if chosen < 1 || chosen > len(lines) || (wantText != "" && strings.TrimSpace(lines[chosen-1]) != wantText) {
		if wantText != "" {
			bestIdx := -1
			bestDist := len(lines) + 1
			for i, ln := range lines {
				if strings.TrimSpace(ln) == wantText {
					dist := i + 1 - targetLine
					if dist < 0 {
						dist = -dist
					}
					if dist < bestDist {
						bestDist = dist
						bestIdx = i + 1
					}
				}
			}
			if bestIdx >= 1 {
				chosen = bestIdx
			}
		}
	}
	if chosen < 1 {
		chosen = 1
	}
	if chosen > len(lines) {
		chosen = len(lines)
	}
	start := chosen - 4
	if start < 1 {
		start = 1
	}
	end := chosen + 4
	if end > len(lines) {
		end = len(lines)
	}
	var b strings.Builder
	for ln := start; ln <= end; ln++ {
		marker := " "
		if ln == chosen {
			marker = ">"
		}
		fmt.Fprintf(&b, "   %s %4d | %s\n", marker, ln, lines[ln-1])
	}
	return strings.TrimRight(b.String(), "\n")
}

func extractLineContext(wtDir, relPath string, lineNo int, side string) string {
	if side == "old" || lineNo < 1 {
		return ""
	}
	full := filepath.Join(wtDir, filepath.FromSlash(relPath))
	raw, err := os.ReadFile(full)
	if err != nil {
		return ""
	}
	lines := strings.Split(string(raw), "\n")
	if len(lines) > 0 && lines[len(lines)-1] == "" {
		lines = lines[:len(lines)-1]
	}
	if lineNo > len(lines) {
		return ""
	}
	start := lineNo - 5
	if start < 1 {
		start = 1
	}
	end := lineNo + 5
	if end > len(lines) {
		end = len(lines)
	}
	var b strings.Builder
	for ln := start; ln <= end; ln++ {
		marker := " "
		if ln == lineNo {
			marker = ">"
		}
		fmt.Fprintf(&b, "   %s %4d | %s\n", marker, ln, strings.TrimRight(lines[ln-1], "\r"))
	}
	return strings.TrimRight(b.String(), "\n")
}

func (m *Manager) recordProgress(repoKey, jobID, stage, msg string) {
	m.updateJob(repoKey, jobID, func(j *Job) {
		if stage != "" {
			j.Stage = stage
		}
		j.appendProgress(msg)
	})
	m.emit("agent_edit_progress", jobID+":"+msg)
}

func (m *Manager) updateJob(repoKey, jobID string, mutate func(j *Job)) Job {
	m.mu.Lock()
	defer m.mu.Unlock()
	list, _ := m.loadJobsLocked(repoKey)
	var updated Job
	for i := range list {
		if list[i].ID == jobID {
			mutate(&list[i])
			list[i].UpdatedAt = time.Now().UTC().Format(time.RFC3339)
			updated = list[i]
			break
		}
	}
	_ = m.saveJobsLocked(repoKey, list)
	return updated
}

func (m *Manager) saveJob(repoKey string, job Job) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	list, _ := m.loadJobsLocked(repoKey)
	replaced := false
	for i := range list {
		if list[i].ID == job.ID {
			list[i] = job
			replaced = true
			break
		}
	}
	if !replaced {
		list = append(list, job)
	}
	// Keep the most recent 60 jobs per repo without ever dropping running or queued jobs.
	list = trimJobsPreservingActive(list, 60)
	return m.saveJobsLocked(repoKey, list)
}

func (m *Manager) repoMutex(repoKey string) *sync.Mutex {
	m.mu.Lock()
	defer m.mu.Unlock()
	mu, ok := m.repoOps[repoKey]
	if !ok {
		mu = &sync.Mutex{}
		m.repoOps[repoKey] = mu
	}
	return mu
}

func (m *Manager) addDetachedWorktree(ctx context.Context, repoKey, wtDir, sha string) error {
	repoMu := m.repoMutex(repoKey)
	repoMu.Lock()
	defer repoMu.Unlock()
	_, err := gitRun(ctx, repoKey, nil, "worktree", "add", "--detach", wtDir, sha)
	return err
}

func (m *Manager) removeDetachedWorktree(repoKey, wtDir string) {
	if wtDir == "" {
		return
	}
	repoMu := m.repoMutex(repoKey)
	repoMu.Lock()
	defer repoMu.Unlock()
	cleanCtx, cleanCancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cleanCancel()
	_, _ = gitRun(cleanCtx, repoKey, nil, "worktree", "remove", "--force", wtDir)
	_ = os.RemoveAll(wtDir)
	_, _ = gitRun(cleanCtx, repoKey, nil, "worktree", "prune")
}

func (m *Manager) emit(kind, message string) {
	m.mu.Lock()
	fn := m.onEvent
	m.mu.Unlock()
	if fn != nil {
		fn(kind, message)
	}
}

func (m *Manager) jobsPath(repoPath string) string {
	h := sha256.Sum256([]byte(filepath.Clean(repoPath)))
	return filepath.Join(m.stateDir, "edits", hex.EncodeToString(h[:8])+".json")
}

func (m *Manager) loadJobsLocked(repoPath string) ([]Job, error) {
	b, err := os.ReadFile(m.jobsPath(repoPath))
	if err != nil {
		return nil, err
	}
	var out []Job
	if err := json.Unmarshal(b, &out); err != nil {
		return nil, err
	}
	return out, nil
}

func (m *Manager) saveJobsLocked(repoPath string, list []Job) error {
	p := m.jobsPath(repoPath)
	if err := os.MkdirAll(filepath.Dir(p), 0700); err != nil {
		return err
	}
	b, err := json.MarshalIndent(list, "", "  ")
	if err != nil {
		return err
	}
	tmp := p + ".tmp"
	if err := os.WriteFile(tmp, b, 0600); err != nil {
		return err
	}
	return os.Rename(tmp, p)
}

type pendingEditAttach struct {
	reg  review.RegisteredReview
	meta commitMeta
	job  Job
}

func (m *Manager) reattachRunningJobs() ([]pendingEditAttach, map[string]bool, map[string]map[string]bool) {
	reposToSchedule := make(map[string]bool)
	questionsToSchedule := make(map[string]map[string]bool)
	markQuestion := func(repoKey, qID string) {
		if repoKey == "" || qID == "" {
			return
		}
		if questionsToSchedule[repoKey] == nil {
			questionsToSchedule[repoKey] = make(map[string]bool)
		}
		questionsToSchedule[repoKey][qID] = true
	}

	editsDir := filepath.Join(m.stateDir, "edits")
	entries, err := os.ReadDir(editsDir)
	if err != nil {
		return nil, reposToSchedule, questionsToSchedule
	}
	now := time.Now().UTC().Format(time.RFC3339)

	var toAttach []pendingEditAttach

	for _, de := range entries {
		if de.IsDir() || !strings.HasSuffix(de.Name(), ".json") {
			continue
		}
		p := filepath.Join(editsDir, de.Name())
		b, err := os.ReadFile(p)
		if err != nil {
			continue
		}
		var list []Job
		if json.Unmarshal(b, &list) != nil {
			continue
		}
		changed := false
		for i := range list {
			j := &list[i]
			if j.Status == "queued" {
				// Preserve queued edits across revued restarts so the queue resumes automatically.
				if j.RepoPath != "" && j.ReviewID != "" {
					repoKey := filepath.Clean(j.RepoPath)
					m.mu.Lock()
					m.queuedEditReviews[j.ID] = j.ReviewID
					m.mu.Unlock()
					reposToSchedule[repoKey] = true
				}
				continue
			}
			if j.Status != "running" {
				continue
			}

			resumed := false
			if m.detached != nil && j.ReviewID != "" && j.RepoPath != "" {
				repoKey := filepath.Clean(j.RepoPath)
				// If a hard crash (e.g. SIGKILL / power loss) happened right AFTER applyBranchHead
				// updated the branch and wrote BackupRef, reconcile as succeeded instead of re-amending.
				if appliedHead, ok := m.detectAlreadyAppliedEdit(repoKey, *j); ok {
					j.Status = "succeeded"
					j.Stage = "done"
					j.NewHeadSHA = appliedHead
					j.Revertible = true
					j.UpdatedAt = now
					j.CompletedAt = now
					j.appendProgress(fmt.Sprintf("Reconciled applied edit at %s after restart", shortSHA(appliedHead)))
					changed = true
					_ = m.reviews.UpdateCommentsStatus(context.Background(), j.ReviewID, j.CommentIDs, "applied", j.ID, "", "")
					m.removeDetachedWorktree(repoKey, filepath.Join(m.stateDir, "edit-worktrees", j.ID))
					if j.RunID != "" {
						_ = os.RemoveAll(m.detached.RunDir(j.RunID))
					}
					reposToSchedule[repoKey] = true
					markQuestion(repoKey, j.SourceQuestionID)
					continue
				}
				// If a queued edit was promoted right before a hard crash (RunID == "" & Stage == "preparing"),
				// re-queue it cleanly so prepareAndExecuteQueuedJob re-resolves fresh HEAD and target commit.
				if j.RunID == "" && j.Stage == "preparing" && j.Branch != "" {
					if curHead, hErr := gitRun(context.Background(), repoKey, nil, "rev-parse", "--verify", "refs/heads/"+j.Branch); hErr == nil {
						curHead = strings.TrimSpace(curHead)
						if j.OldHeadSHA == "" || curHead == j.OldHeadSHA || isKnownRecentHeadChainLocked(list, j.ReviewID, j.OldHeadSHA, curHead) {
							j.Status = "queued"
							j.Stage = "queued"
							j.QueueOrder = 1
							j.UpdatedAt = now
							j.appendProgress("Re-queued after restart during preparation")
							changed = true
							m.mu.Lock()
							m.queuedEditReviews[j.ID] = j.ReviewID
							m.mu.Unlock()
							reposToSchedule[repoKey] = true
							continue
						}
					}
				}
				if m.canResumeEditJob(repoKey, *j) {
					reg, regErr := m.reviews.ResolveReview(context.Background(), j.ReviewID)
					meta, metaErr := readCommitMeta(context.Background(), repoKey, j.TargetSHA)
					if regErr == nil && metaErr == nil {
						m.mu.Lock()
						_, busy := m.activeRepo[repoKey]
						if !busy {
							m.activeRepo[repoKey] = j.ID
							m.activeEditReviews[j.ID] = j.ReviewID
						}
						m.mu.Unlock()
						if !busy {
							toAttach = append(toAttach, pendingEditAttach{reg: reg, meta: meta, job: *j})
							resumed = true
						}
					}
				}
			}
			if resumed {
				continue
			}

			j.Status = "failed"
			j.Stage = "failed"
			j.Error = "agent edit stopped before completion"
			j.UpdatedAt = now
			j.CompletedAt = now
			j.appendProgress("Stopped before completion")
			changed = true
			_ = m.reviews.UpdateCommentsStatus(context.Background(), j.ReviewID, j.CommentIDs, "open", j.ID, "", "")
			wtDir := filepath.Join(m.stateDir, "edit-worktrees", j.ID)
			if j.RepoPath != "" {
				repoKey := filepath.Clean(j.RepoPath)
				m.removeDetachedWorktree(j.RepoPath, wtDir)
				reposToSchedule[repoKey] = true
				markQuestion(repoKey, j.SourceQuestionID)
			} else {
				_ = os.RemoveAll(wtDir)
			}
			if j.RunID != "" && m.detached != nil {
				_ = os.RemoveAll(m.detached.RunDir(j.RunID))
			}
		}
		if changed {
			if out, err := json.MarshalIndent(list, "", "  "); err == nil {
				tmp := p + ".tmp"
				if os.WriteFile(tmp, out, 0600) == nil {
					_ = os.Rename(tmp, p)
				}
			}
		}
	}

	return toAttach, reposToSchedule, questionsToSchedule
}

func (m *Manager) detectAlreadyAppliedEdit(repoKey string, j Job) (string, bool) {
	if j.BackupRef == "" || j.OldHeadSHA == "" || j.Branch == "" {
		return "", false
	}
	backupSHA, err := gitRun(context.Background(), repoKey, nil, "rev-parse", "--verify", j.BackupRef)
	if err != nil || strings.TrimSpace(backupSHA) != j.OldHeadSHA {
		return "", false
	}
	curHead, err := gitRun(context.Background(), repoKey, nil, "rev-parse", "--verify", "refs/heads/"+j.Branch)
	if err != nil {
		return "", false
	}
	curHead = strings.TrimSpace(curHead)
	if curHead == "" || curHead == j.OldHeadSHA {
		return "", false
	}
	return curHead, true
}

func (m *Manager) canResumeEditJob(repoKey string, j Job) bool {
	if j.RunID != "" {
		runDir := m.detached.RunDir(j.RunID)
		wtDir := filepath.Join(m.stateDir, "edit-worktrees", j.ID)
		return fileExists(filepath.Join(runDir, "spec.json")) && fileExists(wtDir)
	}
	// Interrupted during preparing/worktree before worker started: safe to resume only if
	// created recently and branch HEAD has not moved.
	if created, err := time.Parse(time.RFC3339, j.CreatedAt); err == nil && time.Since(created) > 2*time.Hour {
		return false
	}
	if j.Branch == "" || j.OldHeadSHA == "" {
		return false
	}
	curHead, err := gitRun(context.Background(), repoKey, nil, "rev-parse", "--verify", "refs/heads/"+j.Branch)
	if err != nil {
		return false
	}
	return strings.TrimSpace(curHead) == j.OldHeadSHA
}

func (m *Manager) pruneOrphanedRunDirs() {
	if m.detached == nil {
		return
	}
	runsDir := m.detached.runsBaseDir()
	entries, err := os.ReadDir(runsDir)
	if err != nil {
		return
	}
	activeRuns := make(map[string]bool)
	collectRunsFromDir := func(sub string, extract func([]byte)) {
		files, err := os.ReadDir(filepath.Join(m.stateDir, sub))
		if err != nil {
			return
		}
		for _, f := range files {
			if f.IsDir() || !strings.HasSuffix(f.Name(), ".json") {
				continue
			}
			if b, err := os.ReadFile(filepath.Join(m.stateDir, sub, f.Name())); err == nil {
				extract(b)
			}
		}
	}
	collectRunsFromDir("edits", func(b []byte) {
		var list []Job
		if json.Unmarshal(b, &list) == nil {
			for _, j := range list {
				if (j.Status == "running" || j.Status == "queued") && j.RunID != "" {
					activeRuns[j.RunID] = true
				}
			}
		}
	})
	collectRunsFromDir("questions", func(b []byte) {
		var list []Question
		if json.Unmarshal(b, &list) == nil {
			for _, q := range list {
				if q.Status == "running" || q.Status == "queued" {
					for _, t := range q.Turns {
						if (t.Status == "running" || t.Status == "queued") && t.RunID != "" {
							activeRuns[t.RunID] = true
						}
					}
				}
			}
		}
	})
	m.collectActiveSessionRunIDs(activeRuns)

	cutoff := time.Now().Add(-1 * time.Hour)
	for _, de := range entries {
		if !de.IsDir() || activeRuns[de.Name()] {
			continue
		}
		if fi, err := de.Info(); err == nil && fi.ModTime().Before(cutoff) {
			_ = os.RemoveAll(filepath.Join(runsDir, de.Name()))
		}
	}
}

func (j *Job) appendProgress(msg string) {
	msg = strings.TrimSpace(msg)
	if msg == "" {
		return
	}
	if n := len(j.Progress); n > 0 && j.Progress[n-1] == msg {
		return
	}
	j.Progress = append(j.Progress, msg)
	if len(j.Progress) > 40 {
		j.Progress = j.Progress[len(j.Progress)-40:]
	}
}

func isJobRevertible(j Job, currentBranchHead string) bool {
	return j.Status == "succeeded" &&
		j.OldHeadSHA != "" &&
		j.NewHeadSHA != "" &&
		currentBranchHead != "" &&
		currentBranchHead == j.NewHeadSHA
}

func compactDiffStatLine(diffStat string) string {
	lines := strings.Split(strings.TrimSpace(diffStat), "\n")
	if len(lines) == 0 {
		return "updated"
	}
	last := strings.TrimSpace(lines[len(lines)-1])
	if last == "" {
		return "updated"
	}
	return last
}

func pluralS(n int) string {
	if n == 1 {
		return ""
	}
	return "s"
}

func newJobID() string {
	var raw [6]byte
	_, _ = rand.Read(raw[:])
	return "edit_" + hex.EncodeToString(raw[:])
}
