package review

import (
	"context"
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
	ErrInvalidQueueAction = errors.New("invalid review queue action")
	ErrEmptyReviewID      = errors.New("reviewId is required")
)

// ReviewQueueState is the durable, server-authoritative Review Queue state persisted in
// <stateDir>/review_queue.json so mobile clients and the server CLI always show identical
// #1, #2, ... Review Queue numbering.
type ReviewQueueState struct {
	Version               int64             `json:"version"`
	OrderedIDs            []string          `json:"orderedIds"`
	PinnedIDs             []string          `json:"pinnedIds"`
	DismissedFromQueueIDs []string          `json:"dismissedFromQueueIds"`
	SettledHeadByID       map[string]string `json:"settledHeadById"`
}

// ReviewQueueActionRequest describes one atomic mutation to the server Review Queue.
type ReviewQueueActionRequest struct {
	Action          string   `json:"action"` // enqueue, dequeue, move, move_to_top, settle, reopen
	ReviewID        string   `json:"reviewId"`
	AtTop           bool     `json:"atTop,omitempty"`           // used by enqueue and reopen
	Delta           int      `json:"delta,omitempty"`           // used by move (-1 up, +1 down)
	HeadSHA         string   `json:"headSha,omitempty"`         // optional for settle; resolved from git if empty
	CurrentQueueIDs []string `json:"currentQueueIds,omitempty"` // optional visible queue snapshot from caller
}

// EmptyReviewQueueState returns a normalized empty ReviewQueueState with Version 0 (uninitialized).
func EmptyReviewQueueState() ReviewQueueState {
	return ReviewQueueState{
		Version:               0,
		OrderedIDs:            []string{},
		PinnedIDs:             []string{},
		DismissedFromQueueIDs: []string{},
		SettledHeadByID:       map[string]string{},
	}
}

// IsEmpty reports whether the queue state carries any explicit ordering, pins, dismissals, or settlements.
func (s ReviewQueueState) IsEmpty() bool {
	return len(s.OrderedIDs) == 0 &&
		len(s.PinnedIDs) == 0 &&
		len(s.DismissedFromQueueIDs) == 0 &&
		len(s.SettledHeadByID) == 0
}

// NormalizeReviewQueueState deduplicates, trims, and sorts set fields so persisted JSON and
// equality checks are deterministic.
func NormalizeReviewQueueState(st ReviewQueueState) ReviewQueueState {
	ordered := deduplicateTrimmedIDs(st.OrderedIDs)
	pinned := deduplicateTrimmedIDs(st.PinnedIDs)
	sort.Strings(pinned)
	dismissed := deduplicateTrimmedIDs(st.DismissedFromQueueIDs)
	sort.Strings(dismissed)
	settled := make(map[string]string, len(st.SettledHeadByID))
	for k, v := range st.SettledHeadByID {
		id := strings.TrimSpace(k)
		if id == "" {
			continue
		}
		settled[id] = strings.TrimSpace(v)
	}
	version := st.Version
	if version < 0 {
		version = 0
	}
	return ReviewQueueState{
		Version:               version,
		OrderedIDs:            ordered,
		PinnedIDs:             pinned,
		DismissedFromQueueIDs: dismissed,
		SettledHeadByID:       settled,
	}
}

// HasRunningAgents reports whether any agent edit or question is actively running on r.
func (r ReviewSummary) HasRunningAgents() bool {
	return r.RunningEdits > 0 || r.RunningQuestions > 0
}

// HasQueuedAgents reports whether any agent edit or question is queued on r.
func (r ReviewSummary) HasQueuedAgents() bool {
	return r.QueuedEdits > 0 || r.QueuedQuestions > 0
}

// HasActiveOrQueuedAgents reports whether any agent edit or question is running or queued on r.
func (r ReviewSummary) HasActiveOrQueuedAgents() bool {
	return r.HasRunningAgents() || r.HasQueuedAgents()
}

// IsReviewSettled reports whether rev is currently Done/Settled under state.
// Mirrors ReviewQueueHelper.isSettled in RevueCore: automatically resurfaces when an agent
// starts running/queuing on it or when headSha advances past the settled SHA.
func IsReviewSettled(rev ReviewSummary, state ReviewQueueState) bool {
	settledHead, ok := state.SettledHeadByID[rev.ID]
	if !ok {
		return false
	}
	if rev.HasActiveOrQueuedAgents() {
		return false
	}
	if settledHead != "" && rev.HeadSHA != "" && settledHead != rev.HeadSHA {
		return false
	}
	return true
}

// IsReviewInQueue reports whether rev currently belongs in the ordered Review Queue (#1, #2, ...).
// Mirrors ReviewQueueHelper.isInQueue in RevueCore.
func IsReviewInQueue(rev ReviewSummary, state ReviewQueueState) bool {
	if IsReviewSettled(rev, state) {
		return false
	}
	for _, id := range state.PinnedIDs {
		if id == rev.ID {
			return true
		}
	}
	if rev.Registered {
		for _, id := range state.DismissedFromQueueIDs {
			if id == rev.ID {
				return false
			}
		}
		return true
	}
	return false
}

// ApplyReviewQueue computes canonical QueuePosition (1..N for queued reviews, 0 otherwise) and
// Settled flags for every ReviewSummary, and returns the slice ordered as:
//  1. Review Queue (#1, #2, ..., #N) — explicit state.OrderedIDs first, then recency
//  2. Active non-queued branches (commits > 0 or active/queued agents) — recency
//  3. Idle local repos (0 commits ahead, no active agents) — repoName/branch/id ascending
//  4. Settled (Done) reviews — recency
//
// This matches ReviewQueueHelper in RevueCore identically so server and mobile always agree.
func ApplyReviewQueue(reviews []ReviewSummary, state ReviewQueueState) []ReviewSummary {
	norm := NormalizeReviewQueueState(state)
	pinnedSet := sliceToSet(norm.PinnedIDs)
	dismissedSet := sliceToSet(norm.DismissedFromQueueIDs)
	orderIndex := make(map[string]int, len(norm.OrderedIDs))
	for i, id := range norm.OrderedIDs {
		orderIndex[id] = i
	}

	queued := make([]ReviewSummary, 0, len(reviews))
	active := make([]ReviewSummary, 0, len(reviews))
	idle := make([]ReviewSummary, 0, len(reviews))
	settled := make([]ReviewSummary, 0)

	for _, rev := range reviews {
		rev.QueuePosition = 0
		rev.Settled = false
		if IsReviewSettled(rev, norm) {
			rev.Settled = true
			settled = append(settled, rev)
			continue
		}
		inQueue := pinnedSet[rev.ID] || (rev.Registered && !dismissedSet[rev.ID])
		if inQueue {
			queued = append(queued, rev)
			continue
		}
		if rev.CommitCount > 0 || rev.HasActiveOrQueuedAgents() {
			active = append(active, rev)
		} else {
			idle = append(idle, rev)
		}
	}

	sort.Slice(queued, func(i, j int) bool {
		li, lok := orderIndex[queued[i].ID]
		ri, rok := orderIndex[queued[j].ID]
		switch {
		case lok && rok:
			if li != ri {
				return li < ri
			}
		case lok && !rok:
			return true
		case !lok && rok:
			return false
		}
		return compareReviewRecency(queued[i], queued[j])
	})
	for i := range queued {
		queued[i].QueuePosition = i + 1
	}

	sort.Slice(active, func(i, j int) bool {
		return compareReviewRecency(active[i], active[j])
	})
	sort.Slice(idle, func(i, j int) bool {
		return compareIdleLocalRepo(idle[i], idle[j])
	})
	sort.Slice(settled, func(i, j int) bool {
		return compareReviewRecency(settled[i], settled[j])
	})

	out := make([]ReviewSummary, 0, len(reviews))
	out = append(out, queued...)
	out = append(out, active...)
	out = append(out, idle...)
	out = append(out, settled...)
	return out
}

func compareReviewRecency(lhs, rhs ReviewSummary) bool {
	if lhs.HasRunningAgents() != rhs.HasRunningAgents() {
		return lhs.HasRunningAgents()
	}
	if lhs.HasQueuedAgents() != rhs.HasQueuedAgents() {
		return lhs.HasQueuedAgents()
	}
	lt, lok := parseReviewTimestamp(lhs.UpdatedAt)
	rt, rok := parseReviewTimestamp(rhs.UpdatedAt)
	switch {
	case lok && rok:
		if !lt.Equal(rt) {
			return lt.After(rt)
		}
	case lok && !rok:
		return true
	case !lok && rok:
		return false
	default:
		if lhs.UpdatedAt != rhs.UpdatedAt {
			return lhs.UpdatedAt > rhs.UpdatedAt
		}
	}
	if lhs.Registered != rhs.Registered {
		return lhs.Registered
	}
	if (lhs.CommitCount > 0) != (rhs.CommitCount > 0) {
		return lhs.CommitCount > 0
	}
	return compareIdleLocalRepo(lhs, rhs)
}

func compareIdleLocalRepo(lhs, rhs ReviewSummary) bool {
	lLower := strings.ToLower(lhs.RepoName)
	rLower := strings.ToLower(rhs.RepoName)
	if lLower != rLower {
		return lLower < rLower
	}
	if lhs.Branch != rhs.Branch {
		return lhs.Branch < rhs.Branch
	}
	return lhs.ID < rhs.ID
}

var reviewTimestampLayouts = []string{
	time.RFC3339Nano,
	time.RFC3339,
	"2006-01-02T15:04:05.999999999-0700",
	"2006-01-02T15:04:05-0700",
	"2006-01-02 15:04:05.999999999Z07:00",
	"2006-01-02 15:04:05Z07:00",
	"2006-01-02 15:04:05.999999999-0700",
	"2006-01-02 15:04:05-0700",
	"2006-01-02T15:04:05.999999999",
	"2006-01-02 15:04:05.999999999",
}

func parseReviewTimestamp(raw string) (time.Time, bool) {
	s := strings.TrimSpace(raw)
	if len(s) < 19 {
		return time.Time{}, false
	}
	// Normalize lowercase 't'/'z' to match Swift WorkSessionQueueHelper.parseISO8601.
	if s[10] == 't' {
		s = s[:10] + "T" + s[11:]
	}
	if strings.HasSuffix(s, "z") {
		s = s[:len(s)-1] + "Z"
	}
	for _, layout := range reviewTimestampLayouts {
		if t, err := time.Parse(layout, s); err == nil {
			return t.UTC(), true
		}
	}
	return time.Time{}, false
}

// QueueState returns the current persisted ReviewQueueState (normalized; Version == 0 if uninitialized).
func (m *Manager) QueueState() (ReviewQueueState, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.loadQueueStateLocked()
}

// SaveQueueState atomically persists next as the authoritative Review Queue state.
// When onlyIfUninitialized is true and the server already has Version > 0, no write occurs and
// applied is false (used for safe one-time migration of existing iPad UserDefaults).
func (m *Manager) SaveQueueState(next ReviewQueueState, onlyIfUninitialized bool) (ReviewQueueState, bool, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	current, err := m.loadQueueStateLocked()
	if err != nil {
		return ReviewQueueState{}, false, err
	}
	if onlyIfUninitialized && current.Version > 0 {
		return current, false, nil
	}
	normalized := NormalizeReviewQueueState(next)
	normalized.Version = current.Version + 1
	if err := m.saveQueueStateLocked(normalized); err != nil {
		return ReviewQueueState{}, false, err
	}
	return normalized, true, nil
}

// ApplyQueueAction mutates the persisted Review Queue state using an atomic action
// (enqueue, dequeue, move, move_to_top, settle, reopen) and returns the updated state along
// with whether any mutation was persisted.
// If currentQueueIDs is empty for an action that needs the current visible queue ordering,
// the server computes it from ListReviews (or liveReviews if supplied by the API layer with
// live agent counts).
func (m *Manager) ApplyQueueAction(ctx context.Context, req ReviewQueueActionRequest, liveReviews []ReviewSummary) (ReviewQueueState, bool, error) {
	action := strings.ToLower(strings.TrimSpace(req.Action))
	reviewID := strings.TrimSpace(req.ReviewID)
	if reviewID == "" {
		return ReviewQueueState{}, false, ErrEmptyReviewID
	}

	switch action {
	case "enqueue", "dequeue", "move", "move_to_top", "settle", "reopen":
	default:
		return ReviewQueueState{}, false, fmt.Errorf("%w: %q", ErrInvalidQueueAction, req.Action)
	}

	needsCurrentQueue := action == "enqueue" || action == "move" || action == "move_to_top" || (action == "reopen" && req.AtTop)
	visibleQueueIDs := deduplicateTrimmedIDs(req.CurrentQueueIDs)
	if needsCurrentQueue && len(visibleQueueIDs) == 0 {
		reviews := liveReviews
		if reviews == nil {
			var err error
			reviews, err = m.ListReviews(ctx)
			if err != nil {
				return ReviewQueueState{}, false, err
			}
		} else {
			curState, err := m.QueueState()
			if err != nil {
				return ReviewQueueState{}, false, err
			}
			reviews = ApplyReviewQueue(reviews, curState)
		}
		for _, r := range reviews {
			if r.QueuePosition > 0 {
				visibleQueueIDs = append(visibleQueueIDs, r.ID)
			}
		}
	}

	settleHead := strings.TrimSpace(req.HeadSHA)
	if action == "settle" && settleHead == "" {
		reg, err := m.ResolveReview(ctx, reviewID)
		if err != nil {
			return ReviewQueueState{}, false, err
		}
		sha, err := gitOut(ctx, reg.RepoPath, "rev-parse", "--verify", reg.Branch+"^{commit}")
		if err != nil {
			return ReviewQueueState{}, false, fmt.Errorf("resolve head for settle %s: %w", reviewID, err)
		}
		settleHead = sha
	}

	// Reject unknown/typo'd review IDs for queue-adding/promoting actions instead of polluting review_queue.json.
	if action == "enqueue" || action == "reopen" || (action == "move_to_top" && !containsID(visibleQueueIDs, reviewID)) {
		if _, err := m.ResolveReview(ctx, reviewID); err != nil {
			return ReviewQueueState{}, false, err
		}
	}

	m.mu.Lock()
	defer m.mu.Unlock()

	inbox, _ := m.loadInboxLocked()
	isRegistered := false
	for _, r := range inbox {
		if r.ID == reviewID {
			isRegistered = true
			break
		}
	}

	state, err := m.loadQueueStateLocked()
	if err != nil {
		return ReviewQueueState{}, false, err
	}

	switch action {
	case "enqueue":
		mutateEnqueue(&state, reviewID, isRegistered, req.AtTop, visibleQueueIDs)
	case "dequeue":
		mutateDequeue(&state, reviewID, isRegistered)
	case "move":
		if !mutateMove(&state, reviewID, req.Delta, visibleQueueIDs) {
			return state, false, nil
		}
	case "move_to_top":
		if containsID(visibleQueueIDs, reviewID) {
			mutateMoveToTop(&state, reviewID, visibleQueueIDs)
		} else {
			mutateEnqueue(&state, reviewID, isRegistered, true, visibleQueueIDs)
		}
	case "settle":
		mutateSettle(&state, reviewID, settleHead)
	case "reopen":
		mutateReopen(&state, reviewID, isRegistered, req.AtTop, visibleQueueIDs)
	}

	state = NormalizeReviewQueueState(state)
	state.Version++
	if err := m.saveQueueStateLocked(state); err != nil {
		return ReviewQueueState{}, false, err
	}
	return state, true, nil
}

func mutateEnqueue(state *ReviewQueueState, reviewID string, isRegistered, atTop bool, currentQueueIDs []string) {
	delete(state.SettledHeadByID, reviewID)
	state.DismissedFromQueueIDs = removeID(state.DismissedFromQueueIDs, reviewID)
	if !isRegistered {
		state.PinnedIDs = addUniqueID(state.PinnedIDs, reviewID)
	} else {
		state.PinnedIDs = removeID(state.PinnedIDs, reviewID)
	}

	uniqueCurrent := deduplicateTrimmedIDs(currentQueueIDs)
	merged := deduplicateTrimmedIDs(append(append([]string(nil), uniqueCurrent...), state.OrderedIDs...))
	merged = removeID(merged, reviewID)
	if atTop {
		merged = append([]string{reviewID}, merged...)
	} else {
		withoutTarget := 0
		for _, id := range uniqueCurrent {
			if id != reviewID {
				withoutTarget++
			}
		}
		insertAt := withoutTarget
		if insertAt > len(merged) {
			insertAt = len(merged)
		}
		next := make([]string, 0, len(merged)+1)
		next = append(next, merged[:insertAt]...)
		next = append(next, reviewID)
		next = append(next, merged[insertAt:]...)
		merged = next
	}
	state.OrderedIDs = merged
}

func mutateDequeue(state *ReviewQueueState, reviewID string, isRegistered bool) {
	state.PinnedIDs = removeID(state.PinnedIDs, reviewID)
	state.OrderedIDs = removeID(state.OrderedIDs, reviewID)
	if isRegistered {
		state.DismissedFromQueueIDs = addUniqueID(state.DismissedFromQueueIDs, reviewID)
	}
}

func mutateMove(state *ReviewQueueState, reviewID string, delta int, currentQueueIDs []string) bool {
	visible := deduplicateTrimmedIDs(currentQueueIDs)
	idx := -1
	for i, id := range visible {
		if id == reviewID {
			idx = i
			break
		}
	}
	if idx < 0 {
		return false
	}
	targetIdx := idx + delta
	if targetIdx < 0 || targetIdx >= len(visible) || targetIdx == idx {
		return false
	}
	moved := visible[idx]
	updated := make([]string, 0, len(visible))
	updated = append(updated, visible[:idx]...)
	updated = append(updated, visible[idx+1:]...)
	res := make([]string, 0, len(visible))
	res = append(res, updated[:targetIdx]...)
	res = append(res, moved)
	res = append(res, updated[targetIdx:]...)

	visibleSet := sliceToSet(res)
	for _, id := range deduplicateTrimmedIDs(state.OrderedIDs) {
		if !visibleSet[id] {
			res = append(res, id)
		}
	}
	state.OrderedIDs = res
	return true
}

func mutateMoveToTop(state *ReviewQueueState, reviewID string, currentQueueIDs []string) {
	visible := deduplicateTrimmedIDs(currentQueueIDs)
	visible = removeID(visible, reviewID)
	res := make([]string, 0, len(visible)+1)
	res = append(res, reviewID)
	res = append(res, visible...)

	visibleSet := sliceToSet(res)
	for _, id := range deduplicateTrimmedIDs(state.OrderedIDs) {
		if !visibleSet[id] {
			res = append(res, id)
		}
	}
	state.OrderedIDs = res
}

func mutateSettle(state *ReviewQueueState, reviewID, headSHA string) {
	if state.SettledHeadByID == nil {
		state.SettledHeadByID = map[string]string{}
	}
	state.SettledHeadByID[reviewID] = strings.TrimSpace(headSHA)
	state.PinnedIDs = removeID(state.PinnedIDs, reviewID)
	state.DismissedFromQueueIDs = removeID(state.DismissedFromQueueIDs, reviewID)
	state.OrderedIDs = removeID(state.OrderedIDs, reviewID)
}

func mutateReopen(state *ReviewQueueState, reviewID string, isRegistered, enqueueAtTop bool, currentQueueIDs []string) {
	delete(state.SettledHeadByID, reviewID)
	state.DismissedFromQueueIDs = removeID(state.DismissedFromQueueIDs, reviewID)
	if enqueueAtTop {
		mutateEnqueue(state, reviewID, isRegistered, true, currentQueueIDs)
	}
}

// cleanQueueOnRegisterLocked resurfaces reviewID if it was dismissed/settled and drops redundant pins.
// It avoids writing review_queue.json when nothing changed so an uninitialized server stays at Version 0.
func (m *Manager) cleanQueueOnRegisterLocked(reviewID string) error {
	st, err := m.loadQueueStateLocked()
	if err != nil {
		return err
	}
	changed := false
	if _, ok := st.SettledHeadByID[reviewID]; ok {
		delete(st.SettledHeadByID, reviewID)
		changed = true
	}
	if containsID(st.DismissedFromQueueIDs, reviewID) {
		st.DismissedFromQueueIDs = removeID(st.DismissedFromQueueIDs, reviewID)
		changed = true
	}
	if containsID(st.PinnedIDs, reviewID) {
		st.PinnedIDs = removeID(st.PinnedIDs, reviewID)
		changed = true
	}
	if !changed {
		return nil
	}
	st = NormalizeReviewQueueState(st)
	st.Version++
	return m.saveQueueStateLocked(st)
}

// cleanQueueOnUnregisterLocked removes all queue/settled tracking for an unregistered reviewID.
// Avoids writing review_queue.json when nothing changed so an uninitialized server stays at Version 0.
func (m *Manager) cleanQueueOnUnregisterLocked(reviewID string) error {
	st, err := m.loadQueueStateLocked()
	if err != nil {
		return err
	}
	changed := false
	if containsID(st.OrderedIDs, reviewID) {
		st.OrderedIDs = removeID(st.OrderedIDs, reviewID)
		changed = true
	}
	if containsID(st.PinnedIDs, reviewID) {
		st.PinnedIDs = removeID(st.PinnedIDs, reviewID)
		changed = true
	}
	if containsID(st.DismissedFromQueueIDs, reviewID) {
		st.DismissedFromQueueIDs = removeID(st.DismissedFromQueueIDs, reviewID)
		changed = true
	}
	if _, ok := st.SettledHeadByID[reviewID]; ok {
		delete(st.SettledHeadByID, reviewID)
		changed = true
	}
	if !changed {
		return nil
	}
	st = NormalizeReviewQueueState(st)
	st.Version++
	return m.saveQueueStateLocked(st)
}

func (m *Manager) queuePath() string {
	return filepath.Join(m.StateDir, "review_queue.json")
}

func (m *Manager) loadQueueStateLocked() (ReviewQueueState, error) {
	b, err := os.ReadFile(m.queuePath())
	if err != nil {
		if os.IsNotExist(err) {
			return EmptyReviewQueueState(), nil
		}
		return ReviewQueueState{}, err
	}
	var st ReviewQueueState
	if err := json.Unmarshal(b, &st); err != nil {
		return ReviewQueueState{}, err
	}
	return NormalizeReviewQueueState(st), nil
}

func (m *Manager) saveQueueStateLocked(st ReviewQueueState) error {
	norm := NormalizeReviewQueueState(st)
	b, err := json.MarshalIndent(norm, "", "  ")
	if err != nil {
		return err
	}
	tmp := m.queuePath() + ".tmp"
	if err := os.WriteFile(tmp, b, 0600); err != nil {
		return err
	}
	return os.Rename(tmp, m.queuePath())
}

func deduplicateTrimmedIDs(ids []string) []string {
	if len(ids) == 0 {
		return []string{}
	}
	seen := make(map[string]bool, len(ids))
	out := make([]string, 0, len(ids))
	for _, raw := range ids {
		id := strings.TrimSpace(raw)
		if id == "" || seen[id] {
			continue
		}
		seen[id] = true
		out = append(out, id)
	}
	return out
}

func sliceToSet(ids []string) map[string]bool {
	m := make(map[string]bool, len(ids))
	for _, id := range ids {
		m[id] = true
	}
	return m
}

func containsID(ids []string, target string) bool {
	for _, id := range ids {
		if id == target {
			return true
		}
	}
	return false
}

func addUniqueID(ids []string, target string) []string {
	if containsID(ids, target) {
		return ids
	}
	return append(ids, target)
}

func removeID(ids []string, target string) []string {
	if len(ids) == 0 {
		return []string{}
	}
	out := make([]string, 0, len(ids))
	for _, id := range ids {
		if id != target {
			out = append(out, id)
		}
	}
	return out
}
