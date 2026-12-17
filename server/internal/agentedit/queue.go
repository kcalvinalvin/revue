package agentedit

import (
	"context"
	"errors"
	"fmt"
	"path/filepath"
	"sort"
	"strings"
	"time"

	"github.com/kcalvinalvin/revue/server/internal/review"
)

var (
	ErrNotQueued    = errors.New("item is no longer queued")
	ErrCommentInUse = errors.New("one or more comments are already queued or running in another edit")
)

// UpdateQueuedEditRequest updates a queued edit job's instruction and/or backend before it starts.
type UpdateQueuedEditRequest struct {
	Instruction string `json:"instruction,omitempty"`
	CommentID   string `json:"commentId,omitempty"`
	Backend     string `json:"backend,omitempty"`
	Model       string `json:"model,omitempty"`
}

// ReorderQueuedEditsRequest moves a queued edit job before beforeJobId (or to the end when beforeJobId is empty).
type ReorderQueuedEditsRequest struct {
	JobID       string `json:"jobId"`
	BeforeJobID string `json:"beforeJobId,omitempty"`
}

// UpdateQueuedTurnRequest updates a queued read-only Q&A turn before it starts.
type UpdateQueuedTurnRequest struct {
	Question string `json:"question,omitempty"`
	Backend  string `json:"backend,omitempty"`
	Model    string `json:"model,omitempty"`
	Effort   string `json:"effort,omitempty"`
}

// ReorderQuestionQueueRequest moves a queued turn or linked edit job within a Q&A thread's queue.
type ReorderQuestionQueueRequest struct {
	ItemKind   string `json:"itemKind"`             // "turn" or "edit"
	ItemID     string `json:"itemId"`
	BeforeKind string `json:"beforeKind,omitempty"` // "turn" or "edit" (empty = move to end)
	BeforeID   string `json:"beforeId,omitempty"`
}

// ReorderQuestionQueueResult returns the updated question and review edit jobs after a thread queue reorder.
type ReorderQuestionQueueResult struct {
	Question Question `json:"question"`
	Jobs     []Job    `json:"jobs"`
}

type queuedThreadRef struct {
	kind        string // "turn" or "edit"
	id          string
	threadOrder int
	createdAt   string
	seq         int
}

func compareQueuedJobOrder(a, b Job) bool {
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

func effectiveTurnOrder(t QuestionTurn, sliceIdx int) int {
	if t.ThreadOrder > 0 {
		return t.ThreadOrder
	}
	return sliceIdx + 1
}

func effectiveJobThreadOrder(j Job) int {
	if j.ThreadOrder > 0 {
		return j.ThreadOrder
	}
	if j.Status == "running" {
		return 1
	}
	return 1_000_000_000
}

func compareQueuedTurnOrder(a QuestionTurn, idxA int, b QuestionTurn, idxB int) bool {
	ao := effectiveTurnOrder(a, idxA)
	bo := effectiveTurnOrder(b, idxB)
	if ao != bo {
		return ao < bo
	}
	if a.CreatedAt != b.CreatedAt {
		return a.CreatedAt < b.CreatedAt
	}
	return idxA < idxB
}

func nextQueueOrderLocked(jobs []Job) int {
	maxOrder := 0
	for _, j := range jobs {
		if j.QueueOrder > maxOrder {
			maxOrder = j.QueueOrder
		}
	}
	return maxOrder + 1
}

func nextThreadOrderLocked(q Question, jobs []Job) int {
	maxOrder := len(q.Turns)
	for i, t := range q.Turns {
		if ord := effectiveTurnOrder(t, i); ord > maxOrder {
			maxOrder = ord
		}
	}
	linkedCount := 0
	for _, j := range jobs {
		if j.SourceQuestionID != q.ID {
			continue
		}
		linkedCount++
		if j.ThreadOrder > maxOrder {
			maxOrder = j.ThreadOrder
		}
	}
	if total := len(q.Turns) + linkedCount; total > maxOrder {
		maxOrder = total
	}
	return maxOrder + 1
}

func populateQueuePositions(jobs []Job) {
	var queuedIdxs []int
	for i := range jobs {
		jobs[i].QueuePosition = 0
		if jobs[i].Status == "queued" {
			queuedIdxs = append(queuedIdxs, i)
		}
	}
	if len(queuedIdxs) == 0 {
		return
	}
	sort.SliceStable(queuedIdxs, func(i, j int) bool {
		return compareQueuedJobOrder(jobs[queuedIdxs[i]], jobs[queuedIdxs[j]])
	})
	for pos, idx := range queuedIdxs {
		jobs[idx].QueuePosition = pos + 1
	}
}

func hasInFlightQuestionTurn(q Question) bool {
	for _, t := range q.Turns {
		if t.Status == "running" || t.Status == "queued" {
			return true
		}
	}
	return q.Status == "running" || q.Status == "queued"
}

func questionHasQueuedTurn(q Question) bool {
	for _, t := range q.Turns {
		if t.Status == "queued" {
			return true
		}
	}
	return false
}

func questionHasRunningTurn(q Question) bool {
	for _, t := range q.Turns {
		if t.Status == "running" {
			return true
		}
	}
	return false
}

func (m *Manager) isEditBlockedByQuestionLocked(job Job, qByID map[string]Question, jobs []Job) bool {
	if job.SourceQuestionID == "" {
		return false
	}
	jobOrder := effectiveJobThreadOrder(job)
	if q, ok := qByID[job.SourceQuestionID]; ok {
		for idx, t := range q.Turns {
			if t.Status != "running" && t.Status != "queued" {
				continue
			}
			if effectiveTurnOrder(t, idx) < jobOrder {
				return true
			}
		}
	}
	for _, other := range jobs {
		if other.ID == job.ID || other.SourceQuestionID != job.SourceQuestionID {
			continue
		}
		if other.Status != "running" && other.Status != "queued" {
			continue
		}
		if effectiveJobThreadOrder(other) < jobOrder {
			return true
		}
	}
	return false
}

func (m *Manager) isTurnBlockedByEditLocked(questionID string, turn QuestionTurn, turnIdx int, jobs []Job) bool {
	if questionID == "" {
		return false
	}
	turnOrder := effectiveTurnOrder(turn, turnIdx)
	for _, j := range jobs {
		if j.SourceQuestionID != questionID {
			continue
		}
		if j.Status != "running" && j.Status != "queued" {
			continue
		}
		if effectiveJobThreadOrder(j) < turnOrder {
			return true
		}
	}
	return false
}

func (m *Manager) hasEligibleQueuedEditLocked(jobs []Job, questions []Question) bool {
	qByID := make(map[string]Question, len(questions))
	for _, q := range questions {
		qByID[q.ID] = q
	}
	for _, j := range jobs {
		if j.Status != "queued" {
			continue
		}
		if !m.isEditBlockedByQuestionLocked(j, qByID, jobs) {
			return true
		}
	}
	return false
}

func (m *Manager) hasInFlightLinkedEditLocked(questionID string, jobs []Job) bool {
	for _, j := range jobs {
		if j.SourceQuestionID == questionID && (j.Status == "running" || j.Status == "queued") {
			return true
		}
	}
	return false
}

// isKnownRecentHeadChainLocked returns true when actualHead is reachable from expectedHead
// exclusively through Revue's own recent succeeded or reverted edit jobs on reviewID.
func isKnownRecentHeadChainLocked(jobs []Job, reviewID, expectedHead, actualHead string) bool {
	if expectedHead == "" || actualHead == "" || expectedHead == actualHead {
		return true
	}
	visited := map[string]bool{expectedHead: true}
	frontier := []string{expectedHead}
	for hop := 0; hop < 16 && len(frontier) > 0; hop++ {
		var next []string
		for _, cur := range frontier {
			for _, j := range jobs {
				if j.ReviewID != reviewID {
					continue
				}
				var candidate string
				switch j.Status {
				case "succeeded":
					if j.OldHeadSHA == cur && j.NewHeadSHA != "" {
						candidate = j.NewHeadSHA
					}
				case "reverted":
					if j.NewHeadSHA == cur && j.OldHeadSHA != "" {
						candidate = j.OldHeadSHA
					}
				}
				if candidate == "" || visited[candidate] {
					continue
				}
				if candidate == actualHead {
					return true
				}
				visited[candidate] = true
				next = append(next, candidate)
			}
		}
		frontier = next
	}
	return false
}

// hasNewHeadMutationLocked returns true if current contains any succeeded or reverted job
// for reviewID whose terminal state wasn't already present in snapshot.
func hasNewHeadMutationLocked(snapshot, current []Job, reviewID string) bool {
	seen := make(map[string]string, len(snapshot))
	for _, j := range snapshot {
		if j.ReviewID == reviewID && (j.Status == "succeeded" || j.Status == "reverted") {
			seen[j.ID] = j.Status + ":" + j.NewHeadSHA
		}
	}
	for _, j := range current {
		if j.ReviewID == reviewID && (j.Status == "succeeded" || j.Status == "reverted") {
			if seen[j.ID] != j.Status+":"+j.NewHeadSHA {
				return true
			}
		}
	}
	return false
}

// remapTargetThroughRecentJobsLocked walks succeeded/reverted edit chains to map an older targetSHA
// to its newest rewritten commit SHA when a queued edit just landed before the client refreshed.
func remapTargetThroughRecentJobsLocked(jobs []Job, reviewID, targetSHA string) string {
	cur := strings.TrimSpace(targetSHA)
	if cur == "" {
		return ""
	}
	ordered := make([]Job, 0, len(jobs))
	for _, j := range jobs {
		if j.ReviewID == reviewID && (j.Status == "succeeded" || j.Status == "reverted") {
			ordered = append(ordered, j)
		}
	}
	sort.SliceStable(ordered, func(i, j int) bool {
		return ordered[i].CreatedAt < ordered[j].CreatedAt
	})
	for hop := 0; hop < 16; hop++ {
		moved := false
		for _, j := range ordered {
			if j.Status == "succeeded" && j.TargetSHA == cur && j.NewCommitSHA != "" && j.NewCommitSHA != cur {
				cur = j.NewCommitSHA
				moved = true
			} else if j.Status == "reverted" && j.NewCommitSHA == cur && j.TargetSHA != "" && j.TargetSHA != cur {
				cur = j.TargetSHA
				moved = true
			}
		}
		if !moved {
			break
		}
	}
	return cur
}

func trimJobsPreservingActive(list []Job, maxLen int) []Job {
	if maxLen <= 0 || len(list) <= maxLen {
		return list
	}
	var active, terminal []Job
	for _, j := range list {
		if j.Status == "running" || j.Status == "queued" {
			active = append(active, j)
		} else {
			terminal = append(terminal, j)
		}
	}
	keepTerminal := maxLen - len(active)
	if keepTerminal < 0 {
		keepTerminal = 0
	}
	if len(terminal) > keepTerminal {
		terminal = terminal[len(terminal)-keepTerminal:]
	}
	// Re-merge in original relative order.
	keep := make(map[string]bool, len(active)+len(terminal))
	for _, j := range active {
		keep[j.ID] = true
	}
	for _, j := range terminal {
		keep[j.ID] = true
	}
	out := make([]Job, 0, len(active)+len(terminal))
	for _, j := range list {
		if keep[j.ID] {
			out = append(out, j)
		}
	}
	return out
}

func trimQuestionsPreservingActive(list []Question, maxLen int) []Question {
	if maxLen <= 0 || len(list) <= maxLen {
		return list
	}
	var active, terminal []Question
	for _, q := range list {
		if hasInFlightQuestionTurn(q) {
			active = append(active, q)
		} else {
			terminal = append(terminal, q)
		}
	}
	keepTerminal := maxLen - len(active)
	if keepTerminal < 0 {
		keepTerminal = 0
	}
	if len(terminal) > keepTerminal {
		terminal = terminal[len(terminal)-keepTerminal:]
	}
	keep := make(map[string]bool, len(active)+len(terminal))
	for _, q := range active {
		keep[q.ID] = true
	}
	for _, q := range terminal {
		keep[q.ID] = true
	}
	out := make([]Question, 0, len(active)+len(terminal))
	for _, q := range list {
		if keep[q.ID] {
			out = append(out, q)
		}
	}
	return out
}

// scheduleAfterEdit drains the next queued edit on repoKey and, when the finished edit
// belonged to a Q&A thread, wakes any queued follow-up turn waiting on that edit.
func (m *Manager) scheduleAfterEdit(repoKey, sourceQuestionID string) {
	if m.isShuttingDown() {
		return
	}
	if sourceQuestionID != "" {
		m.scheduleQuestion(repoKey, sourceQuestionID)
	}
	m.scheduleRepo(repoKey)
	m.scheduleSessions()
}

// scheduleAllPending wakes any queued repos and Q&A threads after startup reattachment.
func (m *Manager) scheduleAllPending(repos map[string]bool, questions map[string]map[string]bool) {
	if m.isShuttingDown() {
		return
	}
	for repoKey, qSet := range questions {
		for qID := range qSet {
			m.scheduleQuestion(repoKey, qID)
		}
	}
	for repoKey := range repos {
		m.scheduleRepo(repoKey)
	}
}

// scheduleRepo atomically promotes the next eligible queued edit job for repoKey into running state.
func (m *Manager) scheduleRepo(repoKey string) {
	if m.isShuttingDown() || repoKey == "" {
		return
	}
	repoKey = filepath.Clean(repoKey)

	m.mu.Lock()
	if m.isShuttingDown() {
		m.mu.Unlock()
		return
	}
	if m.isRepoBusyLocked(repoKey) {
		m.mu.Unlock()
		return
	}
	jobs, _ := m.loadJobsLocked(repoKey)
	questions, _ := m.loadQuestionsLocked(repoKey)
	qByID := make(map[string]Question, len(questions))
	for _, q := range questions {
		qByID[q.ID] = q
	}

	var candidates []int
	for i := range jobs {
		if jobs[i].Status == "queued" {
			candidates = append(candidates, i)
		}
	}
	if len(candidates) == 0 {
		m.mu.Unlock()
		return
	}
	sort.SliceStable(candidates, func(i, j int) bool {
		return compareQueuedJobOrder(jobs[candidates[i]], jobs[candidates[j]])
	})

	chosenIdx := -1
	for _, idx := range candidates {
		if !m.isEditBlockedByQuestionLocked(jobs[idx], qByID, jobs) {
			chosenIdx = idx
			break
		}
	}
	if chosenIdx < 0 {
		m.mu.Unlock()
		return
	}

	now := time.Now().UTC().Format(time.RFC3339)
	j := &jobs[chosenIdx]
	j.Status = "running"
	j.Stage = "preparing"
	j.QueueOrder = 0
	j.UpdatedAt = now
	j.appendProgress(fmt.Sprintf("Starting queued %s edit on %s...", j.Backend, j.TargetShortSHA))
	chosen := *j
	_ = m.saveJobsLocked(repoKey, jobs)

	var (
		runCtx context.Context
		cancel context.CancelFunc
	)
	if m.detached != nil {
		runCtx, cancel = context.WithCancel(context.Background())
	} else {
		runCtx, cancel = context.WithTimeout(context.Background(), m.timeout)
	}
	m.activeRepo[repoKey] = chosen.ID
	m.activeEditReviews[chosen.ID] = chosen.ReviewID
	delete(m.queuedEditReviews, chosen.ID)
	m.cancels[chosen.ID] = cancel
	m.watcherWG.Add(1)
	m.mu.Unlock()

	m.emit("agent_edit_started", chosen.ReviewID+":"+chosen.ID)
	go m.prepareAndExecuteQueuedJob(runCtx, cancel, chosen)
}

func (m *Manager) prepareAndExecuteQueuedJob(ctx context.Context, cancel context.CancelFunc, job Job) {
	repoKey := filepath.Clean(job.RepoPath)

	failPreflight := func(err error, status string) {
		defer m.watcherWG.Done()
		defer cancel()

		msg := err.Error()
		if errors.Is(err, context.Canceled) || errors.Is(ctx.Err(), context.Canceled) {
			status = "cancelled"
			msg = "cancelled by reviewer"
		}
		commentStatus := "failed"
		if status == "cancelled" {
			commentStatus = "open"
		}
		_ = m.reviews.UpdateCommentsStatus(context.Background(), job.ReviewID, job.CommentIDs, commentStatus, job.ID, "", "")

		now := time.Now().UTC().Format(time.RFC3339)
		m.mu.Lock()
		list, _ := m.loadJobsLocked(repoKey)
		for i := range list {
			if list[i].ID == job.ID {
				list[i].Status = status
				list[i].Stage = status
				list[i].QueueOrder = 0
				list[i].Error = msg
				list[i].UpdatedAt = now
				list[i].CompletedAt = now
				list[i].appendProgress(fmt.Sprintf("Stopped (%s): %s", status, msg))
				break
			}
		}
		_ = m.saveJobsLocked(repoKey, list)
		delete(m.cancels, job.ID)
		delete(m.activeEditReviews, job.ID)
		if m.activeRepo[repoKey] == job.ID {
			delete(m.activeRepo, repoKey)
		}
		m.mu.Unlock()

		evKind := "agent_edit_failed"
		if status == "cancelled" {
			evKind = "agent_edit_cancelled"
		}
		m.emit(evKind, job.ReviewID+":"+job.ID)
		m.scheduleAfterEdit(repoKey, job.SourceQuestionID)
	}

	if ctx.Err() != nil {
		failPreflight(ctx.Err(), "cancelled")
		return
	}

	reg, err := m.reviews.ResolveReview(ctx, job.ReviewID)
	if err != nil {
		failPreflight(err, "failed")
		return
	}
	if reg.Branch == "" || reg.Branch == "HEAD" {
		failPreflight(ErrDetachedHead, "failed")
		return
	}

	repoMu := m.repoMutex(repoKey)
	repoMu.Lock()
	headOut, headErr := gitRun(ctx, repoKey, nil, "rev-parse", "--verify", "refs/heads/"+reg.Branch)
	var cleanErr error
	if headErr == nil {
		if wtPath, checkedOut, wtErr := findBranchWorktree(ctx, repoKey, reg.Branch); wtErr != nil {
			cleanErr = fmt.Errorf("inspect worktrees: %w", wtErr)
		} else if checkedOut {
			cleanErr = ensureWorktreeClean(ctx, wtPath)
		}
	}
	repoMu.Unlock()

	if headErr != nil {
		failPreflight(fmt.Errorf("resolve branch %q: %w", reg.Branch, headErr), "failed")
		return
	}
	if cleanErr != nil {
		failPreflight(cleanErr, "failed")
		return
	}
	freshHead := strings.TrimSpace(headOut)

	// Re-resolve targetSHA against current branch HEAD (falling back to TargetCommitKey or Question CommitKey).
	targetSHA := strings.TrimSpace(job.TargetSHA)
	commitKey := strings.TrimSpace(job.TargetCommitKey)
	var srcQ *Question
	if job.SourceQuestionID != "" {
		if q, qErr := m.GetQuestion(ctx, job.ReviewID, job.SourceQuestionID); qErr == nil {
			srcQ = &q
			if commitKey == "" {
				commitKey = strings.TrimSpace(q.CommitKey)
			}
			if targetSHA == "" {
				targetSHA = strings.TrimSpace(q.TargetSHA)
			}
		}
	}

	resolvedSHA := ""
	if targetSHA != "" {
		if sha, err := gitRun(ctx, repoKey, nil, "rev-parse", "--verify", targetSHA+"^{commit}"); err == nil {
			sha = strings.TrimSpace(sha)
			if _, ancErr := gitRun(ctx, repoKey, nil, "merge-base", "--is-ancestor", sha, freshHead); ancErr == nil {
				resolvedSHA = sha
			}
		}
	}
	if resolvedSHA == "" && commitKey != "" {
		resolvedSHA = resolveBranchCommitByKey(ctx, repoKey, reg.BaseRef, freshHead, commitKey)
	}
	if resolvedSHA == "" && srcQ != nil && srcQ.TargetSHA != "" {
		if sha, err := gitRun(ctx, repoKey, nil, "rev-parse", "--verify", srcQ.TargetSHA+"^{commit}"); err == nil {
			sha = strings.TrimSpace(sha)
			if _, ancErr := gitRun(ctx, repoKey, nil, "merge-base", "--is-ancestor", sha, freshHead); ancErr == nil {
				resolvedSHA = sha
			}
		}
	}
	if resolvedSHA == "" {
		failPreflight(review.ErrCommitNotInBranch, "failed")
		return
	}
	targetSHA = resolvedSHA

	meta, err := readCommitMeta(ctx, repoKey, targetSHA)
	if err != nil {
		failPreflight(err, "failed")
		return
	}
	if len(meta.Parents) > 1 {
		failPreflight(ErrMergeCommitTarget, "failed")
		return
	}
	if mergesOut, err := gitRun(ctx, repoKey, nil, "rev-list", "--merges", targetSHA+".."+freshHead); err == nil && strings.TrimSpace(mergesOut) != "" {
		failPreflight(ErrMergeCommitInRange, "failed")
		return
	}

	freshKey, _ := review.ComputeCommitKey(ctx, repoKey, targetSHA)

	// Refresh Q&A context and prior fixes from the latest thread state right before executing.
	var questionContext []QuestionContextTurn
	var priorFixes []PriorFixSummary
	if srcQ != nil {
		questionContext = extractQuestionContextTurns(*srcQ)
		priorFixes = m.loadPriorFixesForQuestion(repoKey, job.ReviewID, *srcQ)
		if !job.ExplicitInstruction && len(questionContext) == 0 {
			failPreflight(errors.New("prior Q&A turn did not produce an answer"), "failed")
			return
		}
	}

	if ctx.Err() != nil {
		failPreflight(ctx.Err(), "cancelled")
		return
	}

	// Sync persisted job metadata and comments to the fresh commit & HEAD before launching worker.
	updatedJob := m.updateJob(repoKey, job.ID, func(j *Job) {
		j.OldHeadSHA = freshHead
		j.TargetSHA = targetSHA
		j.TargetShortSHA = shortSHA(targetSHA)
		j.TargetSubject = meta.Subject
		if freshKey != "" {
			j.TargetCommitKey = freshKey
		}
		if srcQ != nil {
			j.QuestionContext = questionContext
			j.PriorFixes = priorFixes
		}
		for i := range j.Comments {
			j.Comments[i].CommitSHA = targetSHA
			if freshKey != "" {
				j.Comments[i].CommitKey = freshKey
			}
		}
	})
	if updatedJob.ID != "" {
		job = updatedJob
	}
	_ = m.reviews.UpdateCommentsStatus(context.Background(), job.ReviewID, job.CommentIDs, "running", job.ID, targetSHA, freshKey)

	// Hand off to executeJob (which owns watcherWG.Done(), cancel(), releaseActive(), and next scheduling).
	m.executeJob(ctx, cancel, reg, meta, job, false)
}

// scheduleQuestion atomically promotes the next eligible queued turn in questionID to running.
func (m *Manager) scheduleQuestion(repoKey, questionID string) {
	if m.isShuttingDown() || repoKey == "" || questionID == "" {
		return
	}
	repoKey = filepath.Clean(repoKey)

	m.mu.Lock()
	if m.isShuttingDown() {
		m.mu.Unlock()
		return
	}
	if m.activeQuestions[questionID] {
		m.mu.Unlock()
		return
	}
	questions, _ := m.loadQuestionsLocked(repoKey)
	qIdx := -1
	for i := range questions {
		if questions[i].ID == questionID {
			qIdx = i
			break
		}
	}
	if qIdx < 0 {
		m.mu.Unlock()
		return
	}
	q := &questions[qIdx]

	turnIdx := -1
	for i := range q.Turns {
		if q.Turns[i].Status != "queued" {
			continue
		}
		if turnIdx < 0 || compareQueuedTurnOrder(q.Turns[i], i, q.Turns[turnIdx], turnIdx) {
			turnIdx = i
		}
	}
	if turnIdx < 0 {
		m.mu.Unlock()
		return
	}

	jobs, _ := m.loadJobsLocked(repoKey)
	if m.isTurnBlockedByEditLocked(questionID, q.Turns[turnIdx], turnIdx, jobs) {
		if q.Status != "queued" {
			q.Status = "queued"
			q.Stage = "queued"
			q.UpdatedAt = time.Now().UTC().Format(time.RFC3339)
			_ = m.saveQuestionsLocked(repoKey, questions)
		}
		m.mu.Unlock()
		return
	}

	now := time.Now().UTC().Format(time.RFC3339)
	t := &q.Turns[turnIdx]
	startMsg := fmt.Sprintf("Asking %s follow-up on %s...", t.Backend, formatQuestionTargetLabel(q.FilePath, q.Side, q.Line, q.TargetShortSHA))
	t.Status = "running"
	t.Stage = "preparing"
	t.Error = ""
	t.Progress = []string{startMsg}

	q.Backend = t.Backend
	q.Model = t.Model
	q.Effort = t.Effort
	q.Status = "running"
	q.Stage = "preparing"
	q.Error = ""
	q.Progress = []string{startMsg}
	q.UpdatedAt = now

	reviewID := q.ReviewID
	turnID := t.ID
	_ = m.saveQuestionsLocked(repoKey, questions)

	var (
		runCtx context.Context
		cancel context.CancelFunc
	)
	if m.detached != nil {
		runCtx, cancel = context.WithCancel(context.Background())
	} else {
		runCtx, cancel = context.WithTimeout(context.Background(), m.timeout)
	}
	m.activeQuestions[questionID] = true
	m.activeQuestionReviews[questionID] = reviewID
	m.questionCancels[questionID] = cancel
	delete(m.queuedTurnReviews, turnID)
	m.watcherWG.Add(1)
	m.mu.Unlock()

	m.emit("agent_question_started", reviewID+":"+questionID)
	go m.prepareAndExecuteQueuedQuestionTurn(runCtx, cancel, repoKey, reviewID, questionID, turnID)
}

func (m *Manager) prepareAndExecuteQueuedQuestionTurn(
	ctx context.Context,
	cancel context.CancelFunc,
	repoKey, reviewID, questionID, turnID string,
) {
	failPreflight := func(err error, status string) {
		defer m.watcherWG.Done()
		defer cancel()

		msg := err.Error()
		if errors.Is(err, context.Canceled) || errors.Is(ctx.Err(), context.Canceled) {
			status = "cancelled"
			msg = "cancelled by reviewer"
		}
		now := time.Now().UTC().Format(time.RFC3339)
		m.mu.Lock()
		list, _ := m.loadQuestionsLocked(repoKey)
		for i := range list {
			if list[i].ID == questionID {
				q := &list[i]
				if t := findQuestionTurn(q, turnID); t != nil {
					t.Status = status
					t.Stage = status
					t.Error = msg
					t.CompletedAt = now
					t.appendProgress(fmt.Sprintf("Stopped (%s): %s", status, msg))
				}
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
				q.UpdatedAt = now
				q.appendProgress(fmt.Sprintf("Stopped (%s): %s", status, msg))
				break
			}
		}
		_ = m.saveQuestionsLocked(repoKey, list)
		delete(m.questionCancels, questionID)
		delete(m.activeQuestions, questionID)
		delete(m.activeQuestionReviews, questionID)
		m.mu.Unlock()

		evKind := "agent_question_failed"
		if status == "cancelled" {
			evKind = "agent_question_cancelled"
		}
		m.emit(evKind, reviewID+":"+questionID)
		m.scheduleQuestion(repoKey, questionID)
		m.scheduleRepo(repoKey)
	}

	if ctx.Err() != nil {
		failPreflight(ctx.Err(), "cancelled")
		return
	}

	reg, err := m.reviews.ResolveReview(ctx, reviewID)
	if err != nil {
		failPreflight(err, "failed")
		return
	}
	snap, err := m.GetQuestion(ctx, reviewID, questionID)
	if err != nil {
		failPreflight(err, "failed")
		return
	}
	targetSHA := strings.TrimSpace(snap.TargetSHA)
	// If a crash-reconciled or external edit moved the branch commit, re-resolve via CommitKey.
	if reg.Branch != "" && reg.Branch != "HEAD" {
		if freshHeadOut, headErr := gitRun(ctx, repoKey, nil, "rev-parse", "--verify", "refs/heads/"+reg.Branch); headErr == nil {
			freshHead := strings.TrimSpace(freshHeadOut)
			onBranch := false
			if targetSHA != "" {
				if sha, err := gitRun(ctx, repoKey, nil, "rev-parse", "--verify", targetSHA+"^{commit}"); err == nil {
					sha = strings.TrimSpace(sha)
					if _, ancErr := gitRun(ctx, repoKey, nil, "merge-base", "--is-ancestor", sha, freshHead); ancErr == nil {
						targetSHA = sha
						onBranch = true
					}
				}
			}
			if !onBranch && freshHead != "" {
				key := strings.TrimSpace(snap.CommitKey)
				if key == "" && targetSHA != "" {
					key, _ = review.ComputeCommitKey(ctx, repoKey, targetSHA)
				}
				if key != "" {
					if remapped := resolveBranchCommitByKey(ctx, repoKey, reg.BaseRef, freshHead, key); remapped != "" {
						targetSHA = remapped
					}
				}
			}
		}
	}
	meta, err := readCommitMeta(ctx, repoKey, targetSHA)
	if err != nil {
		failPreflight(fmt.Errorf("read commit %s: %w", shortSHA(targetSHA), err), "failed")
		return
	}
	if targetSHA != snap.TargetSHA {
		freshKey, _ := review.ComputeCommitKey(ctx, repoKey, targetSHA)
		m.updateQuestion(repoKey, questionID, func(q *Question) {
			q.TargetSHA = targetSHA
			q.TargetShortSHA = shortSHA(targetSHA)
			if meta.Subject != "" {
				q.TargetSubject = meta.Subject
			}
			if freshKey != "" {
				q.CommitKey = freshKey
			}
		})
	}

	// Hand off to executeQuestionTurn (owns watcherWG.Done(), cancel(), releaseActive(), and next scheduling).
	m.executeQuestionTurn(ctx, cancel, reg, meta, questionID, turnID, false)
}

// remapQueuedJobsForCommit updates queued edit jobs (and their embedded comments) anchored to (oldSHA, oldKey)
// so chained edits automatically target the rewritten commit when earlier edits land or revert.
func (m *Manager) remapQueuedJobsForCommit(repoKey, reviewID, oldSHA, oldKey, newSHA, newKey, newSubject string) {
	if oldSHA == "" || newSHA == "" || (oldSHA == newSHA && oldKey == newKey && newSubject == "") {
		return
	}
	m.mu.Lock()
	defer m.mu.Unlock()

	list, err := m.loadJobsLocked(repoKey)
	if err != nil || len(list) == 0 {
		return
	}
	changed := false
	for i := range list {
		j := &list[i]
		if j.ReviewID != reviewID || j.Status != "queued" {
			continue
		}
		if j.TargetSHA != oldSHA && (oldKey == "" || j.TargetCommitKey != oldKey) {
			continue
		}
		j.TargetSHA = newSHA
		j.TargetShortSHA = shortSHA(newSHA)
		if newKey != "" {
			j.TargetCommitKey = newKey
		}
		if strings.TrimSpace(newSubject) != "" {
			j.TargetSubject = strings.TrimSpace(newSubject)
		}
		for cIdx := range j.Comments {
			j.Comments[cIdx].CommitSHA = newSHA
			if newKey != "" {
				j.Comments[cIdx].CommitKey = newKey
			}
		}
		changed = true
	}
	if changed {
		_ = m.saveJobsLocked(repoKey, list)
	}
}

// EditQueuedJob updates a queued edit job's instruction and/or agent backend.
// Fails with ErrNotQueued once the job has started running or reached a terminal state.
func (m *Manager) EditQueuedJob(ctx context.Context, reviewID, jobID string, req UpdateQueuedEditRequest) (Job, error) {
	reg, err := m.reviews.ResolveReview(ctx, reviewID)
	if err != nil {
		return Job{}, err
	}
	repoKey := filepath.Clean(reg.RepoPath)

	newInstr := strings.TrimSpace(req.Instruction)
	hasInstr := newInstr != ""
	hasBackend := strings.TrimSpace(req.Backend) != ""
	hasModel := strings.TrimSpace(req.Model) != ""
	if !hasInstr && !hasBackend && !hasModel {
		return Job{}, fmt.Errorf("provide instruction, backend, or model to update")
	}

	var normBackend string
	if hasBackend {
		normBackend, err = NormalizeBackend(req.Backend, m.defaultBackend)
		if err != nil {
			return Job{}, err
		}
		if IsReadOnlyBackend(normBackend) {
			return Job{}, fmt.Errorf("backend %q is read-only and only supports Ask AI questions", normBackend)
		}
	}

	var commentIDToSync string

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
	if j.Status != "queued" {
		m.mu.Unlock()
		return Job{}, ErrNotQueued
	}
	if hasBackend {
		j.Backend = normBackend
		if !hasModel {
			if normBackend == m.defaultBackend {
				j.Model = m.defaultModel
			} else {
				j.Model = ""
			}
		}
	}
	if hasModel {
		j.Model = strings.TrimSpace(req.Model)
	}
	if hasInstr {
		targetCommentIdx := -1
		if cid := strings.TrimSpace(req.CommentID); cid != "" {
			for cIdx := range j.Comments {
				if j.Comments[cIdx].ID == cid {
					targetCommentIdx = cIdx
					break
				}
			}
			if targetCommentIdx < 0 {
				m.mu.Unlock()
				return Job{}, review.ErrCommentNotFound
			}
		} else if len(j.Comments) == 1 {
			targetCommentIdx = 0
		} else {
			m.mu.Unlock()
			return Job{}, fmt.Errorf("commentId is required when editing a multi-comment queued job")
		}
		j.Comments[targetCommentIdx].Body = newInstr
		j.ExplicitInstruction = true
		commentIDToSync = j.Comments[targetCommentIdx].ID
	}
	j.UpdatedAt = time.Now().UTC().Format(time.RFC3339)
	if err := m.saveJobsLocked(repoKey, list); err != nil {
		m.mu.Unlock()
		return Job{}, err
	}
	populateQueuePositions(list)
	updated := list[idx]
	m.mu.Unlock()

	if commentIDToSync != "" {
		_, _ = m.reviews.UpdateCommentBody(context.Background(), reviewID, commentIDToSync, newInstr)
	}
	m.emit("agent_edit_updated", reviewID+":"+jobID)
	return updated, nil
}

// ReorderQueuedJobs moves req.JobID before req.BeforeJobID (or to the end when BeforeJobID is empty)
// within the repository's queued edit jobs. Fails with ErrNotQueued if either job is no longer queued.
func (m *Manager) ReorderQueuedJobs(ctx context.Context, reviewID string, req ReorderQueuedEditsRequest) ([]Job, error) {
	reg, err := m.reviews.ResolveReview(ctx, reviewID)
	if err != nil {
		return nil, err
	}
	repoKey := filepath.Clean(reg.RepoPath)
	jobID := strings.TrimSpace(req.JobID)
	beforeID := strings.TrimSpace(req.BeforeJobID)
	if jobID == "" {
		return nil, fmt.Errorf("jobId is required")
	}

	m.mu.Lock()
	list, _ := m.loadJobsLocked(repoKey)
	var queuedIdxs []int
	for i := range list {
		if list[i].Status == "queued" {
			queuedIdxs = append(queuedIdxs, i)
		}
	}
	sort.SliceStable(queuedIdxs, func(i, j int) bool {
		return compareQueuedJobOrder(list[queuedIdxs[i]], list[queuedIdxs[j]])
	})

	fromPos := -1
	for pos, idx := range queuedIdxs {
		if list[idx].ID == jobID && list[idx].ReviewID == reviewID {
			fromPos = pos
			break
		}
	}
	if fromPos < 0 {
		m.mu.Unlock()
		return nil, ErrNotQueued
	}
	if beforeID == jobID {
		m.mu.Unlock()
		return m.ListJobs(ctx, reviewID)
	}

	movedIdx := queuedIdxs[fromPos]
	without := make([]int, 0, len(queuedIdxs)-1)
	without = append(without, queuedIdxs[:fromPos]...)
	without = append(without, queuedIdxs[fromPos+1:]...)

	insertPos := len(without)
	if beforeID != "" {
		foundBefore := false
		for pos, idx := range without {
			if list[idx].ID == beforeID && list[idx].ReviewID == reviewID {
				insertPos = pos
				foundBefore = true
				break
			}
		}
		if !foundBefore {
			m.mu.Unlock()
			return nil, ErrNotQueued
		}
	}

	reordered := make([]int, 0, len(queuedIdxs))
	reordered = append(reordered, without[:insertPos]...)
	reordered = append(reordered, movedIdx)
	reordered = append(reordered, without[insertPos:]...)

	now := time.Now().UTC().Format(time.RFC3339)
	// Preserve per-question ThreadOrder monotonicity if multiple queued jobs share a SourceQuestionID.
	byQuestion := make(map[string][]int)
	for pos, idx := range reordered {
		list[idx].QueueOrder = pos + 1
		list[idx].UpdatedAt = now
		if qid := list[idx].SourceQuestionID; qid != "" {
			byQuestion[qid] = append(byQuestion[qid], idx)
		}
	}
	for _, qJobIdxs := range byQuestion {
		if len(qJobIdxs) < 2 {
			continue
		}
		orders := make([]int, 0, len(qJobIdxs))
		for _, idx := range qJobIdxs {
			orders = append(orders, effectiveJobThreadOrder(list[idx]))
		}
		sort.Ints(orders)
		for i, idx := range qJobIdxs {
			list[idx].ThreadOrder = orders[i]
		}
	}

	if err := m.saveJobsLocked(repoKey, list); err != nil {
		m.mu.Unlock()
		return nil, err
	}
	m.mu.Unlock()

	m.emit("agent_edit_reordered", reviewID+":"+jobID)
	m.scheduleRepo(repoKey)
	return m.ListJobs(ctx, reviewID)
}

// EditQueuedQuestionTurn updates the text/backend/model/effort of a queued Q&A turn before it starts running.
func (m *Manager) EditQueuedQuestionTurn(ctx context.Context, reviewID, questionID, turnID string, req UpdateQueuedTurnRequest) (Question, error) {
	reg, err := m.reviews.ResolveReview(ctx, reviewID)
	if err != nil {
		return Question{}, err
	}
	repoKey := filepath.Clean(reg.RepoPath)

	newQ := strings.TrimSpace(req.Question)
	hasQ := newQ != ""
	hasBackend := strings.TrimSpace(req.Backend) != ""
	hasModel := strings.TrimSpace(req.Model) != ""
	hasEffort := strings.TrimSpace(req.Effort) != ""
	if !hasQ && !hasBackend && !hasModel && !hasEffort {
		return Question{}, fmt.Errorf("provide question, backend, model, or effort to update")
	}

	var normBackend string
	if hasBackend {
		normBackend, err = NormalizeBackend(req.Backend, m.defaultBackend)
		if err != nil {
			return Question{}, err
		}
	}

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
	q := &list[qIdx]
	t := findQuestionTurn(q, turnID)
	if t == nil {
		m.mu.Unlock()
		return Question{}, ErrNotQueued
	}
	if t.Status != "queued" {
		m.mu.Unlock()
		return Question{}, ErrNotQueued
	}
	targetBackend := t.Backend
	if hasBackend {
		targetBackend = normBackend
	}
	backendChanged := targetBackend != t.Backend
	rawModel := t.Model
	if hasModel {
		rawModel = strings.TrimSpace(req.Model)
	} else if backendChanged {
		rawModel = ""
	}
	rawEffort := t.Effort
	if hasEffort {
		rawEffort = strings.TrimSpace(req.Effort)
	} else if backendChanged {
		rawEffort = ""
	}
	if hasBackend || hasModel || hasEffort {
		resolvedModel, resolvedEffort, resolveErr := m.resolveQuestionModelAndEffort(
			targetBackend,
			rawModel,
			rawEffort,
			t.Model,
			t.Effort,
			!backendChanged,
		)
		if resolveErr != nil {
			m.mu.Unlock()
			return Question{}, resolveErr
		}
		t.Backend = targetBackend
		t.Model = resolvedModel
		t.Effort = resolvedEffort
	}
	if hasQ {
		t.Question = newQ
	}
	q.UpdatedAt = time.Now().UTC().Format(time.RFC3339)
	updated := *q
	if err := m.saveQuestionsLocked(repoKey, list); err != nil {
		m.mu.Unlock()
		return Question{}, err
	}
	m.mu.Unlock()

	m.emit("agent_question_updated", reviewID+":"+questionID)
	return updated, nil
}

// CancelQuestionTurn removes a queued Q&A turn before it starts, or cancels it if currently running.
func (m *Manager) CancelQuestionTurn(ctx context.Context, reviewID, questionID, turnID string) (Question, error) {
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
	q := &list[qIdx]
	tIdx := -1
	for i := range q.Turns {
		if q.Turns[i].ID == turnID {
			tIdx = i
			break
		}
	}
	if tIdx < 0 {
		m.mu.Unlock()
		return Question{}, ErrQuestionNotCancellable
	}

	if q.Turns[tIdx].Status == "running" {
		m.mu.Unlock()
		return m.CancelQuestion(ctx, reviewID, questionID)
	}
	if q.Turns[tIdx].Status != "queued" {
		m.mu.Unlock()
		return Question{}, ErrNotQueued
	}

	// Remove the never-started queued turn cleanly (like T3 Code queue cancel).
	q.Turns = append(q.Turns[:tIdx], q.Turns[tIdx+1:]...)
	delete(m.queuedTurnReviews, turnID)
	recomputeQuestionStatusFromTurns(q)
	q.UpdatedAt = time.Now().UTC().Format(time.RFC3339)
	updated := *q
	if err := m.saveQuestionsLocked(repoKey, list); err != nil {
		m.mu.Unlock()
		return Question{}, err
	}
	m.mu.Unlock()

	m.emit("agent_question_updated", reviewID+":"+questionID)
	// Removing a queued turn may immediately unblock a queued Fix job or another turn.
	m.scheduleQuestion(repoKey, questionID)
	m.scheduleRepo(repoKey)
	return updated, nil
}

func recomputeQuestionStatusFromTurns(q *Question) {
	if questionHasRunningTurn(*q) {
		q.Status = "running"
		return
	}
	if questionHasQueuedTurn(*q) {
		q.Status = "queued"
		q.Stage = "queued"
		return
	}
	for i := len(q.Turns) - 1; i >= 0; i-- {
		t := q.Turns[i]
		q.Status = t.Status
		q.Stage = t.Stage
		q.Error = t.Error
		q.CompletedAt = t.CompletedAt
		return
	}
	q.Status = "cancelled"
	q.Stage = "cancelled"
	q.CompletedAt = time.Now().UTC().Format(time.RFC3339)
}

// ReorderQuestionQueue reorders queued Ask turns and queued linked Fix jobs within one Q&A thread.
func (m *Manager) ReorderQuestionQueue(ctx context.Context, reviewID, questionID string, req ReorderQuestionQueueRequest) (ReorderQuestionQueueResult, error) {
	reg, err := m.reviews.ResolveReview(ctx, reviewID)
	if err != nil {
		return ReorderQuestionQueueResult{}, err
	}
	repoKey := filepath.Clean(reg.RepoPath)

	itemKind := strings.ToLower(strings.TrimSpace(req.ItemKind))
	itemID := strings.TrimSpace(req.ItemID)
	beforeKind := strings.ToLower(strings.TrimSpace(req.BeforeKind))
	beforeID := strings.TrimSpace(req.BeforeID)
	if (itemKind != "turn" && itemKind != "edit") || itemID == "" {
		return ReorderQuestionQueueResult{}, fmt.Errorf("itemKind ('turn' or 'edit') and itemId are required")
	}
	if beforeID != "" && beforeKind != "turn" && beforeKind != "edit" {
		return ReorderQuestionQueueResult{}, fmt.Errorf("beforeKind must be 'turn' or 'edit' when beforeId is set")
	}

	m.mu.Lock()
	questions, _ := m.loadQuestionsLocked(repoKey)
	qIdx := -1
	for i := range questions {
		if questions[i].ReviewID == reviewID && questions[i].ID == questionID {
			qIdx = i
			break
		}
	}
	if qIdx < 0 {
		m.mu.Unlock()
		return ReorderQuestionQueueResult{}, ErrQuestionNotFound
	}
	q := &questions[qIdx]
	jobs, _ := m.loadJobsLocked(repoKey)

	var refs []queuedThreadRef
	for i, t := range q.Turns {
		if t.Status == "queued" {
			refs = append(refs, queuedThreadRef{
				kind:        "turn",
				id:          t.ID,
				threadOrder: effectiveTurnOrder(t, i),
				createdAt:   t.CreatedAt,
				seq:         i,
			})
		}
	}
	for i, j := range jobs {
		if j.ReviewID == reviewID && j.SourceQuestionID == questionID && j.Status == "queued" {
			refs = append(refs, queuedThreadRef{
				kind:        "edit",
				id:          j.ID,
				threadOrder: effectiveJobThreadOrder(j),
				createdAt:   j.CreatedAt,
				seq:         1000 + i,
			})
		}
	}
	sort.SliceStable(refs, func(i, j int) bool {
		if refs[i].threadOrder != refs[j].threadOrder {
			return refs[i].threadOrder < refs[j].threadOrder
		}
		if refs[i].createdAt != refs[j].createdAt {
			return refs[i].createdAt < refs[j].createdAt
		}
		return refs[i].seq < refs[j].seq
	})

	fromPos := -1
	for pos, r := range refs {
		if r.kind == itemKind && r.id == itemID {
			fromPos = pos
			break
		}
	}
	if fromPos < 0 {
		m.mu.Unlock()
		return ReorderQuestionQueueResult{}, ErrNotQueued
	}
	if beforeKind == itemKind && beforeID == itemID {
		updatedQ := *q
		m.mu.Unlock()
		jobList, _ := m.ListJobs(ctx, reviewID)
		return ReorderQuestionQueueResult{Question: updatedQ, Jobs: jobList}, nil
	}

	moved := refs[fromPos]
	without := make([]queuedThreadRef, 0, len(refs)-1)
	without = append(without, refs[:fromPos]...)
	without = append(without, refs[fromPos+1:]...)

	insertPos := len(without)
	if beforeID != "" {
		found := false
		for pos, r := range without {
			if r.kind == beforeKind && r.id == beforeID {
				insertPos = pos
				found = true
				break
			}
		}
		if !found {
			m.mu.Unlock()
			return ReorderQuestionQueueResult{}, ErrNotQueued
		}
	}

	reordered := make([]queuedThreadRef, 0, len(refs))
	reordered = append(reordered, without[:insertPos]...)
	reordered = append(reordered, moved)
	reordered = append(reordered, without[insertPos:]...)

	// Assign strictly increasing ThreadOrders strictly greater than any non-queued item in this thread.
	baseOrder := 0
	for i, t := range q.Turns {
		if t.Status != "queued" {
			if ord := effectiveTurnOrder(t, i); ord > baseOrder {
				baseOrder = ord
			}
		}
	}
	for _, j := range jobs {
		if j.SourceQuestionID == questionID && j.Status != "queued" && j.ThreadOrder > baseOrder {
			baseOrder = j.ThreadOrder
		}
	}

	// Collect existing QueueOrders of queued linked edits so their relative repo queue order tracks the thread order.
	var linkedEditQueueOrders []int
	nextOrder := nextQueueOrderLocked(jobs)
	for _, r := range refs {
		if r.kind == "edit" {
			for jIdx := range jobs {
				if jobs[jIdx].ID == r.id {
					if jobs[jIdx].QueueOrder <= 0 {
						jobs[jIdx].QueueOrder = nextOrder
						nextOrder++
					}
					linkedEditQueueOrders = append(linkedEditQueueOrders, jobs[jIdx].QueueOrder)
					break
				}
			}
		}
	}
	sort.Ints(linkedEditQueueOrders)

	now := time.Now().UTC().Format(time.RFC3339)
	editSlot := 0
	jobsChanged := false
	for i, r := range reordered {
		newOrd := baseOrder + i + 1
		if r.kind == "turn" {
			if t := findQuestionTurn(q, r.id); t != nil {
				t.ThreadOrder = newOrd
			}
		} else {
			for jIdx := range jobs {
				if jobs[jIdx].ID == r.id {
					jobs[jIdx].ThreadOrder = newOrd
					if editSlot < len(linkedEditQueueOrders) && linkedEditQueueOrders[editSlot] > 0 {
						jobs[jIdx].QueueOrder = linkedEditQueueOrders[editSlot]
					}
					jobs[jIdx].UpdatedAt = now
					editSlot++
					jobsChanged = true
					break
				}
			}
		}
	}

	// Reorder queued turns inside q.Turns to match their new execution order (keeping non-queued turns in place).
	nonQueuedTurns := make([]QuestionTurn, 0, len(q.Turns))
	queuedTurnByID := make(map[string]QuestionTurn)
	for _, t := range q.Turns {
		if t.Status == "queued" {
			queuedTurnByID[t.ID] = t
		} else {
			nonQueuedTurns = append(nonQueuedTurns, t)
		}
	}
	for _, r := range reordered {
		if r.kind == "turn" {
			if t, ok := queuedTurnByID[r.id]; ok {
				nonQueuedTurns = append(nonQueuedTurns, t)
			}
		}
	}
	q.Turns = nonQueuedTurns
	q.UpdatedAt = now
	updatedQ := *q

	if err := m.saveQuestionsLocked(repoKey, questions); err != nil {
		m.mu.Unlock()
		return ReorderQuestionQueueResult{}, err
	}
	if jobsChanged {
		if err := m.saveJobsLocked(repoKey, jobs); err != nil {
			m.mu.Unlock()
			return ReorderQuestionQueueResult{}, err
		}
	}
	m.mu.Unlock()

	m.emit("agent_question_updated", reviewID+":"+questionID)
	if jobsChanged {
		m.emit("agent_edit_reordered", reviewID+":"+questionID)
	}

	// Reordering may have immediately unblocked a turn (moved before a blocked edit) or an edit (moved before a queued turn).
	m.scheduleQuestion(repoKey, questionID)
	m.scheduleRepo(repoKey)

	freshQ, qErr := m.GetQuestion(ctx, reviewID, questionID)
	if qErr == nil {
		updatedQ = freshQ
	}
	jobList, _ := m.ListJobs(ctx, reviewID)
	return ReorderQuestionQueueResult{
		Question: updatedQ,
		Jobs:     jobList,
	}, nil
}
