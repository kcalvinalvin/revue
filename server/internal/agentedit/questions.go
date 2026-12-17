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

const (
	// QuestionSideCommit identifies a read-only question about a whole commit rather than a single line.
	QuestionSideCommit = "commit"
)

var (
	ErrQuestionNotFound       = errors.New("agent question not found")
	ErrQuestionRunning        = errors.New("question is already running")
	ErrQuestionNotCancellable = errors.New("question is not running")
	ErrEmptyQuestion          = errors.New("question text is required")
)

// QuestionTurn is one Q&A exchange inside an anchored read-only review question thread.
type QuestionTurn struct {
	ID          string   `json:"id"`
	Question    string   `json:"question"`
	Answer      string   `json:"answer,omitempty"`
	Backend     string   `json:"backend"`
	Model       string   `json:"model,omitempty"`
	Effort      string   `json:"effort,omitempty"`
	Status      string   `json:"status"` // queued, running, succeeded, failed, cancelled
	Stage       string   `json:"stage,omitempty"`
	Progress    []string `json:"progress,omitempty"`
	Error       string   `json:"error,omitempty"`
	RunID       string   `json:"runId,omitempty"`
	ThreadOrder int      `json:"threadOrder,omitempty"`
	CreatedAt   string   `json:"createdAt"`
	CompletedAt string   `json:"completedAt,omitempty"`
}

// Question tracks a read-only AI Q&A thread anchored to a commit, file line, token, or commit message.
// Questions never mutate the repository, git refs, or working tree.
type Question struct {
	ID             string         `json:"id"`
	ReviewID       string         `json:"reviewId"`
	RepoPath       string         `json:"repoPath"`
	Branch         string         `json:"branch"`
	Backend        string         `json:"backend"`
	Model          string         `json:"model,omitempty"`
	Effort         string         `json:"effort,omitempty"`
	TargetSHA      string         `json:"targetSha"`
	TargetShortSHA string         `json:"targetShortSha"`
	TargetSubject  string         `json:"targetSubject"`
	CommitKey      string         `json:"commitKey,omitempty"`
	FilePath       string         `json:"filePath,omitempty"` // empty for commit-level; "COMMIT_MSG" for commit message
	Line           int            `json:"line,omitempty"`
	OldLine        int            `json:"oldLine,omitempty"`
	NewLine        int            `json:"newLine,omitempty"`
	Side           string         `json:"side,omitempty"` // "new", "old", "context", "commit_message", "commit"
	LineText       string         `json:"lineText,omitempty"`
	TokenText      string         `json:"tokenText,omitempty"`
	Question       string         `json:"question"`
	Answer         string         `json:"answer,omitempty"`
	Turns          []QuestionTurn `json:"turns"`
	EditJobIDs     []string       `json:"editJobIds,omitempty"`
	Status         string         `json:"status"` // running, succeeded, failed, cancelled
	Stage          string         `json:"stage,omitempty"`
	Progress       []string       `json:"progress,omitempty"`
	Error          string         `json:"error,omitempty"`
	CreatedAt      string         `json:"createdAt"`
	UpdatedAt      string         `json:"updatedAt"`
	CompletedAt    string         `json:"completedAt,omitempty"`
}

// IsCommitMessage reports whether this question targets the commit message.
func (q Question) IsCommitMessage() bool {
	return q.Side == review.CommitMessageSide
}

// IsCommitLevel reports whether this question targets the commit as a whole.
func (q Question) IsCommitLevel() bool {
	return q.Side == QuestionSideCommit || (q.FilePath == "" && !q.IsCommitMessage())
}

// StartQuestionRequest starts a new read-only AI question anchored to a commit, line, token, or commit message.
type StartQuestionRequest struct {
	CommitSHA string `json:"commitSha,omitempty"`
	Backend   string `json:"backend,omitempty"`
	Model     string `json:"model,omitempty"`
	Effort    string `json:"effort,omitempty"`
	FilePath  string `json:"filePath,omitempty"`
	Line      int    `json:"line,omitempty"`
	OldLine   int    `json:"oldLine,omitempty"`
	NewLine   int    `json:"newLine,omitempty"`
	Side      string `json:"side,omitempty"`
	LineText  string `json:"lineText,omitempty"`
	TokenText string `json:"tokenText,omitempty"`
	Question  string `json:"question"`
}

// FollowUpQuestionRequest appends a follow-up question to an existing Q&A thread.
type FollowUpQuestionRequest struct {
	Backend  string `json:"backend,omitempty"`
	Model    string `json:"model,omitempty"`
	Effort   string `json:"effort,omitempty"`
	Question string `json:"question"`
}

// FixFromQuestionRequest redirects an existing read-only Q&A thread into a write-and-fix
// agent commit edit, carrying the thread's Q&A context into the edit prompt.
type FixFromQuestionRequest struct {
	CommitSHA       string `json:"commitSha,omitempty"`
	ExpectedHeadSHA string `json:"expectedHeadSha,omitempty"`
	Backend         string `json:"backend,omitempty"`
	Model           string `json:"model,omitempty"`
	Instruction     string `json:"instruction,omitempty"`
}

func (m *Manager) resolveQuestionModelAndEffort(
	backend string,
	rawModel string,
	rawEffort string,
	fallbackModel string,
	fallbackEffort string,
	inheritFallback bool,
) (string, string, error) {
	if backend == "qwen" {
		if m.qwenRunner == nil || !m.qwenRunner.Config().Enabled() {
			if _, isCLI := m.runner.(CLIRunner); isCLI {
				return "", "", fmt.Errorf("qwen local backend is not configured (set -qwen-url and -qwen-api-key-file or REVUE_QWEN_API_KEY)")
			}
		}
		model, err := ValidateModelName(rawModel)
		if err != nil {
			return "", "", err
		}
		if model == "" && inheritFallback {
			model = strings.TrimSpace(fallbackModel)
		}
		if model == "" && m.qwenRunner != nil && m.qwenRunner.Config().Enabled() {
			model = m.qwenRunner.Config().ResolvedModel()
		}
		if model == "" {
			model = DefaultQwenModel
		}
		effInput := strings.TrimSpace(rawEffort)
		if effInput == "" && inheritFallback {
			effInput = strings.TrimSpace(fallbackEffort)
		}
		effort, err := NormalizeQwenEffort(effInput)
		if err != nil {
			return "", "", err
		}
		return model, effort, nil
	}
	return m.resolveSessionModelAndEffort(backend, rawModel, rawEffort, fallbackModel, fallbackEffort, inheritFallback)
}

// StartQuestion persists a read-only Question and asynchronously invokes the selected agent in an isolated worktree.
func (m *Manager) StartQuestion(ctx context.Context, reviewID string, req StartQuestionRequest) (Question, error) {
	if m.isShuttingDown() {
		return Question{}, ErrDetached
	}
	qText := strings.TrimSpace(req.Question)
	if qText == "" {
		return Question{}, ErrEmptyQuestion
	}

	reg, err := m.reviews.ResolveReview(ctx, reviewID)
	if err != nil {
		return Question{}, err
	}

	backend, err := NormalizeBackend(req.Backend, m.defaultBackend)
	if err != nil {
		return Question{}, err
	}
	model, effort, err := m.resolveQuestionModelAndEffort(backend, req.Model, req.Effort, "", "", true)
	if err != nil {
		return Question{}, err
	}

	repoKey := filepath.Clean(reg.RepoPath)

	targetArg := strings.TrimSpace(req.CommitSHA)
	if strings.HasPrefix(targetArg, "-") {
		return Question{}, fmt.Errorf("invalid target commit %q", targetArg)
	}
	if targetArg == "" {
		if reg.Branch != "" && reg.Branch != "HEAD" {
			targetArg = "refs/heads/" + reg.Branch
		} else {
			targetArg = "HEAD"
		}
	}
	targetSHA, err := gitRun(ctx, repoKey, nil, "rev-parse", "--verify", targetArg+"^{commit}")
	if err != nil {
		return Question{}, fmt.Errorf("resolve target commit %q: %w", targetArg, err)
	}
	targetSHA = strings.TrimSpace(targetSHA)

	meta, err := readCommitMeta(ctx, repoKey, targetSHA)
	if err != nil {
		return Question{}, err
	}
	commitKey, _ := review.ComputeCommitKey(ctx, repoKey, targetSHA)

	filePath, side, line, err := normalizeQuestionAnchor(req.FilePath, req.Side, req.Line, req.OldLine, req.NewLine)
	if err != nil {
		return Question{}, err
	}

	now := time.Now().UTC().Format(time.RFC3339)
	qID := newQuestionID()
	turnID := newTurnID()
	startMsg := fmt.Sprintf("Asking %s about %s...", backend, formatQuestionTargetLabel(filePath, side, line, shortSHA(targetSHA)))

	turn := QuestionTurn{
		ID:          turnID,
		Question:    qText,
		Backend:     backend,
		Model:       model,
		Effort:      effort,
		Status:      "running",
		Stage:       "preparing",
		Progress:    []string{startMsg},
		ThreadOrder: 1,
		CreatedAt:   now,
	}

	q := Question{
		ID:             qID,
		ReviewID:       reviewID,
		RepoPath:       repoKey,
		Branch:         reg.Branch,
		Backend:        backend,
		Model:          model,
		Effort:         effort,
		TargetSHA:      targetSHA,
		TargetShortSHA: shortSHA(targetSHA),
		TargetSubject:  meta.Subject,
		CommitKey:      commitKey,
		FilePath:       filePath,
		Line:           line,
		OldLine:        req.OldLine,
		NewLine:        req.NewLine,
		Side:           side,
		LineText:       strings.TrimRight(req.LineText, "\r\n"),
		TokenText:      strings.TrimSpace(req.TokenText),
		Question:       qText,
		Turns:          []QuestionTurn{turn},
		Status:         "running",
		Stage:          "preparing",
		Progress:       []string{startMsg},
		CreatedAt:      now,
		UpdatedAt:      now,
	}

	var (
		runCtx context.Context
		cancel context.CancelFunc
	)
	if m.detached != nil {
		runCtx, cancel = context.WithCancel(context.Background())
	} else {
		runCtx, cancel = context.WithTimeout(context.Background(), m.timeout)
	}
	m.mu.Lock()
	if m.isShuttingDown() {
		m.mu.Unlock()
		cancel()
		return Question{}, ErrDetached
	}
	list, _ := m.loadQuestionsLocked(repoKey)
	list = append(list, q)
	list = trimQuestionsPreservingActive(list, 80)
	if err := m.saveQuestionsLocked(repoKey, list); err != nil {
		m.mu.Unlock()
		cancel()
		return Question{}, err
	}
	m.activeQuestions[qID] = true
	m.activeQuestionReviews[qID] = reviewID
	m.questionCancels[qID] = cancel
	m.watcherWG.Add(1)
	m.mu.Unlock()

	m.emit("agent_question_started", reviewID+":"+qID)
	go m.executeQuestionTurn(runCtx, cancel, reg, meta, qID, turnID, false)

	return q, nil
}

// AskFollowUp appends a follow-up question to an existing read-only Q&A thread and executes it
// asynchronously — or queues it in thread order if the thread already has a running/queued turn or linked fix.
func (m *Manager) AskFollowUp(ctx context.Context, reviewID, questionID string, req FollowUpQuestionRequest) (Question, error) {
	if m.isShuttingDown() {
		return Question{}, ErrDetached
	}
	qText := strings.TrimSpace(req.Question)
	if qText == "" {
		return Question{}, ErrEmptyQuestion
	}

	reg, err := m.reviews.ResolveReview(ctx, reviewID)
	if err != nil {
		return Question{}, err
	}
	repoKey := filepath.Clean(reg.RepoPath)

	existing, err := m.GetQuestion(ctx, reviewID, questionID)
	if err != nil {
		return Question{}, err
	}

	fallbackBackend := existing.Backend
	if fallbackBackend == "" {
		fallbackBackend = m.defaultBackend
	}
	backend, err := NormalizeBackend(req.Backend, fallbackBackend)
	if err != nil {
		return Question{}, err
	}
	inheritFallback := backend == existing.Backend
	model, effort, err := m.resolveQuestionModelAndEffort(
		backend,
		req.Model,
		req.Effort,
		existing.Model,
		existing.Effort,
		inheritFallback,
	)
	if err != nil {
		return Question{}, err
	}

	meta, err := readCommitMeta(ctx, repoKey, existing.TargetSHA)
	if err != nil {
		return Question{}, fmt.Errorf("read commit %s: %w", shortSHA(existing.TargetSHA), err)
	}

	now := time.Now().UTC().Format(time.RFC3339)
	turnID := newTurnID()

	m.mu.Lock()
	if m.isShuttingDown() {
		m.mu.Unlock()
		return Question{}, ErrDetached
	}
	questionsList, _ := m.loadQuestionsLocked(repoKey)
	qIdx := -1
	for i := range questionsList {
		if questionsList[i].ReviewID == reviewID && questionsList[i].ID == questionID {
			qIdx = i
			break
		}
	}
	if qIdx < 0 {
		m.mu.Unlock()
		return Question{}, ErrQuestionNotFound
	}
	jobsList, _ := m.loadJobsLocked(repoKey)
	q := &questionsList[qIdx]
	threadOrder := nextThreadOrderLocked(*q, jobsList)
	hasLinkedInFlight := m.hasInFlightLinkedEditLocked(questionID, jobsList)
	isBusy := m.activeQuestions[questionID] || hasInFlightQuestionTurn(*q) || hasLinkedInFlight

	if isBusy {
		queueMsg := "Queued — waiting for current turn to finish..."
		if hasLinkedInFlight && !questionHasRunningTurn(*q) {
			queueMsg = "Queued — waiting for linked fix edit to finish..."
		}
		turn := QuestionTurn{
			ID:          turnID,
			Question:    qText,
			Backend:     backend,
			Model:       model,
			Effort:      effort,
			Status:      "queued",
			Stage:       "queued",
			Progress:    []string{queueMsg},
			ThreadOrder: threadOrder,
			CreatedAt:   now,
		}
		q.Turns = append(q.Turns, turn)
		if !questionHasRunningTurn(*q) {
			q.Status = "queued"
			q.Stage = "queued"
		}
		q.UpdatedAt = now
		updated := *q
		if err := m.saveQuestionsLocked(repoKey, questionsList); err != nil {
			m.mu.Unlock()
			return Question{}, err
		}
		m.queuedTurnReviews[turnID] = reviewID
		m.mu.Unlock()

		m.emit("agent_question_queued", reviewID+":"+questionID)
		m.scheduleQuestion(repoKey, questionID)
		if fresh, err := m.GetQuestion(ctx, reviewID, questionID); err == nil {
			return fresh, nil
		}
		return updated, nil
	}

	// Thread is idle — start immediately!
	startMsg := fmt.Sprintf("Asking %s follow-up on %s...", backend, formatQuestionTargetLabel(q.FilePath, q.Side, q.Line, q.TargetShortSHA))
	turn := QuestionTurn{
		ID:          turnID,
		Question:    qText,
		Backend:     backend,
		Model:       model,
		Effort:      effort,
		Status:      "running",
		Stage:       "preparing",
		Progress:    []string{startMsg},
		ThreadOrder: threadOrder,
		CreatedAt:   now,
	}
	q.Backend = backend
	q.Model = model
	q.Effort = effort
	q.Turns = append(q.Turns, turn)
	q.Status = "running"
	q.Stage = "preparing"
	q.Error = ""
	q.Progress = []string{startMsg}
	q.UpdatedAt = now
	updated := *q

	var (
		runCtx context.Context
		cancel context.CancelFunc
	)
	if m.detached != nil {
		runCtx, cancel = context.WithCancel(context.Background())
	} else {
		runCtx, cancel = context.WithTimeout(context.Background(), m.timeout)
	}
	if err := m.saveQuestionsLocked(repoKey, questionsList); err != nil {
		m.mu.Unlock()
		cancel()
		return Question{}, err
	}
	m.activeQuestions[questionID] = true
	m.activeQuestionReviews[questionID] = reviewID
	m.questionCancels[questionID] = cancel
	m.watcherWG.Add(1)
	m.mu.Unlock()

	// Re-read commitMeta if targetSHA was remapped right before acquiring m.mu.
	if updated.TargetSHA != existing.TargetSHA {
		if freshMeta, metaErr := readCommitMeta(ctx, repoKey, updated.TargetSHA); metaErr == nil {
			meta = freshMeta
		}
	}

	m.emit("agent_question_started", reviewID+":"+questionID)
	go m.executeQuestionTurn(runCtx, cancel, reg, meta, questionID, turnID, false)

	return updated, nil
}

// StartFixFromQuestion escalates an existing read-only Q&A thread into a write-and-fix
// agent edit job, carrying the completed Q&A diagnosis and anchor into the edit prompt.
// If the Q&A thread or repository edit lane is currently busy, the fix queues cleanly in order.
func (m *Manager) StartFixFromQuestion(ctx context.Context, reviewID, questionID string, req FixFromQuestionRequest) (Job, error) {
	if m.isShuttingDown() {
		return Job{}, ErrDetached
	}
	if strings.HasPrefix(strings.TrimSpace(req.CommitSHA), "-") {
		return Job{}, fmt.Errorf("invalid target commit %q", strings.TrimSpace(req.CommitSHA))
	}

	q, err := m.GetQuestion(ctx, reviewID, questionID)
	if err != nil {
		return Job{}, err
	}

	instr := strings.TrimSpace(req.Instruction)
	explicitInstr := instr != ""
	if instr == "" {
		if hasCompletedQuestionTurn(q) || hasInFlightQuestionTurn(q) {
			instr = "Fix the issue identified in the Q&A discussion above."
		} else {
			return Job{}, fmt.Errorf("fix instruction is required")
		}
	}

	fallbackBackend := q.Backend
	if fallbackBackend == "" || IsReadOnlyBackend(fallbackBackend) {
		fallbackBackend = m.defaultBackend
	}
	if IsReadOnlyBackend(fallbackBackend) {
		fallbackBackend = "agy"
	}
	backend, err := NormalizeBackend(req.Backend, fallbackBackend)
	if err != nil {
		return Job{}, err
	}
	if IsReadOnlyBackend(backend) {
		return Job{}, fmt.Errorf("backend %q is read-only and only supports Ask AI questions", backend)
	}
	model := strings.TrimSpace(req.Model)
	if model == "" && backend == q.Backend && !IsReadOnlyBackend(q.Backend) {
		model = q.Model
	}
	if model == "" && backend == m.defaultBackend {
		model = m.defaultModel
	}

	commitSHA := strings.TrimSpace(req.CommitSHA)
	if commitSHA == "" {
		commitSHA = q.TargetSHA
	}

	editReq := StartEditRequest{
		CommitSHA:           commitSHA,
		ExpectedHeadSHA:     req.ExpectedHeadSHA,
		Backend:             backend,
		Model:               model,
		SourceQuestionID:    q.ID,
		Instruction:         instr,
		ExplicitInstruction: &explicitInstr,
	}
	switch {
	case q.IsCommitMessage():
		editReq.FilePath = review.CommitMessageFilePath
		editReq.Side = review.CommitMessageSide
		editReq.Line = q.Line
		editReq.LineText = q.LineText
	case q.IsCommitLevel():
		editReq.FilePath = ""
		editReq.Side = review.CommitSide
		editReq.Line = 0
		editReq.LineText = q.LineText
	default:
		editReq.FilePath = q.FilePath
		editReq.Side = q.Side
		editReq.Line = q.Line
		editReq.OldLine = q.OldLine
		editReq.NewLine = q.NewLine
		editReq.LineText = q.LineText
		editReq.TokenText = q.TokenText
	}

	return m.StartEdit(ctx, reviewID, editReq)
}

// ListQuestions lists read-only AI questions for reviewID (newest updated first), optionally filtered to a commit.
func (m *Manager) ListQuestions(ctx context.Context, reviewID, commitSHA string) ([]Question, error) {
	reg, err := m.reviews.ResolveReview(ctx, reviewID)
	if err != nil {
		return nil, err
	}
	repoKey := filepath.Clean(reg.RepoPath)

	var wantSHA, wantKey string
	if trimmed := strings.TrimSpace(commitSHA); trimmed != "" {
		if !strings.HasPrefix(trimmed, "-") {
			if resolved, err := gitRun(ctx, repoKey, nil, "rev-parse", "--verify", trimmed+"^{commit}"); err == nil {
				wantSHA = strings.TrimSpace(resolved)
				if key, err := review.ComputeCommitKey(ctx, repoKey, wantSHA); err == nil {
					wantKey = key
				}
			} else {
				wantSHA = trimmed
			}
		} else {
			wantSHA = trimmed
		}
	}

	m.mu.Lock()
	all, _ := m.loadQuestionsLocked(repoKey)
	m.mu.Unlock()

	out := make([]Question, 0, len(all))
	for _, q := range all {
		if q.ReviewID != reviewID {
			continue
		}
		if wantSHA != "" {
			if q.TargetSHA != wantSHA && (wantKey == "" || q.CommitKey != wantKey) {
				continue
			}
		}
		out = append(out, q)
	}
	sort.SliceStable(out, func(i, j int) bool {
		if out[i].UpdatedAt != out[j].UpdatedAt {
			return out[i].UpdatedAt > out[j].UpdatedAt
		}
		return out[i].CreatedAt > out[j].CreatedAt
	})
	return out, nil
}

// GetQuestion returns a single read-only question thread for reviewID.
func (m *Manager) GetQuestion(ctx context.Context, reviewID, questionID string) (Question, error) {
	reg, err := m.reviews.ResolveReview(ctx, reviewID)
	if err != nil {
		return Question{}, err
	}
	repoKey := filepath.Clean(reg.RepoPath)

	m.mu.Lock()
	all, _ := m.loadQuestionsLocked(repoKey)
	m.mu.Unlock()

	for _, q := range all {
		if q.ReviewID == reviewID && q.ID == questionID {
			return q, nil
		}
	}
	return Question{}, ErrQuestionNotFound
}

// CancelQuestion cancels an actively running read-only question turn (or clears queued turns if none is running).
func (m *Manager) CancelQuestion(ctx context.Context, reviewID, questionID string) (Question, error) {
	reg, err := m.reviews.ResolveReview(ctx, reviewID)
	if err != nil {
		return Question{}, err
	}
	repoKey := filepath.Clean(reg.RepoPath)

	m.mu.Lock()
	list, _ := m.loadQuestionsLocked(repoKey)
	qIdx := -1
	for i := range list {
		if list[i].ReviewID == reviewID && list[i].ID == questionID {
			qIdx = i
			break
		}
	}
	if qIdx < 0 {
		m.mu.Unlock()
		return Question{}, ErrQuestionNotFound
	}
	cur := &list[qIdx]

	runningIdx := -1
	for i := range cur.Turns {
		if cur.Turns[i].Status == "running" {
			runningIdx = i
			break
		}
	}
	if runningIdx >= 0 {
		cancel := m.questionCancels[questionID]
		cur.Stage = "cancelling"
		cur.appendProgress("Cancellation requested...")
		cur.Turns[runningIdx].Stage = "cancelling"
		cur.Turns[runningIdx].appendProgress("Cancellation requested...")
		cur.UpdatedAt = time.Now().UTC().Format(time.RFC3339)
		_ = m.saveQuestionsLocked(repoKey, list)
		m.mu.Unlock()
		if cancel != nil {
			cancel()
		}
		return m.GetQuestion(ctx, reviewID, questionID)
	}

	// No turn is running — if queued turns exist (e.g. waiting on a linked edit), clear them cleanly.
	if questionHasQueuedTurn(*cur) {
		kept := make([]QuestionTurn, 0, len(cur.Turns))
		for _, t := range cur.Turns {
			if t.Status == "queued" {
				delete(m.queuedTurnReviews, t.ID)
				continue
			}
			kept = append(kept, t)
		}
		cur.Turns = kept
		recomputeQuestionStatusFromTurns(cur)
		cur.UpdatedAt = time.Now().UTC().Format(time.RFC3339)
		updated := *cur
		_ = m.saveQuestionsLocked(repoKey, list)
		m.mu.Unlock()
		m.emit("agent_question_updated", reviewID+":"+questionID)
		m.scheduleRepo(repoKey)
		return updated, nil
	}

	m.mu.Unlock()
	return Question{}, ErrQuestionNotCancellable
}

// DeleteQuestion deletes a persisted Q&A thread unless it is actively running, has queued turns, or has an in-flight linked fix.
func (m *Manager) DeleteQuestion(ctx context.Context, reviewID, questionID string) error {
	reg, err := m.reviews.ResolveReview(ctx, reviewID)
	if err != nil {
		return err
	}
	repoKey := filepath.Clean(reg.RepoPath)

	m.mu.Lock()
	if m.activeQuestions[questionID] {
		m.mu.Unlock()
		return ErrQuestionRunning
	}
	jobs, _ := m.loadJobsLocked(repoKey)
	if m.hasInFlightLinkedEditLocked(questionID, jobs) {
		m.mu.Unlock()
		return ErrQuestionRunning
	}
	all, _ := m.loadQuestionsLocked(repoKey)
	found := false
	next := make([]Question, 0, len(all))
	for _, q := range all {
		if q.ReviewID == reviewID && q.ID == questionID {
			if hasInFlightQuestionTurn(q) {
				m.mu.Unlock()
				return ErrQuestionRunning
			}
			found = true
			continue
		}
		next = append(next, q)
	}
	if !found {
		m.mu.Unlock()
		return ErrQuestionNotFound
	}
	err = m.saveQuestionsLocked(repoKey, next)
	m.mu.Unlock()
	if err != nil {
		return err
	}
	m.emit("agent_question_deleted", reviewID+":"+questionID)
	return nil
}

func (m *Manager) executeQuestionTurn(
	ctx context.Context,
	cancel context.CancelFunc,
	reg review.RegisteredReview,
	meta commitMeta,
	questionID, turnID string,
	reattached bool,
) {
	defer m.watcherWG.Done()
	defer cancel()
	repoKey := filepath.Clean(reg.RepoPath)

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
			delete(m.questionCancels, questionID)
			delete(m.activeQuestions, questionID)
			delete(m.activeQuestionReviews, questionID)
			m.mu.Unlock()
		})
	}
	// finishAtomically persists the terminal question state AND releases activeQuestions/cancels
	// under the same mutex acquisition so follow-ups or deletes never observe an inconsistent gap.
	finishAtomically := func(mutate func(q *Question)) {
		m.criticalWG.Add(1)
		defer m.criticalWG.Done()
		cleanupArtifacts()
		releaseOnce.Do(func() {
			m.mu.Lock()
			list, _ := m.loadQuestionsLocked(repoKey)
			now := time.Now().UTC().Format(time.RFC3339)
			for i := range list {
				if list[i].ID == questionID {
					mutate(&list[i])
					list[i].UpdatedAt = now
					break
				}
			}
			_ = m.saveQuestionsLocked(repoKey, list)
			delete(m.questionCancels, questionID)
			delete(m.activeQuestions, questionID)
			delete(m.activeQuestionReviews, questionID)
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

		now := time.Now().UTC().Format(time.RFC3339)
		finishAtomically(func(q *Question) {
			if t := findQuestionTurn(q, turnID); t != nil {
				t.Status = status
				t.Stage = status
				t.Error = msg
				t.CompletedAt = now
				t.appendProgress(fmt.Sprintf("Stopped (%s): %s", status, msg))
			}
			q.appendProgress(fmt.Sprintf("Stopped (%s): %s", status, msg))
			if questionHasQueuedTurn(*q) {
				q.Status = "queued"
				q.Stage = "queued"
				q.Error = ""
			} else {
				q.Status = status
				q.Stage = status
				q.Error = msg
				q.CompletedAt = now
			}
		})
		evKind := "agent_question_failed"
		if status == "cancelled" {
			evKind = "agent_question_cancelled"
		}
		m.emit(evKind, reg.ID+":"+questionID)
		m.scheduleQuestion(repoKey, questionID)
		m.scheduleRepo(repoKey)
	}

	snap, err := m.GetQuestion(context.Background(), reg.ID, questionID)
	if err != nil {
		fail(err, "failed")
		return
	}
	turn := findQuestionTurn(&snap, turnID)
	if turn == nil {
		fail(errors.New("question turn not found"), "failed")
		return
	}

	wtBase := filepath.Join(m.stateDir, "question-worktrees")
	wtDir = filepath.Join(wtBase, turnID)

	var runRes RunResult

	if turn.Backend == "qwen" && m.qwenRunner != nil && m.qwenRunner.Config().Enabled() {
		// Fast direct HTTP path: read straight from git object database at targetSHA without
		// creating a disk worktree or spawning a CLI subprocess.
		qwenCtx := ctx
		var qwenCancel context.CancelFunc
		if _, hasDeadline := ctx.Deadline(); !hasDeadline && m.timeout > 0 {
			qwenCtx, qwenCancel = context.WithTimeout(ctx, m.timeout)
			defer qwenCancel()
		}
		priorFixes := m.loadPriorFixesForQuestion(repoKey, reg.ID, snap)
		runRes, err = m.qwenRunner.RunQuestion(qwenCtx, QwenQuestionRequest{
			RepoDir:      repoKey,
			TargetSHA:    meta.SHA,
			Review:       reg,
			Meta:         meta,
			Question:     snap,
			ActiveTurnID: turnID,
			PriorFixes:   priorFixes,
			Model:        turn.Model,
			Effort:       turn.Effort,
			OnProgress: func(line string) {
				m.recordQuestionProgress(repoKey, questionID, turnID, "agent", line)
			},
		})
	} else if m.detached != nil && reattached && turn.RunID != "" {
		worktreeCreated = fileExists(wtDir)
		runDir = m.detached.RunDir(turn.RunID)
		if ensureErr := m.detached.EnsureWorkerRunning(ctx, m.shutdownCh, runDir); ensureErr != nil {
			if errors.Is(ensureErr, ErrDetached) {
				detached = true
				return
			}
			fail(fmt.Errorf("resume detached question worker: %w", ensureErr), "failed")
			return
		}
		runRes, err = m.detached.AttachRun(ctx, m.shutdownCh, runDir, func(line string) {
			m.recordQuestionProgress(repoKey, questionID, turnID, "agent", line)
		}, true)
	} else {
		// 1. Create isolated detached read-only worktree at targetSHA (any accidental writes are discarded).
		if err := os.MkdirAll(wtBase, 0700); err != nil {
			fail(fmt.Errorf("create question worktree dir: %w", err), "failed")
			return
		}
		if reattached && fileExists(wtDir) {
			m.removeDetachedWorktree(repoKey, wtDir)
		}
		m.recordQuestionProgress(repoKey, questionID, turnID, "worktree", fmt.Sprintf("Checking out %s (read-only)...", snap.TargetShortSHA))

		if err := m.addDetachedWorktree(ctx, repoKey, wtDir, snap.TargetSHA); err != nil {
			fail(fmt.Errorf("create read-only worktree: %w", err), "failed")
			return
		}
		worktreeCreated = true

		// 2. Build read-only prompt and invoke coding agent.
		priorFixes := m.loadPriorFixesForQuestion(repoKey, reg.ID, snap)
		prompt := buildQuestionPrompt(ctx, repoKey, reg, meta, snap, turnID, priorFixes)
		runReq := RunRequest{
			Backend:  turn.Backend,
			Model:    turn.Model,
			Effort:   turn.Effort,
			Workdir:  wtDir,
			Prompt:   prompt,
			ReadOnly: true,
			OnProgress: func(line string) {
				m.recordQuestionProgress(repoKey, questionID, turnID, "agent", line)
			},
		}

		if m.detached != nil {
			spec, rd, prepErr := m.detached.PrepareRun("question", runReq, m.timeout)
			if prepErr != nil {
				fail(prepErr, "failed")
				return
			}
			runDir = rd
			msg := fmt.Sprintf("Inspecting with %s...", turn.Backend)
			m.updateQuestion(repoKey, questionID, func(q *Question) {
				q.Stage = "agent"
				q.appendProgress(msg)
				if t := findQuestionTurn(q, turnID); t != nil {
					t.RunID = spec.RunID
					t.Stage = "agent"
					t.appendProgress(msg)
				}
			})
			m.emit("agent_question_progress", questionID+":"+msg)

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
			m.recordQuestionProgress(repoKey, questionID, turnID, "agent", fmt.Sprintf("Inspecting with %s...", turn.Backend))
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

	if err := ctx.Err(); err != nil {
		fail(err, "cancelled")
		return
	}

	answer := strings.TrimSpace(runRes.Response)
	if answer == "" {
		answer = strings.TrimSpace(runRes.Summary)
	}
	if answer == "" {
		fail(errors.New("agent finished without returning an answer"), "failed")
		return
	}

	// Clean up isolated worktree, persist terminal state, and release active marker atomically
	// so queued follow-ups or linked fixes wake cleanly with the newly completed answer.
	now := time.Now().UTC().Format(time.RFC3339)
	finishAtomically(func(q *Question) {
		q.Answer = answer
		q.appendProgress("Answer ready")
		if t := findQuestionTurn(q, turnID); t != nil {
			t.Status = "succeeded"
			t.Stage = "done"
			t.Error = ""
			t.Answer = answer
			t.CompletedAt = now
			t.appendProgress("Answer ready")
		}
		if questionHasQueuedTurn(*q) {
			q.Status = "queued"
			q.Stage = "queued"
			q.Error = ""
		} else {
			q.Status = "succeeded"
			q.Stage = "done"
			q.Error = ""
			q.CompletedAt = now
		}
	})
	m.emit("agent_question_completed", reg.ID+":"+questionID)
	m.scheduleQuestion(repoKey, questionID)
	m.scheduleRepo(repoKey)
}

func buildQuestionPrompt(
	ctx context.Context,
	repoDir string,
	reg review.RegisteredReview,
	meta commitMeta,
	q Question,
	activeTurnID string,
	priorFixes []PriorFixSummary,
) string {
	var b strings.Builder
	b.WriteString("You are answering a code review question in Revue in STRICT READ-ONLY MODE.\n\n")
	fmt.Fprintf(&b, "Repository: %s (branch: %s)\n", reg.RepoName, reg.Branch)
	fmt.Fprintf(&b, "Target commit currently checked out in this worktree: %s\n", meta.SHA)
	fmt.Fprintf(&b, "Commit message:\n%s\n\n", truncateText(meta.Body, 6000))

	if stat, err := gitRun(ctx, repoDir, nil, "show", "--stat", "--format=", meta.SHA); err == nil && strings.TrimSpace(stat) != "" {
		fmt.Fprintf(&b, "Files touched by this commit:\n%s\n\n", truncateText(stat, 4000))
	}

	switch {
	case q.IsCommitMessage():
		section := "body"
		if q.Line <= 1 {
			section = "subject"
		}
		fmt.Fprintf(&b, "Focus: Commit message line %d (%s)\n", q.Line, section)
		if q.LineText != "" {
			fmt.Fprintf(&b, "Selected commit message line: `%s`\n", truncateText(q.LineText, 500))
		}
		if ctxSnippet := extractCommitMessageContext(meta.Body, q.Line, q.LineText); ctxSnippet != "" {
			fmt.Fprintf(&b, "Commit message context:\n%s\n", truncateText(ctxSnippet, 3000))
		}
		b.WriteString("\n")
	case q.IsCommitLevel():
		b.WriteString("Focus: Whole commit\n")
		if patch, err := gitRun(ctx, repoDir, nil, "show", "--format=", "--patch", meta.SHA); err == nil && strings.TrimSpace(patch) != "" {
			if len(patch) <= 10000 {
				fmt.Fprintf(&b, "Commit diff:\n```diff\n%s\n```\n\n", strings.TrimRight(patch, "\n"))
			} else {
				fmt.Fprintf(&b, "Commit diff is large (%d bytes); inspect files directly or run `git show %s` in this worktree as needed.\n\n", len(patch), shortSHA(meta.SHA))
			}
		} else {
			b.WriteString("\n")
		}
	default:
		fmt.Fprintf(&b, "Focus: %s:%d (side: %s", q.FilePath, q.Line, q.Side)
		if q.TokenText != "" {
			fmt.Fprintf(&b, ", token: `%s`", q.TokenText)
		}
		b.WriteString(")\n")
		if q.LineText != "" {
			fmt.Fprintf(&b, "Selected line: `%s`\n", truncateText(q.LineText, 500))
		}
		if q.Side == "old" {
			if fileDiff, err := gitRun(ctx, repoDir, nil, "show", "--format=", "-U6", meta.SHA, "--", q.FilePath); err == nil && strings.TrimSpace(fileDiff) != "" {
				fmt.Fprintf(&b, "Commit diff for %s:\n```diff\n%s\n```\n", q.FilePath, truncateText(fileDiff, 6000))
			}
		} else if ctxSnippet := extractCommitLineContextRadius(ctx, repoDir, meta.SHA, q.FilePath, q.Line, q.Side, 15); ctxSnippet != "" {
			fmt.Fprintf(&b, "Surrounding lines in %s:\n%s\n", q.FilePath, truncateText(ctxSnippet, 4000))
		}
		b.WriteString("\n")
	}

	var priorTurns []QuestionTurn
	var currentQ string
	for _, t := range q.Turns {
		if t.ID == activeTurnID {
			currentQ = t.Question
			break
		}
		if t.Status == "succeeded" && strings.TrimSpace(t.Answer) != "" {
			priorTurns = append(priorTurns, t)
		}
	}
	if currentQ == "" {
		currentQ = q.Question
	}

	if len(priorTurns) > 0 {
		const maxPriorTurns = 8
		startIdx := 0
		if len(priorTurns) > maxPriorTurns {
			startIdx = len(priorTurns) - maxPriorTurns
			fmt.Fprintf(&b, "Previous conversation in this thread (showing last %d of %d prior turns):\n", maxPriorTurns, len(priorTurns))
		} else {
			b.WriteString("Previous conversation in this thread:\n")
		}
		for i := startIdx; i < len(priorTurns); i++ {
			t := priorTurns[i]
			fmt.Fprintf(&b, "Q%d: %s\n", i+1, truncateText(t.Question, 1000))
			fmt.Fprintf(&b, "A%d: %s\n\n", i+1, truncateText(t.Answer, 2500))
		}
		if len(priorFixes) > 0 {
			b.WriteString("Fix(es) already applied from this thread (the commit currently checked out reflects applied fixes):\n")
			for i, f := range priorFixes {
				shaRange := f.TargetShortSHA
				if f.NewShortSHA != "" {
					shaRange = f.TargetShortSHA + " -> " + f.NewShortSHA
				}
				fmt.Fprintf(&b, "- Fix %d (%s, %s): %s\n", i+1, shaRange, f.Status, truncateText(f.Instruction, 300))
				if f.Summary != "" {
					fmt.Fprintf(&b, "  Summary: %s\n", truncateText(f.Summary, 500))
				}
			}
			b.WriteString("\n")
		}
		fmt.Fprintf(&b, "Follow-up question from reviewer:\n%s\n\n", currentQ)
	} else {
		if len(priorFixes) > 0 {
			b.WriteString("Fix(es) already applied from this thread (the commit currently checked out reflects applied fixes):\n")
			for i, f := range priorFixes {
				shaRange := f.TargetShortSHA
				if f.NewShortSHA != "" {
					shaRange = f.TargetShortSHA + " -> " + f.NewShortSHA
				}
				fmt.Fprintf(&b, "- Fix %d (%s, %s): %s\n", i+1, shaRange, f.Status, truncateText(f.Instruction, 300))
				if f.Summary != "" {
					fmt.Fprintf(&b, "  Summary: %s\n", truncateText(f.Summary, 500))
				}
			}
			b.WriteString("\n")
		}
		fmt.Fprintf(&b, "Reviewer question:\n%s\n\n", currentQ)
	}

	b.WriteString("Strict rules:\n")
	b.WriteString("- READ-ONLY Q&A ONLY: Do NOT modify, create, or delete any files, and do NOT run mutating git commands (no git commit, amend, rebase, checkout, reset, stash, push, etc.).\n")
	b.WriteString("- You MAY read any files in this worktree and run read-only inspection commands (`git show`, `git log`, `git blame`, `rg`, etc.) to verify your answer against the codebase.\n")
	b.WriteString("- Answer the question directly, accurately, and concisely. Ground your explanation in the actual code and cite file paths, symbol names, or line numbers when helpful.\n")
	b.WriteString("- Format cleanly in concise Markdown for comfortable reading on an iPad screen (short paragraphs, bullet points, compact inline code).\n")
	return b.String()
}

// extractCommitLineContextRadius reads file lines directly from git at commitSHA so hostile symlinks
// inside the repository can never escape the worktree.
func extractCommitLineContextRadius(ctx context.Context, repoDir, commitSHA, relPath string, lineNo int, side string, radius int) string {
	if side == "old" || lineNo < 1 || relPath == "" {
		return ""
	}
	raw, err := gitRun(ctx, repoDir, nil, "show", commitSHA+":"+relPath)
	if err != nil {
		return ""
	}
	lines := strings.Split(raw, "\n")
	if len(lines) > 0 && lines[len(lines)-1] == "" {
		lines = lines[:len(lines)-1]
	}
	if lineNo > len(lines) {
		return ""
	}
	if radius < 1 {
		radius = 5
	}
	start := lineNo - radius
	if start < 1 {
		start = 1
	}
	end := lineNo + radius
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

func normalizeQuestionAnchor(rawPath, rawSide string, line, oldLine, newLine int) (filePath, side string, resolvedLine int, err error) {
	if strings.ContainsRune(rawPath, 0) {
		return "", "", 0, fmt.Errorf("invalid filePath containing NUL byte")
	}
	sideLower := strings.ToLower(strings.TrimSpace(rawSide))
	trimmedPath := strings.TrimSpace(rawPath)

	isCommitMsgPath := trimmedPath == ".git/COMMIT_EDITMSG" ||
		(trimmedPath == review.CommitMessageFilePath && (sideLower == "" || sideLower == review.CommitMessageSide))
	if sideLower == review.CommitMessageSide || sideLower == "commit-message" || sideLower == "commit_msg" || sideLower == "message" || isCommitMsgPath {
		ln := line
		if ln < 1 {
			if newLine >= 1 {
				ln = newLine
			} else {
				ln = 1
			}
		}
		return review.CommitMessageFilePath, review.CommitMessageSide, ln, nil
	}

	if trimmedPath == "" || sideLower == QuestionSideCommit {
		return "", QuestionSideCommit, 0, nil
	}

	clean := filepath.ToSlash(filepath.Clean(trimmedPath))
	if clean == "." || strings.HasPrefix(clean, "/") || strings.HasPrefix(clean, "..") {
		return "", "", 0, fmt.Errorf("invalid relative filePath %q", rawPath)
	}

	ln := line
	if ln < 1 {
		if newLine >= 1 {
			ln = newLine
		} else if oldLine >= 1 {
			ln = oldLine
		}
	}

	switch sideLower {
	case "old", "del", "delete":
		side = "old"
	case "context":
		side = "context"
	case "new", "add":
		side = "new"
	default:
		if newLine <= 0 && oldLine > 0 {
			side = "old"
		} else {
			side = "new"
		}
	}
	return clean, side, ln, nil
}

func formatQuestionTargetLabel(filePath, side string, line int, shortCommit string) string {
	switch {
	case side == review.CommitMessageSide:
		if line <= 1 {
			return fmt.Sprintf("commit %s subject", shortCommit)
		}
		return fmt.Sprintf("commit %s message:%d", shortCommit, line)
	case side == QuestionSideCommit || filePath == "":
		return fmt.Sprintf("commit %s", shortCommit)
	case line > 0:
		return fmt.Sprintf("%s:%d", filePath, line)
	default:
		return filePath
	}
}

func findQuestionTurn(q *Question, turnID string) *QuestionTurn {
	for i := range q.Turns {
		if q.Turns[i].ID == turnID {
			return &q.Turns[i]
		}
	}
	return nil
}

func (m *Manager) recordQuestionProgress(repoKey, questionID, turnID, stage, msg string) {
	m.updateQuestion(repoKey, questionID, func(q *Question) {
		if stage != "" {
			q.Stage = stage
		}
		q.appendProgress(msg)
		if t := findQuestionTurn(q, turnID); t != nil {
			if stage != "" {
				t.Stage = stage
			}
			t.appendProgress(msg)
		}
	})
	m.emit("agent_question_progress", questionID+":"+msg)
}

func (m *Manager) updateQuestion(repoKey, questionID string, mutate func(q *Question)) Question {
	m.mu.Lock()
	defer m.mu.Unlock()
	list, _ := m.loadQuestionsLocked(repoKey)
	var updated Question
	for i := range list {
		if list[i].ID == questionID {
			mutate(&list[i])
			list[i].UpdatedAt = time.Now().UTC().Format(time.RFC3339)
			updated = list[i]
			break
		}
	}
	_ = m.saveQuestionsLocked(repoKey, list)
	return updated
}

func (m *Manager) saveQuestion(repoKey string, q Question) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	list, _ := m.loadQuestionsLocked(repoKey)
	replaced := false
	for i := range list {
		if list[i].ID == q.ID {
			list[i] = q
			replaced = true
			break
		}
	}
	if !replaced {
		list = append(list, q)
	}
	// Keep the most recent 80 Q&A threads per repo without ever dropping running or queued threads.
	list = trimQuestionsPreservingActive(list, 80)
	return m.saveQuestionsLocked(repoKey, list)
}

func (m *Manager) questionsPath(repoPath string) string {
	h := sha256.Sum256([]byte(filepath.Clean(repoPath)))
	return filepath.Join(m.stateDir, "questions", hex.EncodeToString(h[:8])+".json")
}

func (m *Manager) loadQuestionsLocked(repoPath string) ([]Question, error) {
	b, err := os.ReadFile(m.questionsPath(repoPath))
	if err != nil {
		return nil, err
	}
	var out []Question
	if err := json.Unmarshal(b, &out); err != nil {
		return nil, err
	}
	return out, nil
}

func (m *Manager) saveQuestionsLocked(repoPath string, list []Question) error {
	p := m.questionsPath(repoPath)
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

type pendingQuestionAttach struct {
	reg        review.RegisteredReview
	meta       commitMeta
	questionID string
	turnID     string
}

func (m *Manager) reattachRunningQuestions() ([]pendingQuestionAttach, map[string]bool, map[string]map[string]bool) {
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

	dir := filepath.Join(m.stateDir, "questions")
	entries, err := os.ReadDir(dir)
	if err != nil {
		return nil, reposToSchedule, questionsToSchedule
	}
	now := time.Now().UTC().Format(time.RFC3339)

	var toAttach []pendingQuestionAttach

	for _, de := range entries {
		if de.IsDir() || !strings.HasSuffix(de.Name(), ".json") {
			continue
		}
		p := filepath.Join(dir, de.Name())
		b, err := os.ReadFile(p)
		if err != nil {
			continue
		}
		var list []Question
		if json.Unmarshal(b, &list) != nil {
			continue
		}
		changed := false
		for i := range list {
			q := &list[i]
			repoKey := ""
			if q.RepoPath != "" {
				repoKey = filepath.Clean(q.RepoPath)
			}

			// Register all queued turns so they survive restarts intact and resume automatically.
			hasQueued := false
			for j := range q.Turns {
				if q.Turns[j].Status == "queued" {
					hasQueued = true
					if q.ReviewID != "" {
						m.mu.Lock()
						m.queuedTurnReviews[q.Turns[j].ID] = q.ReviewID
						m.mu.Unlock()
					}
				}
			}

			var runningTurn *QuestionTurn
			for j := len(q.Turns) - 1; j >= 0; j-- {
				if q.Turns[j].Status == "running" {
					runningTurn = &q.Turns[j]
					break
				}
			}

			if runningTurn == nil && !hasQueued && q.Status != "running" && q.Status != "queued" {
				continue
			}

			resumed := false
			if runningTurn != nil && m.detached != nil && q.ReviewID != "" && repoKey != "" {
				if m.canResumeQuestionTurn(*runningTurn) {
					reg, regErr := m.reviews.ResolveReview(context.Background(), q.ReviewID)
					meta, metaErr := readCommitMeta(context.Background(), repoKey, q.TargetSHA)
					if regErr == nil && metaErr == nil {
						m.mu.Lock()
						m.activeQuestions[q.ID] = true
						m.activeQuestionReviews[q.ID] = q.ReviewID
						m.mu.Unlock()
						toAttach = append(toAttach, pendingQuestionAttach{
							reg:        reg,
							meta:       meta,
							questionID: q.ID,
							turnID:     runningTurn.ID,
						})
						resumed = true
					}
				}
			}
			if resumed {
				continue
			}

			// Mark any non-resumable RUNNING turns as failed, while preserving QUEUED turns intact.
			failedAnyRunning := false
			for j := range q.Turns {
				t := &q.Turns[j]
				if t.Status == "running" {
					t.Status = "failed"
					t.Stage = "failed"
					t.Error = "agent question stopped before completion"
					t.CompletedAt = now
					t.appendProgress("Stopped before completion")
					changed = true
					failedAnyRunning = true

					wtDir := filepath.Join(m.stateDir, "question-worktrees", t.ID)
					if repoKey != "" {
						m.removeDetachedWorktree(repoKey, wtDir)
					} else {
						_ = os.RemoveAll(wtDir)
					}
					if t.RunID != "" && m.detached != nil {
						_ = os.RemoveAll(m.detached.RunDir(t.RunID))
					}
				}
			}

			if hasQueued {
				if q.Status != "queued" || failedAnyRunning {
					q.Status = "queued"
					q.Stage = "queued"
					q.Error = ""
					q.UpdatedAt = now
					changed = true
				}
				if repoKey != "" {
					markQuestion(repoKey, q.ID)
					reposToSchedule[repoKey] = true
				}
				continue
			}

			if q.Status == "running" || q.Status == "queued" {
				q.Status = "failed"
				q.Stage = "failed"
				q.Error = "agent question stopped before completion"
				q.UpdatedAt = now
				q.CompletedAt = now
				q.appendProgress("Stopped before completion")
				changed = true
				if repoKey != "" {
					reposToSchedule[repoKey] = true
				}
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

func (m *Manager) canResumeQuestionTurn(t QuestionTurn) bool {
	if t.RunID != "" {
		runDir := m.detached.RunDir(t.RunID)
		return fileExists(filepath.Join(runDir, "spec.json"))
	}
	// Interrupted during preparing/worktree before worker started: read-only questions
	// created recently can be safely started cleanly from scratch.
	if created, err := time.Parse(time.RFC3339, t.CreatedAt); err == nil && time.Since(created) > 2*time.Hour {
		return false
	}
	return true
}

func (q *Question) appendProgress(msg string) {
	msg = strings.TrimSpace(msg)
	if msg == "" {
		return
	}
	if n := len(q.Progress); n > 0 && q.Progress[n-1] == msg {
		return
	}
	q.Progress = append(q.Progress, msg)
	if len(q.Progress) > 40 {
		q.Progress = q.Progress[len(q.Progress)-40:]
	}
}

func (t *QuestionTurn) appendProgress(msg string) {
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

func newQuestionID() string {
	var raw [6]byte
	_, _ = rand.Read(raw[:])
	return "ask_" + hex.EncodeToString(raw[:])
}

func newTurnID() string {
	var raw [6]byte
	_, _ = rand.Read(raw[:])
	return "turn_" + hex.EncodeToString(raw[:])
}

func hasCompletedQuestionTurn(q Question) bool {
	for _, t := range q.Turns {
		if t.Status == "succeeded" && strings.TrimSpace(t.Answer) != "" {
			return true
		}
	}
	return strings.TrimSpace(q.Answer) != ""
}

func extractQuestionContextTurns(q Question) []QuestionContextTurn {
	var all []QuestionContextTurn
	for _, t := range q.Turns {
		ans := strings.TrimSpace(t.Answer)
		if t.Status == "succeeded" && ans != "" {
			all = append(all, QuestionContextTurn{
				Question: truncateText(strings.TrimSpace(t.Question), 1200),
				Answer:   truncateText(ans, 3000),
			})
		}
	}
	if len(all) == 0 {
		if ans := strings.TrimSpace(q.Answer); ans != "" {
			all = append(all, QuestionContextTurn{
				Question: truncateText(strings.TrimSpace(q.Question), 1200),
				Answer:   truncateText(ans, 3000),
			})
		}
	}
	const maxContextTurns = 8
	if len(all) > maxContextTurns {
		all = all[len(all)-maxContextTurns:]
	}
	return all
}

func (m *Manager) loadPriorFixesForQuestion(repoKey, reviewID string, q Question) []PriorFixSummary {
	m.mu.Lock()
	jobs, _ := m.loadJobsLocked(repoKey)
	m.mu.Unlock()

	linked := make(map[string]bool, len(q.EditJobIDs))
	for _, id := range q.EditJobIDs {
		linked[id] = true
	}

	var matched []Job
	for _, j := range jobs {
		if j.ReviewID != reviewID {
			continue
		}
		if j.SourceQuestionID != q.ID && !linked[j.ID] {
			continue
		}
		if j.Status != "succeeded" {
			continue
		}
		matched = append(matched, j)
	}
	if len(matched) == 0 {
		return nil
	}
	sort.SliceStable(matched, func(i, j int) bool {
		return matched[i].CreatedAt < matched[j].CreatedAt
	})
	if len(matched) > 5 {
		matched = matched[len(matched)-5:]
	}
	out := make([]PriorFixSummary, 0, len(matched))
	for _, j := range matched {
		instr := ""
		if len(j.Comments) > 0 {
			instr = strings.TrimSpace(j.Comments[0].Body)
		}
		out = append(out, PriorFixSummary{
			JobID:          j.ID,
			TargetShortSHA: j.TargetShortSHA,
			NewShortSHA:    j.NewShortSHA,
			Instruction:    truncateText(instr, 400),
			Summary:        truncateText(strings.TrimSpace(j.Summary), 600),
			DiffStat:       truncateText(strings.TrimSpace(j.DiffStat), 300),
			Status:         j.Status,
		})
	}
	return out
}

func (m *Manager) linkEditJobToQuestion(repoKey, reviewID, questionID, jobID string) {
	if questionID == "" || jobID == "" {
		return
	}
	updated := m.updateQuestion(repoKey, questionID, func(q *Question) {
		for _, existing := range q.EditJobIDs {
			if existing == jobID {
				return
			}
		}
		q.EditJobIDs = append(q.EditJobIDs, jobID)
	})
	if updated.ID != "" {
		m.emit("agent_question_updated", reviewID+":"+questionID)
	}
}

// remapQuestionsForCommit updates read-only Q&A threads anchored to (oldSHA, oldKey)
// to point at (newSHA, newKey) after an edit amend or revert without perturbing UpdatedAt ordering.
// Updating TargetSHA on an in-flight question is safe because executeQuestionTurn already snapshots
// the checkout SHA before starting and only updates turn/status/answer fields on completion.
func (m *Manager) remapQuestionsForCommit(repoKey, reviewID, oldSHA, oldKey, newSHA, newKey, newSubject string) {
	if oldSHA == "" || newSHA == "" || (oldSHA == newSHA && oldKey == newKey && newSubject == "") {
		return
	}
	m.mu.Lock()
	defer m.mu.Unlock()

	list, err := m.loadQuestionsLocked(repoKey)
	if err != nil || len(list) == 0 {
		return
	}
	changed := false
	for i := range list {
		q := &list[i]
		if q.ReviewID != reviewID {
			continue
		}
		if q.TargetSHA != oldSHA && (oldKey == "" || q.CommitKey != oldKey) {
			continue
		}
		q.TargetSHA = newSHA
		q.TargetShortSHA = shortSHA(newSHA)
		if newKey != "" {
			q.CommitKey = newKey
		}
		if strings.TrimSpace(newSubject) != "" {
			q.TargetSubject = strings.TrimSpace(newSubject)
		}
		changed = true
	}
	if changed {
		_ = m.saveQuestionsLocked(repoKey, list)
	}
}

// remapRebasedDescendants remaps open comments and Q&A threads anchored to commits in
// (oldBaseSHA..oldTipSHA] onto their rebased equivalents in (newBaseSHA..newTipSHA].
func (m *Manager) remapRebasedDescendants(ctx context.Context, repoKey, reviewID, oldBaseSHA, oldTipSHA, newBaseSHA, newTipSHA string) {
	if oldBaseSHA == "" || oldTipSHA == "" || newBaseSHA == "" || newTipSHA == "" {
		return
	}
	if oldBaseSHA == oldTipSHA || newBaseSHA == newTipSHA {
		return
	}
	oldListRaw, err := gitRun(ctx, repoKey, nil, "rev-list", "--reverse", oldBaseSHA+".."+oldTipSHA)
	if err != nil {
		return
	}
	newListRaw, err := gitRun(ctx, repoKey, nil, "rev-list", "--reverse", newBaseSHA+".."+newTipSHA)
	if err != nil {
		return
	}
	oldSHAs := strings.Fields(oldListRaw)
	newSHAs := strings.Fields(newListRaw)
	if len(oldSHAs) == 0 || len(newSHAs) == 0 {
		return
	}

	type shaPair struct {
		oldSHA string
		newSHA string
	}
	var pairs []shaPair
	if len(oldSHAs) == len(newSHAs) {
		pairs = make([]shaPair, 0, len(oldSHAs))
		for i := range oldSHAs {
			if oldSHAs[i] != newSHAs[i] {
				pairs = append(pairs, shaPair{oldSHA: oldSHAs[i], newSHA: newSHAs[i]})
			}
		}
	} else {
		// Rebase dropped an empty descendant commit; pair remaining commits conservatively by unique CommitKey.
		newByKey := make(map[string]string, len(newSHAs))
		ambiguous := make(map[string]bool)
		for _, sha := range newSHAs {
			k, err := review.ComputeCommitKey(ctx, repoKey, sha)
			if err != nil || k == "" {
				continue
			}
			if _, exists := newByKey[k]; exists {
				ambiguous[k] = true
			} else {
				newByKey[k] = sha
			}
		}
		for _, oldSHA := range oldSHAs {
			k, err := review.ComputeCommitKey(ctx, repoKey, oldSHA)
			if err != nil || k == "" || ambiguous[k] {
				continue
			}
			if newSHA, ok := newByKey[k]; ok && newSHA != oldSHA {
				pairs = append(pairs, shaPair{oldSHA: oldSHA, newSHA: newSHA})
			}
		}
	}

	for _, p := range pairs {
		newKey, _ := review.ComputeCommitKey(ctx, repoKey, p.newSHA)
		_ = m.reviews.RemapOpenCommentsForCommit(ctx, reviewID, p.oldSHA, "", p.newSHA, newKey)
		m.remapQuestionsForCommit(repoKey, reviewID, p.oldSHA, "", p.newSHA, newKey, "")
		m.remapQueuedJobsForCommit(repoKey, reviewID, p.oldSHA, "", p.newSHA, newKey, "")
	}
}

func resolveBranchCommitByKey(ctx context.Context, repoDir, baseRef, headSHA, wantKey string) string {
	wantKey = strings.TrimSpace(wantKey)
	if wantKey == "" || headSHA == "" {
		return ""
	}
	revRange := headSHA
	if strings.TrimSpace(baseRef) != "" {
		if baseSHA, err := gitRun(ctx, repoDir, nil, "merge-base", baseRef, headSHA); err == nil {
			baseSHA = strings.TrimSpace(baseSHA)
			if baseSHA != "" && baseSHA != headSHA {
				revRange = baseSHA + ".." + headSHA
			}
		}
	}
	out, err := gitRun(ctx, repoDir, nil, "rev-list", "--max-count=200", revRange)
	if err != nil {
		return ""
	}
	var matched string
	for _, line := range strings.Split(strings.TrimSpace(out), "\n") {
		sha := strings.TrimSpace(line)
		if sha == "" {
			continue
		}
		key, err := review.ComputeCommitKey(ctx, repoDir, sha)
		if err != nil || key != wantKey {
			continue
		}
		if matched != "" && matched != sha {
			// Ambiguous match — do not guess.
			return ""
		}
		matched = sha
	}
	return matched
}
