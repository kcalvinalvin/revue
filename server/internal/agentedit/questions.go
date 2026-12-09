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
	Status      string   `json:"status"` // running, succeeded, failed, cancelled
	Stage       string   `json:"stage,omitempty"`
	Progress    []string `json:"progress,omitempty"`
	Error       string   `json:"error,omitempty"`
	RunID       string   `json:"runId,omitempty"`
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
	Question string `json:"question"`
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
	model := strings.TrimSpace(req.Model)
	if model == "" && backend == m.defaultBackend {
		model = m.defaultModel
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
		ID:        turnID,
		Question:  qText,
		Backend:   backend,
		Model:     model,
		Status:    "running",
		Stage:     "preparing",
		Progress:  []string{startMsg},
		CreatedAt: now,
	}

	q := Question{
		ID:             qID,
		ReviewID:       reviewID,
		RepoPath:       repoKey,
		Branch:         reg.Branch,
		Backend:        backend,
		Model:          model,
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
	m.activeQuestions[qID] = true
	m.activeQuestionReviews[qID] = reviewID
	m.questionCancels[qID] = cancel
	m.mu.Unlock()

	if err := m.saveQuestion(repoKey, q); err != nil {
		cancel()
		m.mu.Lock()
		delete(m.activeQuestions, qID)
		delete(m.activeQuestionReviews, qID)
		delete(m.questionCancels, qID)
		m.mu.Unlock()
		return Question{}, err
	}

	m.emit("agent_question_started", reviewID+":"+qID)
	m.watcherWG.Add(1)
	go m.executeQuestionTurn(runCtx, cancel, reg, meta, qID, turnID, false)

	return q, nil
}

// AskFollowUp appends a follow-up question to an existing read-only Q&A thread and executes it asynchronously.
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

	m.mu.Lock()
	if m.activeQuestions[questionID] {
		m.mu.Unlock()
		return Question{}, ErrQuestionRunning
	}
	m.activeQuestions[questionID] = true
	m.activeQuestionReviews[questionID] = reviewID
	m.mu.Unlock()

	releaseOnErr := true
	defer func() {
		if releaseOnErr {
			m.mu.Lock()
			delete(m.activeQuestions, questionID)
			delete(m.activeQuestionReviews, questionID)
			delete(m.questionCancels, questionID)
			m.mu.Unlock()
		}
	}()

	existing, err := m.GetQuestion(ctx, reviewID, questionID)
	if err != nil {
		return Question{}, err
	}
	if existing.Status == "running" {
		return Question{}, ErrQuestionRunning
	}

	fallbackBackend := existing.Backend
	if fallbackBackend == "" {
		fallbackBackend = m.defaultBackend
	}
	backend, err := NormalizeBackend(req.Backend, fallbackBackend)
	if err != nil {
		return Question{}, err
	}
	model := strings.TrimSpace(req.Model)
	if model == "" && backend == existing.Backend {
		model = existing.Model
	}
	if model == "" && backend == m.defaultBackend {
		model = m.defaultModel
	}

	meta, err := readCommitMeta(ctx, repoKey, existing.TargetSHA)
	if err != nil {
		return Question{}, fmt.Errorf("read commit %s: %w", shortSHA(existing.TargetSHA), err)
	}

	now := time.Now().UTC().Format(time.RFC3339)
	turnID := newTurnID()
	startMsg := fmt.Sprintf("Asking %s follow-up on %s...", backend, formatQuestionTargetLabel(existing.FilePath, existing.Side, existing.Line, existing.TargetShortSHA))

	turn := QuestionTurn{
		ID:        turnID,
		Question:  qText,
		Backend:   backend,
		Model:     model,
		Status:    "running",
		Stage:     "preparing",
		Progress:  []string{startMsg},
		CreatedAt: now,
	}

	updated := m.updateQuestion(repoKey, questionID, func(q *Question) {
		q.Backend = backend
		q.Model = model
		q.Turns = append(q.Turns, turn)
		q.Status = "running"
		q.Stage = "preparing"
		q.Error = ""
		q.Progress = []string{startMsg}
	})
	if updated.ID == "" {
		return Question{}, ErrQuestionNotFound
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
	m.questionCancels[questionID] = cancel
	m.mu.Unlock()
	releaseOnErr = false

	m.emit("agent_question_started", reviewID+":"+questionID)
	m.watcherWG.Add(1)
	go m.executeQuestionTurn(runCtx, cancel, reg, meta, questionID, turnID, false)

	return updated, nil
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

// CancelQuestion cancels an actively running read-only question turn.
func (m *Manager) CancelQuestion(ctx context.Context, reviewID, questionID string) (Question, error) {
	q, err := m.GetQuestion(ctx, reviewID, questionID)
	if err != nil {
		return Question{}, err
	}
	if q.Status != "running" {
		return Question{}, ErrQuestionNotCancellable
	}
	var targetTurnID string
	if n := len(q.Turns); n > 0 && q.Turns[n-1].Status == "running" {
		targetTurnID = q.Turns[n-1].ID
	}
	m.mu.Lock()
	cancel := m.questionCancels[questionID]
	m.mu.Unlock()
	if cancel != nil {
		cancel()
	}
	m.updateQuestion(q.RepoPath, questionID, func(cur *Question) {
		if cur.Status != "running" {
			return
		}
		if n := len(cur.Turns); n > 0 {
			if targetTurnID != "" && cur.Turns[n-1].ID != targetTurnID {
				return
			}
			if cur.Turns[n-1].Status == "running" {
				cur.Stage = "cancelling"
				cur.appendProgress("Cancellation requested...")
				cur.Turns[n-1].Stage = "cancelling"
				cur.Turns[n-1].appendProgress("Cancellation requested...")
			}
		}
	})
	return m.GetQuestion(ctx, reviewID, questionID)
}

// DeleteQuestion deletes a persisted Q&A thread unless it is actively running.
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
	all, _ := m.loadQuestionsLocked(repoKey)
	found := false
	next := make([]Question, 0, len(all))
	for _, q := range all {
		if q.ReviewID == reviewID && q.ID == questionID {
			if q.Status == "running" {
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
			q.Status = status
			q.Stage = status
			q.Error = msg
			q.CompletedAt = now
			q.appendProgress(fmt.Sprintf("Stopped (%s): %s", status, msg))
			if t := findQuestionTurn(q, turnID); t != nil {
				t.Status = status
				t.Stage = status
				t.Error = msg
				t.CompletedAt = now
				t.appendProgress(fmt.Sprintf("Stopped (%s): %s", status, msg))
			}
		})
		evKind := "agent_question_failed"
		if status == "cancelled" {
			evKind = "agent_question_cancelled"
		}
		m.emit(evKind, reg.ID+":"+questionID)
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

	if m.detached != nil && reattached && turn.RunID != "" {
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
		prompt := buildQuestionPrompt(ctx, repoKey, reg, meta, snap, turnID)
		runReq := RunRequest{
			Backend:  turn.Backend,
			Model:    turn.Model,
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
	// so an immediate follow-up or delete never races with ErrQuestionRunning.
	now := time.Now().UTC().Format(time.RFC3339)
	finishAtomically(func(q *Question) {
		q.Status = "succeeded"
		q.Stage = "done"
		q.Error = ""
		q.Answer = answer
		q.CompletedAt = now
		q.appendProgress("Answer ready")
		if t := findQuestionTurn(q, turnID); t != nil {
			t.Status = "succeeded"
			t.Stage = "done"
			t.Error = ""
			t.Answer = answer
			t.CompletedAt = now
			t.appendProgress("Answer ready")
		}
	})
	m.emit("agent_question_completed", reg.ID+":"+questionID)
}

func buildQuestionPrompt(
	ctx context.Context,
	repoDir string,
	reg review.RegisteredReview,
	meta commitMeta,
	q Question,
	activeTurnID string,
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
		fmt.Fprintf(&b, "Follow-up question from reviewer:\n%s\n\n", currentQ)
	} else {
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
	// Keep the most recent 80 Q&A threads per repo.
	if len(list) > 80 {
		list = list[len(list)-80:]
	}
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

func (m *Manager) reattachRunningQuestions() {
	dir := filepath.Join(m.stateDir, "questions")
	entries, err := os.ReadDir(dir)
	if err != nil {
		return
	}
	now := time.Now().UTC().Format(time.RFC3339)

	type pendingQuestionAttach struct {
		reg        review.RegisteredReview
		meta       commitMeta
		questionID string
		turnID     string
	}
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
			var activeTurn *QuestionTurn
			for j := len(q.Turns) - 1; j >= 0; j-- {
				if q.Turns[j].Status == "running" || q.Turns[j].Status == "queued" {
					activeTurn = &q.Turns[j]
					break
				}
			}
			if q.Status != "running" && q.Status != "queued" && activeTurn == nil {
				continue
			}

			resumed := false
			if m.detached != nil && activeTurn != nil && q.ReviewID != "" && q.RepoPath != "" {
				repoKey := filepath.Clean(q.RepoPath)
				if m.canResumeQuestionTurn(*activeTurn) {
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
							turnID:     activeTurn.ID,
						})
						resumed = true
					}
				}
			}
			if resumed {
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
			}
			for j := range q.Turns {
				t := &q.Turns[j]
				if t.Status == "running" || t.Status == "queued" {
					t.Status = "failed"
					t.Stage = "failed"
					t.Error = "agent question stopped before completion"
					t.CompletedAt = now
					t.appendProgress("Stopped before completion")
					changed = true

					wtDir := filepath.Join(m.stateDir, "question-worktrees", t.ID)
					if q.RepoPath != "" {
						m.removeDetachedWorktree(q.RepoPath, wtDir)
					} else {
						_ = os.RemoveAll(wtDir)
					}
					if t.RunID != "" && m.detached != nil {
						_ = os.RemoveAll(m.detached.RunDir(t.RunID))
					}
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

	for _, item := range toAttach {
		cancelCtx, cancel := context.WithCancel(context.Background())
		m.mu.Lock()
		m.questionCancels[item.questionID] = cancel
		m.mu.Unlock()
		m.watcherWG.Add(1)
		go m.executeQuestionTurn(cancelCtx, cancel, item.reg, item.meta, item.questionID, item.turnID, true)
	}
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
