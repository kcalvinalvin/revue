package api

import (
	"context"
	"crypto/subtle"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/kcalvinalvin/revue/server/internal/agentedit"
	"github.com/kcalvinalvin/revue/server/internal/broker"
	"github.com/kcalvinalvin/revue/server/internal/diff"
	"github.com/kcalvinalvin/revue/server/internal/outbound"
	"github.com/kcalvinalvin/revue/server/internal/review"
	"github.com/kcalvinalvin/revue/server/internal/transcribe"
	"github.com/kcalvinalvin/revue/server/internal/tunables"
)

// Event is a sequenced server event delivered over SSE or long polling.
type Event struct {
	Seq       int64  `json:"seq"`
	Kind      string `json:"kind"`
	Message   string `json:"message,omitempty"`
	Timestamp int64  `json:"timestampNs"`
}

// Config configures the revued HTTP server.
type Config struct {
	AllowedTailscaleUser string
	BearerToken          string
	Tunables             tunables.Config
	Fixture              *diff.ReviewFixture
	Reviews              *review.Manager
	Broker               *broker.Broker
	AgentEdits           *agentedit.Manager
	Transcriber          transcribe.Transcriber
	HeartbeatInterval    time.Duration
}

// Server serves the Stage 1 + Stage 2 revue API on loopback behind tailscale serve.
type Server struct {
	cfg     Config
	mux     *http.ServeMux
	pingSeq atomic.Int64

	closeOnce  sync.Once
	shutdownCh chan struct{}

	mu       sync.Mutex
	tunables tunables.Config
	events   []Event
	nextSeq  int64
	subs     map[chan Event]struct{}
}

// NewServer constructs a configured Server.
func NewServer(cfg Config) *Server {
	if cfg.Tunables.Version == 0 {
		cfg.Tunables = tunables.Default()
	}
	if cfg.HeartbeatInterval <= 0 {
		cfg.HeartbeatInterval = 15 * time.Second
	}
	s := &Server{
		cfg:        cfg,
		mux:        http.NewServeMux(),
		shutdownCh: make(chan struct{}),
		tunables:   cfg.Tunables,
		nextSeq:    1,
		subs:       make(map[chan Event]struct{}),
	}
	s.Publish("server_ready", "stage2")

	// Stage 1 endpoints
	s.mux.HandleFunc("GET /v1/health", s.handleHealth)
	s.mux.HandleFunc("GET /v1/ping", s.handlePing)
	s.mux.HandleFunc("GET /v1/tunables", s.handleTunables)
	s.mux.HandleFunc("GET /v1/fixture", s.handleFixture)
	s.mux.HandleFunc("GET /v1/events", s.handleEvents)

	// Stage 2 endpoints
	s.mux.HandleFunc("GET /v1/reviews", s.handleListReviews)
	s.mux.HandleFunc("GET /v1/reviews/queue", s.handleGetReviewQueue)
	s.mux.HandleFunc("PUT /v1/reviews/queue", s.handlePutReviewQueue)
	s.mux.HandleFunc("POST /v1/reviews/queue/action", s.handleReviewQueueAction)
	s.mux.HandleFunc("POST /v1/reviews/register", s.handleRegisterReview)
	s.mux.HandleFunc("GET /v1/reviews/{id}", s.handleGetReview)
	s.mux.HandleFunc("DELETE /v1/reviews/{id}", s.handleUnregisterReview)
	s.mux.HandleFunc("GET /v1/reviews/{id}/compare-targets", s.handleListCompareTargets)
	s.mux.HandleFunc("GET /v1/reviews/{id}/compare", s.handleCompareReview)
	s.mux.HandleFunc("GET /v1/reviews/{id}/file", s.handleGetFile)
	s.mux.HandleFunc("POST /v1/reviews/{id}/ask", s.handleAsk)
	s.mux.HandleFunc("POST /v1/reviews/{id}/decide", s.handleDecide)
	s.mux.HandleFunc("GET /v1/reviews/{id}/push-status", s.handleGetPushStatus)
	s.mux.HandleFunc("POST /v1/reviews/{id}/push", s.handlePush)
	s.mux.HandleFunc("POST /v1/reviews/{id}/pull-request", s.handleCreatePullRequest)

	// Stage 3 line comments & live agent commit editing endpoints
	s.mux.HandleFunc("GET /v1/agent/backends", s.handleListAgentBackends)
	s.mux.HandleFunc("GET /v1/reviews/{id}/comments", s.handleListComments)
	s.mux.HandleFunc("POST /v1/reviews/{id}/comments", s.handleCreateComment)
	s.mux.HandleFunc("DELETE /v1/reviews/{id}/comments/{commentId}", s.handleDeleteComment)
	s.mux.HandleFunc("GET /v1/reviews/{id}/edits", s.handleListEdits)
	s.mux.HandleFunc("POST /v1/reviews/{id}/edits", s.handleStartEdit)
	s.mux.HandleFunc("POST /v1/reviews/{id}/edits/reorder", s.handleReorderQueuedEdits)
	s.mux.HandleFunc("POST /v1/reviews/{id}/commit-message", s.handleEditCommitMessage)
	s.mux.HandleFunc("GET /v1/reviews/{id}/edits/{jobId}", s.handleGetEdit)
	s.mux.HandleFunc("PATCH /v1/reviews/{id}/edits/{jobId}", s.handleUpdateQueuedEdit)
	s.mux.HandleFunc("POST /v1/reviews/{id}/edits/{jobId}/cancel", s.handleCancelEdit)
	s.mux.HandleFunc("POST /v1/reviews/{id}/edits/{jobId}/revert", s.handleRevertEdit)

	// Read-only AI question & follow-up endpoints (never mutate git or files), plus escalation to write-and-fix edit
	s.mux.HandleFunc("GET /v1/reviews/{id}/questions", s.handleListQuestions)
	s.mux.HandleFunc("POST /v1/reviews/{id}/questions", s.handleStartQuestion)
	s.mux.HandleFunc("GET /v1/reviews/{id}/questions/{questionId}", s.handleGetQuestion)
	s.mux.HandleFunc("POST /v1/reviews/{id}/questions/{questionId}/followup", s.handleFollowUpQuestion)
	s.mux.HandleFunc("POST /v1/reviews/{id}/questions/{questionId}/fix", s.handleFixFromQuestion)
	s.mux.HandleFunc("POST /v1/reviews/{id}/questions/{questionId}/cancel", s.handleCancelQuestion)
	s.mux.HandleFunc("PATCH /v1/reviews/{id}/questions/{questionId}/turns/{turnId}", s.handleUpdateQueuedQuestionTurn)
	s.mux.HandleFunc("POST /v1/reviews/{id}/questions/{questionId}/turns/{turnId}/cancel", s.handleCancelQuestionTurn)
	s.mux.HandleFunc("POST /v1/reviews/{id}/questions/{questionId}/queue/reorder", s.handleReorderQuestionQueue)
	s.mux.HandleFunc("DELETE /v1/reviews/{id}/questions/{questionId}", s.handleDeleteQuestion)

	// Standalone feature/task Work Queue sessions (new branches/worktrees, T3-Code style)
	s.mux.HandleFunc("GET /v1/repos", s.handleListRepos)
	s.mux.HandleFunc("GET /v1/repos/refs", s.handleListRepoRefs)

	// Workspace filesystem & directory browser endpoints (scoped strictly to ScanRoots)
	s.mux.HandleFunc("GET /v1/fs/list", s.handleListFS)
	s.mux.HandleFunc("GET /v1/fs/file", s.handleReadFSFile)
	s.mux.HandleFunc("GET /v1/fs/raw", s.handleReadFSRawFile)
	s.mux.HandleFunc("GET /v1/fs/search", s.handleSearchFS)
	s.mux.HandleFunc("GET /v1/sessions", s.handleListSessions)
	s.mux.HandleFunc("POST /v1/sessions", s.handleCreateSession)
	s.mux.HandleFunc("POST /v1/sessions/queue/pause", s.handleSetSessionQueuePaused)
	s.mux.HandleFunc("POST /v1/sessions/reorder", s.handleReorderSessions)
	s.mux.HandleFunc("GET /v1/sessions/{sessionId}", s.handleGetSession)
	s.mux.HandleFunc("PATCH /v1/sessions/{sessionId}", s.handleUpdateSession)
	s.mux.HandleFunc("POST /v1/sessions/{sessionId}/start", s.handleStartQueuedSession)
	s.mux.HandleFunc("POST /v1/sessions/{sessionId}/cancel", s.handleCancelSession)
	s.mux.HandleFunc("POST /v1/sessions/{sessionId}/settle", s.handleSettleSession)
	s.mux.HandleFunc("DELETE /v1/sessions/{sessionId}", s.handleDeleteSession)
	s.mux.HandleFunc("POST /v1/sessions/{sessionId}/turns", s.handleAddSessionTurn)
	s.mux.HandleFunc("POST /v1/sessions/{sessionId}/turns/reorder", s.handleReorderSessionTurns)
	s.mux.HandleFunc("PATCH /v1/sessions/{sessionId}/turns/{turnId}", s.handleUpdateSessionTurn)
	s.mux.HandleFunc("POST /v1/sessions/{sessionId}/turns/{turnId}/cancel", s.handleCancelSessionTurn)

	// Local speech-to-text transcription endpoints (backed by loopback whisper-server)
	s.mux.HandleFunc("GET /v1/transcribe/status", s.handleTranscribeStatus)
	s.mux.HandleFunc("POST /v1/transcribe", s.handleTranscribe)

	if s.cfg.AgentEdits != nil {
		s.cfg.AgentEdits.SetEventHandler(func(kind, msg string) {
			s.Publish(kind, msg)
		})
	}
	return s
}

// Close releases any long-lived SSE or long-poll /v1/events handlers immediately
// so http.Server.Shutdown does not block on open event streams during revued restart.
func (s *Server) Close() {
	s.closeOnce.Do(func() {
		close(s.shutdownCh)
	})
}

// ServeHTTP enforces auth, Tailscale-User-Login, and Cache-Control: no-store on all routes.
func (s *Server) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "no-store")

	if s.cfg.AllowedTailscaleUser != "" {
		login := r.Header.Get("Tailscale-User-Login")
		if !strings.EqualFold(login, s.cfg.AllowedTailscaleUser) {
			http.Error(w, "forbidden: tailscale user mismatch", http.StatusForbidden)
			return
		}
	}

	if s.cfg.BearerToken != "" && r.URL.Path != "/v1/health" {
		got := strings.TrimPrefix(r.Header.Get("Authorization"), "Bearer ")
		if subtle.ConstantTimeCompare([]byte(got), []byte(s.cfg.BearerToken)) != 1 {
			http.Error(w, "unauthorized", http.StatusUnauthorized)
			return
		}
	}

	s.mux.ServeHTTP(w, r)
}

// Publish appends a sequenced event and broadcasts to live SSE/long-poll subscribers.
func (s *Server) Publish(kind, message string) Event {
	s.mu.Lock()
	ev := Event{
		Seq:       s.nextSeq,
		Kind:      kind,
		Message:   message,
		Timestamp: time.Now().UnixNano(),
	}
	s.nextSeq++
	s.events = append(s.events, ev)
	if len(s.events) > 1024 {
		s.events = s.events[len(s.events)-1024:]
	}
	for ch := range s.subs {
		select {
		case ch <- ev:
		default:
		}
	}
	s.mu.Unlock()
	return ev
}

// SetTunables updates live tunables without rebuilding the iPad app.
func (s *Server) SetTunables(t tunables.Config) {
	s.mu.Lock()
	s.tunables = t
	s.mu.Unlock()
	s.Publish("tunables_updated", fmt.Sprintf("v%d", t.Version))
}

func (s *Server) handleHealth(w http.ResponseWriter, r *http.Request) {
	writeJSON(w, http.StatusOK, map[string]any{
		"status": "ok",
		"stage":  2,
	})
}

func (s *Server) handlePing(w http.ResponseWriter, r *http.Request) {
	seq := s.pingSeq.Add(1)
	writeJSON(w, http.StatusOK, map[string]any{
		"seq":          seq,
		"serverTimeNs": time.Now().UnixNano(),
	})
}

func (s *Server) handleTunables(w http.ResponseWriter, r *http.Request) {
	s.mu.Lock()
	t := s.tunables
	s.mu.Unlock()
	writeJSON(w, http.StatusOK, t)
}

func (s *Server) handleFixture(w http.ResponseWriter, r *http.Request) {
	if s.cfg.Fixture == nil {
		http.Error(w, "no fixture loaded", http.StatusNotFound)
		return
	}
	writeJSON(w, http.StatusOK, s.cfg.Fixture)
}

func (s *Server) listReviewsWithQueue(ctx context.Context) ([]review.ReviewSummary, review.ReviewQueueState, error) {
	list, err := s.cfg.Reviews.ListReviews(ctx)
	if err != nil {
		return nil, review.ReviewQueueState{}, err
	}
	if s.cfg.AgentEdits != nil {
		counts := s.cfg.AgentEdits.ActiveCountsByReview()
		for i := range list {
			if c, ok := counts[list[i].ID]; ok {
				list[i].RunningEdits = c.RunningEdits
				list[i].RunningQuestions = c.RunningQuestions
				list[i].QueuedEdits = c.QueuedEdits
				list[i].QueuedQuestions = c.QueuedQuestions
			}
		}
	}
	queueState, err := s.cfg.Reviews.QueueState()
	if err != nil {
		return nil, review.ReviewQueueState{}, err
	}
	list = review.ApplyReviewQueue(list, queueState)
	return list, queueState, nil
}

func (s *Server) handleListReviews(w http.ResponseWriter, r *http.Request) {
	if s.cfg.Reviews == nil {
		writeJSON(w, http.StatusOK, map[string]any{
			"reviews": []any{},
			"queue":   review.EmptyReviewQueueState(),
		})
		return
	}
	list, queueState, err := s.listReviewsWithQueue(r.Context())
	if err != nil {
		http.Error(w, err.Error(), http.StatusInternalServerError)
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"reviews": list,
		"queue":   queueState,
	})
}

func (s *Server) handleGetReviewQueue(w http.ResponseWriter, r *http.Request) {
	if s.cfg.Reviews == nil {
		writeJSON(w, http.StatusOK, review.EmptyReviewQueueState())
		return
	}
	st, err := s.cfg.Reviews.QueueState()
	if err != nil {
		http.Error(w, err.Error(), http.StatusInternalServerError)
		return
	}
	writeJSON(w, http.StatusOK, st)
}

func (s *Server) handlePutReviewQueue(w http.ResponseWriter, r *http.Request) {
	if s.cfg.Reviews == nil {
		http.Error(w, "review manager not configured", http.StatusServiceUnavailable)
		return
	}
	var req struct {
		OrderedIDs            []string          `json:"orderedIds"`
		PinnedIDs             []string          `json:"pinnedIds"`
		DismissedFromQueueIDs []string          `json:"dismissedFromQueueIds"`
		SettledHeadByID       map[string]string `json:"settledHeadById"`
		OnlyIfUninitialized   bool              `json:"onlyIfUninitialized,omitempty"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 256*1024)).Decode(&req); err != nil {
		http.Error(w, "invalid json: "+err.Error(), http.StatusBadRequest)
		return
	}
	st, applied, err := s.cfg.Reviews.SaveQueueState(review.ReviewQueueState{
		OrderedIDs:            req.OrderedIDs,
		PinnedIDs:             req.PinnedIDs,
		DismissedFromQueueIDs: req.DismissedFromQueueIDs,
		SettledHeadByID:       req.SettledHeadByID,
	}, req.OnlyIfUninitialized)
	if err != nil {
		http.Error(w, err.Error(), http.StatusInternalServerError)
		return
	}
	if applied {
		s.Publish("review_queue_updated", fmt.Sprintf("v%d", st.Version))
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"applied": applied,
		"queue":   st,
	})
}

func (s *Server) handleReviewQueueAction(w http.ResponseWriter, r *http.Request) {
	if s.cfg.Reviews == nil {
		http.Error(w, "review manager not configured", http.StatusServiceUnavailable)
		return
	}
	var req review.ReviewQueueActionRequest
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 256*1024)).Decode(&req); err != nil {
		http.Error(w, "invalid json: "+err.Error(), http.StatusBadRequest)
		return
	}
	action := strings.ToLower(strings.TrimSpace(req.Action))
	var liveReviews []review.ReviewSummary
	needsQueue := action == "enqueue" || action == "move" || action == "move_to_top" || (action == "reopen" && req.AtTop)
	if needsQueue && len(req.CurrentQueueIDs) == 0 {
		list, _, err := s.listReviewsWithQueue(r.Context())
		if err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}
		liveReviews = list
	}
	st, changed, err := s.cfg.Reviews.ApplyQueueAction(r.Context(), req, liveReviews)
	if err != nil {
		if errors.Is(err, review.ErrInvalidQueueAction) || errors.Is(err, review.ErrEmptyReviewID) {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		writeReviewError(w, err)
		return
	}
	if changed {
		s.Publish("review_queue_updated", fmt.Sprintf("v%d", st.Version))
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"queue": st,
	})
}

func (s *Server) handleRegisterReview(w http.ResponseWriter, r *http.Request) {
	if s.cfg.Reviews == nil {
		http.Error(w, "review manager not configured", http.StatusServiceUnavailable)
		return
	}
	var req struct {
		RepoPath     string `json:"repoPath"`
		Branch       string `json:"branch"`
		BaseRef      string `json:"baseRef"`
		CompareRef   string `json:"compareRef,omitempty"`
		EnqueueAtTop bool   `json:"enqueueAtTop,omitempty"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 64*1024)).Decode(&req); err != nil {
		http.Error(w, "invalid json: "+err.Error(), http.StatusBadRequest)
		return
	}
	entry, err := s.cfg.Reviews.RegisterWithCompare(r.Context(), req.RepoPath, req.Branch, req.BaseRef, req.CompareRef)
	if err != nil {
		status := http.StatusBadRequest
		if errors.Is(err, review.ErrSensitiveRefused) {
			status = http.StatusForbidden
		}
		http.Error(w, err.Error(), status)
		return
	}
	if req.EnqueueAtTop {
		if live, _, err := s.listReviewsWithQueue(r.Context()); err == nil {
			if st, changed, err := s.cfg.Reviews.ApplyQueueAction(r.Context(), review.ReviewQueueActionRequest{
				Action:   "enqueue",
				ReviewID: entry.ID,
				AtTop:    true,
			}, live); err == nil && changed {
				s.Publish("review_queue_updated", fmt.Sprintf("v%d", st.Version))
			}
		}
	}
	s.Publish("review_registered", entry.ID)
	writeJSON(w, http.StatusOK, entry)
}

func (s *Server) handleGetReview(w http.ResponseWriter, r *http.Request) {
	if s.cfg.Reviews == nil {
		http.Error(w, "review manager not configured", http.StatusServiceUnavailable)
		return
	}
	id := r.PathValue("id")
	detail, err := s.cfg.Reviews.LoadReview(r.Context(), id)
	if err != nil {
		writeReviewError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, detail)
}

func (s *Server) handleListCompareTargets(w http.ResponseWriter, r *http.Request) {
	if s.cfg.Reviews == nil {
		http.Error(w, "review manager not configured", http.StatusServiceUnavailable)
		return
	}
	id := r.PathValue("id")
	resp, err := s.cfg.Reviews.ListCompareTargets(r.Context(), id)
	if err != nil {
		writeReviewError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handleCompareReview(w http.ResponseWriter, r *http.Request) {
	if s.cfg.Reviews == nil {
		http.Error(w, "review manager not configured", http.StatusServiceUnavailable)
		return
	}
	id := r.PathValue("id")
	against := r.URL.Query().Get("against")
	directRaw := strings.ToLower(strings.TrimSpace(r.URL.Query().Get("direct")))
	directOnly := directRaw == "1" || directRaw == "true" || directRaw == "yes"

	resp, err := s.cfg.Reviews.CompareReview(r.Context(), id, against, directOnly)
	if err != nil {
		writeReviewError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handleGetFile(w http.ResponseWriter, r *http.Request) {
	if s.cfg.Reviews == nil {
		http.Error(w, "review manager not configured", http.StatusServiceUnavailable)
		return
	}
	id := r.PathValue("id")
	sha := r.URL.Query().Get("sha")
	path := r.URL.Query().Get("path")
	if path == "" {
		http.Error(w, "missing path query param", http.StatusBadRequest)
		return
	}
	var startLine, endLine int
	if rawStart := strings.TrimSpace(r.URL.Query().Get("start")); rawStart != "" {
		n, err := strconv.Atoi(rawStart)
		if err != nil || n < 1 {
			http.Error(w, "invalid start query param: must be >= 1", http.StatusBadRequest)
			return
		}
		startLine = n
	}
	if rawEnd := strings.TrimSpace(r.URL.Query().Get("end")); rawEnd != "" {
		n, err := strconv.Atoi(rawEnd)
		if err != nil || n < 1 {
			http.Error(w, "invalid end query param: must be >= 1", http.StatusBadRequest)
			return
		}
		endLine = n
	}
	if startLine > 0 && endLine > 0 && endLine < startLine {
		http.Error(w, "invalid range: end must be >= start", http.StatusBadRequest)
		return
	}
	fc, err := s.cfg.Reviews.ReadFileRangeAtCommit(r.Context(), id, sha, path, startLine, endLine)
	if err != nil {
		writeReviewError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, fc)
}

func (s *Server) handleAsk(w http.ResponseWriter, r *http.Request) {
	if s.cfg.Reviews == nil || s.cfg.Broker == nil {
		http.Error(w, "code intelligence broker not configured", http.StatusServiceUnavailable)
		return
	}
	id := r.PathValue("id")
	reg, err := s.cfg.Reviews.ResolveReview(r.Context(), id)
	if err != nil {
		writeReviewError(w, err)
		return
	}
	var req struct {
		Kind         string   `json:"kind"` // "peek" (default) or "references"
		SHA          string   `json:"sha"`
		Path         string   `json:"path"`
		Line         int      `json:"line"`      // 1-based line number from client
		Character    int      `json:"character"` // 0-based character column
		ChangedFiles []string `json:"changedFiles,omitempty"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 64*1024)).Decode(&req); err != nil {
		http.Error(w, "invalid json: "+err.Error(), http.StatusBadRequest)
		return
	}
	if req.Path == "" || req.Line < 1 {
		http.Error(w, "path and 1-based line are required", http.StatusBadRequest)
		return
	}
	line0 := req.Line - 1
	switch req.Kind {
	case "", "peek":
		res, err := s.cfg.Broker.Peek(r.Context(), reg.RepoPath, req.SHA, req.Path, line0, req.Character)
		if err != nil {
			http.Error(w, "lsp peek failed: "+err.Error(), http.StatusBadGateway)
			return
		}
		writeJSON(w, http.StatusOK, res)
	case "references":
		changed := make(map[string]bool, len(req.ChangedFiles))
		for _, f := range req.ChangedFiles {
			changed[f] = true
		}
		res, err := s.cfg.Broker.References(r.Context(), reg.RepoPath, req.SHA, req.Path, line0, req.Character, changed)
		if err != nil {
			http.Error(w, "lsp references failed: "+err.Error(), http.StatusBadGateway)
			return
		}
		writeJSON(w, http.StatusOK, res)
	default:
		http.Error(w, "unknown ask kind: "+req.Kind, http.StatusBadRequest)
	}
}

func (s *Server) handleDecide(w http.ResponseWriter, r *http.Request) {
	if s.cfg.Reviews == nil {
		http.Error(w, "review manager not configured", http.StatusServiceUnavailable)
		return
	}
	id := r.PathValue("id")
	var req struct {
		OpID        string `json:"opId"`
		SHA         string `json:"sha"`
		Decision    string `json:"decision"` // yes, no, undo
		SeenStops   int    `json:"seenStops"`
		UnseenStops int    `json:"unseenStops"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 64*1024)).Decode(&req); err != nil {
		http.Error(w, "invalid json: "+err.Error(), http.StatusBadRequest)
		return
	}
	rec, err := s.cfg.Reviews.Decide(r.Context(), id, req.OpID, req.SHA, req.Decision, req.SeenStops, req.UnseenStops)
	if err != nil {
		writeReviewError(w, err)
		return
	}
	s.Publish("decision_recorded", id+":"+rec.Decision)
	writeJSON(w, http.StatusOK, rec)
}

func (s *Server) handleUnregisterReview(w http.ResponseWriter, r *http.Request) {
	if s.cfg.Reviews == nil {
		http.Error(w, "review manager not configured", http.StatusServiceUnavailable)
		return
	}
	id := r.PathValue("id")
	if err := s.cfg.Reviews.Unregister(id); err != nil {
		writeReviewError(w, err)
		return
	}
	s.Publish("review_unregistered", id)
	writeJSON(w, http.StatusOK, map[string]any{"status": "unregistered", "id": id})
}

func (s *Server) handleGetPushStatus(w http.ResponseWriter, r *http.Request) {
	if s.cfg.Reviews == nil {
		http.Error(w, "review manager not configured", http.StatusServiceUnavailable)
		return
	}
	id := r.PathValue("id")
	q := r.URL.Query()
	refresh := true
	if raw := strings.TrimSpace(q.Get("refresh")); raw != "" {
		refresh = raw != "false" && raw != "0"
	}
	status, err := s.cfg.Reviews.GetPushStatus(r.Context(), id, review.PushStatusOptions{
		Remote:       strings.TrimSpace(q.Get("remote")),
		RemoteBranch: strings.TrimSpace(q.Get("remoteBranch")),
		Refresh:      refresh,
	})
	if err != nil {
		writeReviewError(w, err)
		return
	}
	if s.cfg.AgentEdits != nil {
		if reg, err := s.cfg.Reviews.ResolveReview(r.Context(), id); err == nil {
			if s.cfg.AgentEdits.IsCheckoutBusy(reg.RepoPath) {
				status.ActiveAgentEdits = 1
				status.Warnings = append([]string{"An agent edit or work session is currently active on this checkout. Wait for it to finish before pushing."}, status.Warnings...)
			}
		}
	}
	writeJSON(w, http.StatusOK, status)
}

func (s *Server) handlePush(w http.ResponseWriter, r *http.Request) {
	if s.cfg.Reviews == nil {
		http.Error(w, "review manager not configured", http.StatusServiceUnavailable)
		return
	}
	id := r.PathValue("id")
	var req review.PushOptions
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 64*1024)).Decode(&req); err != nil {
		http.Error(w, "invalid json: "+err.Error(), http.StatusBadRequest)
		return
	}
	if s.cfg.AgentEdits != nil {
		if reg, err := s.cfg.Reviews.ResolveReview(r.Context(), id); err == nil {
			release, lockErr := s.cfg.AgentEdits.AcquireCheckoutLock(reg.RepoPath, "push:"+id)
			if lockErr != nil {
				writeReviewError(w, lockErr)
				return
			}
			defer release()
		}
	}
	// Preserve strict legacy contract for minimal {"expectedHeadSha":"..."} callers;
	// modern Push sheet callers pass remote / allowUnapproved explicitly.
	isLegacyMinimal := req.Remote == "" && req.RemoteBranch == "" && !req.AllowUnapproved && !req.ApproveAll && !req.ForceWithLease && req.SetUpstream == nil
	if isLegacyMinimal {
		req.RequireAllApproved = true
		req.ForceWithLease = true
	}
	res, err := s.cfg.Reviews.PushWithOptions(r.Context(), id, req)
	if err != nil {
		writeReviewError(w, err)
		return
	}
	s.Publish("branch_pushed", id)
	writeJSON(w, http.StatusOK, res)
}

func (s *Server) handleCreatePullRequest(w http.ResponseWriter, r *http.Request) {
	if s.cfg.Reviews == nil {
		http.Error(w, "review manager not configured", http.StatusServiceUnavailable)
		return
	}
	id := r.PathValue("id")
	var req review.CreatePRRequest
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 256*1024)).Decode(&req); err != nil {
		http.Error(w, "invalid json: "+err.Error(), http.StatusBadRequest)
		return
	}
	pr, err := s.cfg.Reviews.CreatePullRequest(r.Context(), id, req)
	if err != nil {
		writeReviewError(w, err)
		return
	}
	s.Publish("pull_request_created", id)
	writeJSON(w, http.StatusOK, pr)
}

func (s *Server) handleListAgentBackends(w http.ResponseWriter, r *http.Request) {
	if s.cfg.AgentEdits == nil {
		writeJSON(w, http.StatusOK, map[string]any{
			"defaultBackend": "agy",
			"backends":       agentedit.ListBackends("agy", ""),
		})
		return
	}
	rawRefresh := strings.ToLower(strings.TrimSpace(r.URL.Query().Get("refresh")))
	forceRefresh := rawRefresh == "1" || rawRefresh == "true" || rawRefresh == "yes"
	writeJSON(w, http.StatusOK, map[string]any{
		"defaultBackend": s.cfg.AgentEdits.DefaultBackend(),
		"backends":       s.cfg.AgentEdits.BackendsWithRefresh(r.Context(), forceRefresh),
	})
}

func (s *Server) handleListComments(w http.ResponseWriter, r *http.Request) {
	if s.cfg.Reviews == nil {
		http.Error(w, "review manager not configured", http.StatusServiceUnavailable)
		return
	}
	id := r.PathValue("id")
	commitSHA := r.URL.Query().Get("commitSha")
	comments, err := s.cfg.Reviews.ListComments(r.Context(), id, commitSHA)
	if err != nil {
		writeReviewError(w, err)
		return
	}
	if comments == nil {
		comments = []review.LineComment{}
	}
	writeJSON(w, http.StatusOK, map[string]any{"comments": comments})
}

func (s *Server) handleCreateComment(w http.ResponseWriter, r *http.Request) {
	if s.cfg.Reviews == nil {
		http.Error(w, "review manager not configured", http.StatusServiceUnavailable)
		return
	}
	id := r.PathValue("id")
	var req review.CreateCommentInput
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 128*1024)).Decode(&req); err != nil {
		http.Error(w, "invalid json: "+err.Error(), http.StatusBadRequest)
		return
	}
	comment, err := s.cfg.Reviews.CreateComment(r.Context(), id, req)
	if err != nil {
		writeReviewError(w, err)
		return
	}
	s.Publish("comment_created", id+":"+comment.ID)
	writeJSON(w, http.StatusCreated, comment)
}

func (s *Server) handleDeleteComment(w http.ResponseWriter, r *http.Request) {
	if s.cfg.Reviews == nil {
		http.Error(w, "review manager not configured", http.StatusServiceUnavailable)
		return
	}
	id := r.PathValue("id")
	commentID := r.PathValue("commentId")
	if err := s.cfg.Reviews.DeleteComment(r.Context(), id, commentID); err != nil {
		writeReviewError(w, err)
		return
	}
	s.Publish("comment_deleted", id+":"+commentID)
	writeJSON(w, http.StatusOK, map[string]any{"deleted": true, "id": commentID})
}

func (s *Server) handleListEdits(w http.ResponseWriter, r *http.Request) {
	if s.cfg.AgentEdits == nil {
		writeJSON(w, http.StatusOK, map[string]any{"jobs": []any{}})
		return
	}
	id := r.PathValue("id")
	jobs, err := s.cfg.AgentEdits.ListJobs(r.Context(), id)
	if err != nil {
		writeReviewError(w, err)
		return
	}
	if jobs == nil {
		jobs = []agentedit.Job{}
	}
	writeJSON(w, http.StatusOK, map[string]any{"jobs": jobs})
}

func (s *Server) handleStartEdit(w http.ResponseWriter, r *http.Request) {
	if s.cfg.AgentEdits == nil {
		http.Error(w, "agent editor not configured", http.StatusServiceUnavailable)
		return
	}
	id := r.PathValue("id")
	var req agentedit.StartEditRequest
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 128*1024)).Decode(&req); err != nil {
		http.Error(w, "invalid json: "+err.Error(), http.StatusBadRequest)
		return
	}
	job, err := s.cfg.AgentEdits.StartEdit(r.Context(), id, req)
	if err != nil {
		writeReviewError(w, err)
		return
	}
	writeJSON(w, http.StatusAccepted, job)
}

func (s *Server) handleEditCommitMessage(w http.ResponseWriter, r *http.Request) {
	if s.cfg.AgentEdits == nil {
		http.Error(w, "agent editor not configured", http.StatusServiceUnavailable)
		return
	}
	id := r.PathValue("id")
	var req agentedit.EditCommitMessageRequest
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 128*1024)).Decode(&req); err != nil {
		http.Error(w, "invalid json: "+err.Error(), http.StatusBadRequest)
		return
	}
	job, err := s.cfg.AgentEdits.EditCommitMessage(r.Context(), id, req)
	if err != nil {
		writeReviewError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, job)
}

func (s *Server) handleGetEdit(w http.ResponseWriter, r *http.Request) {
	if s.cfg.AgentEdits == nil {
		http.Error(w, "agent editor not configured", http.StatusServiceUnavailable)
		return
	}
	id := r.PathValue("id")
	jobID := r.PathValue("jobId")
	job, err := s.cfg.AgentEdits.GetJob(r.Context(), id, jobID)
	if err != nil {
		writeReviewError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, job)
}

func (s *Server) handleCancelEdit(w http.ResponseWriter, r *http.Request) {
	if s.cfg.AgentEdits == nil {
		http.Error(w, "agent editor not configured", http.StatusServiceUnavailable)
		return
	}
	id := r.PathValue("id")
	jobID := r.PathValue("jobId")
	job, err := s.cfg.AgentEdits.CancelJob(r.Context(), id, jobID)
	if err != nil {
		writeReviewError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, job)
}

func (s *Server) handleRevertEdit(w http.ResponseWriter, r *http.Request) {
	if s.cfg.AgentEdits == nil {
		http.Error(w, "agent editor not configured", http.StatusServiceUnavailable)
		return
	}
	id := r.PathValue("id")
	jobID := r.PathValue("jobId")
	job, err := s.cfg.AgentEdits.RevertJob(r.Context(), id, jobID)
	if err != nil {
		writeReviewError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, job)
}

func (s *Server) handleUpdateQueuedEdit(w http.ResponseWriter, r *http.Request) {
	if s.cfg.AgentEdits == nil {
		http.Error(w, "agent editor not configured", http.StatusServiceUnavailable)
		return
	}
	id := r.PathValue("id")
	jobID := r.PathValue("jobId")
	var req agentedit.UpdateQueuedEditRequest
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 128*1024)).Decode(&req); err != nil {
		http.Error(w, "invalid json: "+err.Error(), http.StatusBadRequest)
		return
	}
	job, err := s.cfg.AgentEdits.EditQueuedJob(r.Context(), id, jobID, req)
	if err != nil {
		writeReviewError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, job)
}

func (s *Server) handleReorderQueuedEdits(w http.ResponseWriter, r *http.Request) {
	if s.cfg.AgentEdits == nil {
		http.Error(w, "agent editor not configured", http.StatusServiceUnavailable)
		return
	}
	id := r.PathValue("id")
	var req agentedit.ReorderQueuedEditsRequest
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 64*1024)).Decode(&req); err != nil {
		http.Error(w, "invalid json: "+err.Error(), http.StatusBadRequest)
		return
	}
	jobs, err := s.cfg.AgentEdits.ReorderQueuedJobs(r.Context(), id, req)
	if err != nil {
		writeReviewError(w, err)
		return
	}
	if jobs == nil {
		jobs = []agentedit.Job{}
	}
	writeJSON(w, http.StatusOK, map[string]any{"jobs": jobs})
}

func (s *Server) handleListQuestions(w http.ResponseWriter, r *http.Request) {
	if s.cfg.AgentEdits == nil {
		writeJSON(w, http.StatusOK, map[string]any{"questions": []any{}})
		return
	}
	id := r.PathValue("id")
	commitSHA := r.URL.Query().Get("commitSha")
	questions, err := s.cfg.AgentEdits.ListQuestions(r.Context(), id, commitSHA)
	if err != nil {
		writeReviewError(w, err)
		return
	}
	if questions == nil {
		questions = []agentedit.Question{}
	}
	writeJSON(w, http.StatusOK, map[string]any{"questions": questions})
}

func (s *Server) handleStartQuestion(w http.ResponseWriter, r *http.Request) {
	if s.cfg.AgentEdits == nil {
		http.Error(w, "agent editor not configured", http.StatusServiceUnavailable)
		return
	}
	id := r.PathValue("id")
	var req agentedit.StartQuestionRequest
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 128*1024)).Decode(&req); err != nil {
		http.Error(w, "invalid json: "+err.Error(), http.StatusBadRequest)
		return
	}
	q, err := s.cfg.AgentEdits.StartQuestion(r.Context(), id, req)
	if err != nil {
		writeReviewError(w, err)
		return
	}
	writeJSON(w, http.StatusAccepted, q)
}

func (s *Server) handleGetQuestion(w http.ResponseWriter, r *http.Request) {
	if s.cfg.AgentEdits == nil {
		http.Error(w, "agent editor not configured", http.StatusServiceUnavailable)
		return
	}
	id := r.PathValue("id")
	questionID := r.PathValue("questionId")
	q, err := s.cfg.AgentEdits.GetQuestion(r.Context(), id, questionID)
	if err != nil {
		writeReviewError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, q)
}

func (s *Server) handleFollowUpQuestion(w http.ResponseWriter, r *http.Request) {
	if s.cfg.AgentEdits == nil {
		http.Error(w, "agent editor not configured", http.StatusServiceUnavailable)
		return
	}
	id := r.PathValue("id")
	questionID := r.PathValue("questionId")
	var req agentedit.FollowUpQuestionRequest
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 128*1024)).Decode(&req); err != nil {
		http.Error(w, "invalid json: "+err.Error(), http.StatusBadRequest)
		return
	}
	q, err := s.cfg.AgentEdits.AskFollowUp(r.Context(), id, questionID, req)
	if err != nil {
		writeReviewError(w, err)
		return
	}
	writeJSON(w, http.StatusAccepted, q)
}

func (s *Server) handleFixFromQuestion(w http.ResponseWriter, r *http.Request) {
	if s.cfg.AgentEdits == nil {
		http.Error(w, "agent editor not configured", http.StatusServiceUnavailable)
		return
	}
	id := r.PathValue("id")
	questionID := r.PathValue("questionId")
	var req agentedit.FixFromQuestionRequest
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 128*1024)).Decode(&req); err != nil && !errors.Is(err, io.EOF) {
		http.Error(w, "invalid json: "+err.Error(), http.StatusBadRequest)
		return
	}
	job, err := s.cfg.AgentEdits.StartFixFromQuestion(r.Context(), id, questionID, req)
	if err != nil {
		writeReviewError(w, err)
		return
	}
	writeJSON(w, http.StatusAccepted, job)
}

func (s *Server) handleCancelQuestion(w http.ResponseWriter, r *http.Request) {
	if s.cfg.AgentEdits == nil {
		http.Error(w, "agent editor not configured", http.StatusServiceUnavailable)
		return
	}
	id := r.PathValue("id")
	questionID := r.PathValue("questionId")
	q, err := s.cfg.AgentEdits.CancelQuestion(r.Context(), id, questionID)
	if err != nil {
		writeReviewError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, q)
}

func (s *Server) handleUpdateQueuedQuestionTurn(w http.ResponseWriter, r *http.Request) {
	if s.cfg.AgentEdits == nil {
		http.Error(w, "agent editor not configured", http.StatusServiceUnavailable)
		return
	}
	id := r.PathValue("id")
	questionID := r.PathValue("questionId")
	turnID := r.PathValue("turnId")
	var req agentedit.UpdateQueuedTurnRequest
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 128*1024)).Decode(&req); err != nil {
		http.Error(w, "invalid json: "+err.Error(), http.StatusBadRequest)
		return
	}
	q, err := s.cfg.AgentEdits.EditQueuedQuestionTurn(r.Context(), id, questionID, turnID, req)
	if err != nil {
		writeReviewError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, q)
}

func (s *Server) handleCancelQuestionTurn(w http.ResponseWriter, r *http.Request) {
	if s.cfg.AgentEdits == nil {
		http.Error(w, "agent editor not configured", http.StatusServiceUnavailable)
		return
	}
	id := r.PathValue("id")
	questionID := r.PathValue("questionId")
	turnID := r.PathValue("turnId")
	q, err := s.cfg.AgentEdits.CancelQuestionTurn(r.Context(), id, questionID, turnID)
	if err != nil {
		writeReviewError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, q)
}

func (s *Server) handleReorderQuestionQueue(w http.ResponseWriter, r *http.Request) {
	if s.cfg.AgentEdits == nil {
		http.Error(w, "agent editor not configured", http.StatusServiceUnavailable)
		return
	}
	id := r.PathValue("id")
	questionID := r.PathValue("questionId")
	var req agentedit.ReorderQuestionQueueRequest
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 64*1024)).Decode(&req); err != nil {
		http.Error(w, "invalid json: "+err.Error(), http.StatusBadRequest)
		return
	}
	res, err := s.cfg.AgentEdits.ReorderQuestionQueue(r.Context(), id, questionID, req)
	if err != nil {
		writeReviewError(w, err)
		return
	}
	if res.Jobs == nil {
		res.Jobs = []agentedit.Job{}
	}
	writeJSON(w, http.StatusOK, res)
}

func (s *Server) handleDeleteQuestion(w http.ResponseWriter, r *http.Request) {
	if s.cfg.AgentEdits == nil {
		http.Error(w, "agent editor not configured", http.StatusServiceUnavailable)
		return
	}
	id := r.PathValue("id")
	questionID := r.PathValue("questionId")
	if err := s.cfg.AgentEdits.DeleteQuestion(r.Context(), id, questionID); err != nil {
		writeReviewError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"deleted": true, "id": questionID})
}

func (s *Server) handleListRepos(w http.ResponseWriter, r *http.Request) {
	if s.cfg.Reviews == nil {
		writeJSON(w, http.StatusOK, map[string]any{"repos": []any{}})
		return
	}
	repos, err := s.cfg.Reviews.ListRepos(r.Context())
	if err != nil {
		writeReviewError(w, err)
		return
	}
	if repos == nil {
		repos = []review.RepoInfo{}
	}
	writeJSON(w, http.StatusOK, map[string]any{"repos": repos})
}

func (s *Server) handleListRepoRefs(w http.ResponseWriter, r *http.Request) {
	if s.cfg.Reviews == nil {
		http.Error(w, "review manager not configured", http.StatusServiceUnavailable)
		return
	}
	repoPath := strings.TrimSpace(r.URL.Query().Get("repoPath"))
	if repoPath == "" {
		http.Error(w, "repoPath query parameter is required", http.StatusBadRequest)
		return
	}
	info, refs, err := s.cfg.Reviews.ListRepoBaseRefs(r.Context(), repoPath)
	if err != nil {
		writeReviewError(w, err)
		return
	}
	if refs == nil {
		refs = []string{}
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"repo":           info,
		"defaultBaseRef": info.DefaultBaseRef,
		"refs":           refs,
	})
}

func (s *Server) handleListFS(w http.ResponseWriter, r *http.Request) {
	if s.cfg.Reviews == nil {
		http.Error(w, "review manager not configured", http.StatusServiceUnavailable)
		return
	}
	rawPath := r.URL.Query().Get("path")
	showHiddenRaw := strings.ToLower(strings.TrimSpace(r.URL.Query().Get("showHidden")))
	showHidden := showHiddenRaw == "1" || showHiddenRaw == "true" || showHiddenRaw == "yes"

	listing, err := s.cfg.Reviews.ListDirectory(r.Context(), rawPath, showHidden)
	if err != nil {
		writeReviewError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, listing)
}

func (s *Server) handleReadFSFile(w http.ResponseWriter, r *http.Request) {
	if s.cfg.Reviews == nil {
		http.Error(w, "review manager not configured", http.StatusServiceUnavailable)
		return
	}
	rawPath := strings.TrimSpace(r.URL.Query().Get("path"))
	if rawPath == "" {
		http.Error(w, "path query parameter is required", http.StatusBadRequest)
		return
	}
	var startLine, endLine int
	if rawStart := strings.TrimSpace(r.URL.Query().Get("start")); rawStart != "" {
		n, err := strconv.Atoi(rawStart)
		if err != nil || n < 1 {
			http.Error(w, "invalid start query param: must be >= 1", http.StatusBadRequest)
			return
		}
		startLine = n
	}
	if rawEnd := strings.TrimSpace(r.URL.Query().Get("end")); rawEnd != "" {
		n, err := strconv.Atoi(rawEnd)
		if err != nil || n < 1 {
			http.Error(w, "invalid end query param: must be >= 1", http.StatusBadRequest)
			return
		}
		endLine = n
	}
	if startLine > 0 && endLine > 0 && endLine < startLine {
		http.Error(w, "invalid range: end must be >= start", http.StatusBadRequest)
		return
	}
	fc, err := s.cfg.Reviews.ReadFSFile(r.Context(), rawPath, startLine, endLine)
	if err != nil {
		writeReviewError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, fc)
}

func (s *Server) handleReadFSRawFile(w http.ResponseWriter, r *http.Request) {
	if s.cfg.Reviews == nil {
		http.Error(w, "review manager not configured", http.StatusServiceUnavailable)
		return
	}
	rawPath := strings.TrimSpace(r.URL.Query().Get("path"))
	if rawPath == "" {
		http.Error(w, "path query parameter is required", http.StatusBadRequest)
		return
	}
	data, mimeType, _, err := s.cfg.Reviews.ReadFSRawFile(r.Context(), rawPath)
	if err != nil {
		writeReviewError(w, err)
		return
	}
	w.Header().Set("Content-Type", mimeType)
	w.Header().Set("X-Content-Type-Options", "nosniff")
	w.Header().Set("Content-Length", strconv.Itoa(len(data)))
	w.WriteHeader(http.StatusOK)
	_, _ = w.Write(data)
}

func (s *Server) handleSearchFS(w http.ResponseWriter, r *http.Request) {
	if s.cfg.Reviews == nil {
		http.Error(w, "review manager not configured", http.StatusServiceUnavailable)
		return
	}
	rawRoot := r.URL.Query().Get("root")
	query := r.URL.Query().Get("q")
	showHiddenRaw := strings.ToLower(strings.TrimSpace(r.URL.Query().Get("showHidden")))
	showHidden := showHiddenRaw == "1" || showHiddenRaw == "true" || showHiddenRaw == "yes"
	limit := 0
	if rawLimit := strings.TrimSpace(r.URL.Query().Get("limit")); rawLimit != "" {
		n, err := strconv.Atoi(rawLimit)
		if err != nil || n < 1 {
			http.Error(w, "invalid limit query param: must be >= 1", http.StatusBadRequest)
			return
		}
		limit = n
	}
	res, err := s.cfg.Reviews.SearchFS(r.Context(), rawRoot, query, showHidden, limit)
	if err != nil {
		writeReviewError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, res)
}

func (s *Server) handleListSessions(w http.ResponseWriter, r *http.Request) {
	if s.cfg.AgentEdits == nil {
		writeJSON(w, http.StatusOK, map[string]any{"queuePaused": false, "sessions": []any{}})
		return
	}
	st, err := s.cfg.AgentEdits.ListWorkSessions()
	if err != nil {
		writeReviewError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, st)
}

func (s *Server) handleCreateSession(w http.ResponseWriter, r *http.Request) {
	if s.cfg.AgentEdits == nil {
		http.Error(w, "agent editor not configured", http.StatusServiceUnavailable)
		return
	}
	var req agentedit.CreateWorkSessionRequest
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 256*1024)).Decode(&req); err != nil {
		http.Error(w, "invalid json: "+err.Error(), http.StatusBadRequest)
		return
	}
	sess, err := s.cfg.AgentEdits.CreateWorkSession(r.Context(), req)
	if err != nil {
		writeReviewError(w, err)
		return
	}
	writeJSON(w, http.StatusAccepted, sess)
}

func (s *Server) handleSetSessionQueuePaused(w http.ResponseWriter, r *http.Request) {
	if s.cfg.AgentEdits == nil {
		http.Error(w, "agent editor not configured", http.StatusServiceUnavailable)
		return
	}
	var req struct {
		Paused bool `json:"paused"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 16*1024)).Decode(&req); err != nil {
		http.Error(w, "invalid json: "+err.Error(), http.StatusBadRequest)
		return
	}
	st, err := s.cfg.AgentEdits.SetWorkQueuePaused(req.Paused)
	if err != nil {
		writeReviewError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, st)
}

func (s *Server) handleReorderSessions(w http.ResponseWriter, r *http.Request) {
	if s.cfg.AgentEdits == nil {
		http.Error(w, "agent editor not configured", http.StatusServiceUnavailable)
		return
	}
	var req agentedit.ReorderWorkSessionsRequest
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 64*1024)).Decode(&req); err != nil {
		http.Error(w, "invalid json: "+err.Error(), http.StatusBadRequest)
		return
	}
	st, err := s.cfg.AgentEdits.ReorderQueuedWorkSessions(req)
	if err != nil {
		writeReviewError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, st)
}

func (s *Server) handleGetSession(w http.ResponseWriter, r *http.Request) {
	if s.cfg.AgentEdits == nil {
		http.Error(w, "agent editor not configured", http.StatusServiceUnavailable)
		return
	}
	sessionID := r.PathValue("sessionId")
	sess, err := s.cfg.AgentEdits.GetWorkSession(sessionID)
	if err != nil {
		writeReviewError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, sess)
}

func (s *Server) handleUpdateSession(w http.ResponseWriter, r *http.Request) {
	if s.cfg.AgentEdits == nil {
		http.Error(w, "agent editor not configured", http.StatusServiceUnavailable)
		return
	}
	sessionID := r.PathValue("sessionId")
	var req agentedit.UpdateWorkSessionRequest
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 256*1024)).Decode(&req); err != nil {
		http.Error(w, "invalid json: "+err.Error(), http.StatusBadRequest)
		return
	}
	sess, err := s.cfg.AgentEdits.UpdateQueuedWorkSession(r.Context(), sessionID, req)
	if err != nil {
		writeReviewError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, sess)
}

func (s *Server) handleStartQueuedSession(w http.ResponseWriter, r *http.Request) {
	if s.cfg.AgentEdits == nil {
		http.Error(w, "agent editor not configured", http.StatusServiceUnavailable)
		return
	}
	sessionID := r.PathValue("sessionId")
	sess, err := s.cfg.AgentEdits.StartQueuedWorkSession(sessionID)
	if err != nil {
		writeReviewError(w, err)
		return
	}
	writeJSON(w, http.StatusAccepted, sess)
}

func (s *Server) handleCancelSession(w http.ResponseWriter, r *http.Request) {
	if s.cfg.AgentEdits == nil {
		http.Error(w, "agent editor not configured", http.StatusServiceUnavailable)
		return
	}
	sessionID := r.PathValue("sessionId")
	sess, err := s.cfg.AgentEdits.CancelWorkSession(sessionID)
	if err != nil {
		writeReviewError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, sess)
}

func (s *Server) handleSettleSession(w http.ResponseWriter, r *http.Request) {
	if s.cfg.AgentEdits == nil {
		http.Error(w, "agent editor not configured", http.StatusServiceUnavailable)
		return
	}
	sessionID := r.PathValue("sessionId")
	var req struct {
		Settled bool `json:"settled"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 16*1024)).Decode(&req); err != nil {
		http.Error(w, "invalid json: "+err.Error(), http.StatusBadRequest)
		return
	}
	sess, err := s.cfg.AgentEdits.SetWorkSessionSettled(sessionID, req.Settled)
	if err != nil {
		writeReviewError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, sess)
}

func (s *Server) handleDeleteSession(w http.ResponseWriter, r *http.Request) {
	if s.cfg.AgentEdits == nil {
		http.Error(w, "agent editor not configured", http.StatusServiceUnavailable)
		return
	}
	sessionID := r.PathValue("sessionId")
	removeWT := strings.EqualFold(strings.TrimSpace(r.URL.Query().Get("removeWorktree")), "true")
	if err := s.cfg.AgentEdits.DeleteWorkSession(sessionID, removeWT); err != nil {
		writeReviewError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"deleted": true, "id": sessionID})
}

func (s *Server) handleAddSessionTurn(w http.ResponseWriter, r *http.Request) {
	if s.cfg.AgentEdits == nil {
		http.Error(w, "agent editor not configured", http.StatusServiceUnavailable)
		return
	}
	sessionID := r.PathValue("sessionId")
	var req agentedit.AddWorkSessionTurnRequest
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 256*1024)).Decode(&req); err != nil {
		http.Error(w, "invalid json: "+err.Error(), http.StatusBadRequest)
		return
	}
	sess, err := s.cfg.AgentEdits.AddWorkSessionTurn(r.Context(), sessionID, req)
	if err != nil {
		writeReviewError(w, err)
		return
	}
	writeJSON(w, http.StatusAccepted, sess)
}

func (s *Server) handleUpdateSessionTurn(w http.ResponseWriter, r *http.Request) {
	if s.cfg.AgentEdits == nil {
		http.Error(w, "agent editor not configured", http.StatusServiceUnavailable)
		return
	}
	sessionID := r.PathValue("sessionId")
	turnID := r.PathValue("turnId")
	var req agentedit.UpdateWorkSessionTurnRequest
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 256*1024)).Decode(&req); err != nil {
		http.Error(w, "invalid json: "+err.Error(), http.StatusBadRequest)
		return
	}
	sess, err := s.cfg.AgentEdits.UpdateQueuedWorkSessionTurn(sessionID, turnID, req)
	if err != nil {
		writeReviewError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, sess)
}

func (s *Server) handleCancelSessionTurn(w http.ResponseWriter, r *http.Request) {
	if s.cfg.AgentEdits == nil {
		http.Error(w, "agent editor not configured", http.StatusServiceUnavailable)
		return
	}
	sessionID := r.PathValue("sessionId")
	turnID := r.PathValue("turnId")
	sess, err := s.cfg.AgentEdits.CancelWorkSessionTurn(sessionID, turnID)
	if err != nil {
		writeReviewError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, sess)
}

func (s *Server) handleReorderSessionTurns(w http.ResponseWriter, r *http.Request) {
	if s.cfg.AgentEdits == nil {
		http.Error(w, "agent editor not configured", http.StatusServiceUnavailable)
		return
	}
	sessionID := r.PathValue("sessionId")
	var req agentedit.ReorderWorkSessionTurnsRequest
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 64*1024)).Decode(&req); err != nil {
		http.Error(w, "invalid json: "+err.Error(), http.StatusBadRequest)
		return
	}
	sess, err := s.cfg.AgentEdits.ReorderWorkSessionTurns(sessionID, req)
	if err != nil {
		writeReviewError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, sess)
}

func writeReviewError(w http.ResponseWriter, err error) {
	switch {
	case errors.Is(err, review.ErrReviewNotFound),
		errors.Is(err, review.ErrCommentNotFound),
		errors.Is(err, review.ErrRemoteNotFound),
		errors.Is(err, review.ErrFSNotFound),
		errors.Is(err, agentedit.ErrJobNotFound),
		errors.Is(err, agentedit.ErrQuestionNotFound),
		errors.Is(err, agentedit.ErrSessionNotFound),
		errors.Is(err, agentedit.ErrSessionTurnNotFound):
		http.Error(w, err.Error(), http.StatusNotFound)
	case errors.Is(err, review.ErrSensitiveRefused),
		errors.Is(err, review.ErrRepoNotAllowed),
		errors.Is(err, review.ErrFSPathNotAllowed),
		errors.Is(err, outbound.ErrPushHostDenied):
		http.Error(w, err.Error(), http.StatusForbidden)
	case errors.Is(err, review.ErrFSFileTooLarge):
		http.Error(w, err.Error(), http.StatusRequestEntityTooLarge)
	case errors.Is(err, review.ErrGHUnavailable):
		http.Error(w, err.Error(), http.StatusServiceUnavailable)
	case errors.Is(err, review.ErrHeadMoved),
		errors.Is(err, review.ErrCommitNotInBranch),
		errors.Is(err, review.ErrNotAllApproved),
		errors.Is(err, review.ErrForcePushRequired),
		errors.Is(err, review.ErrRejectedCommits),
		errors.Is(err, review.ErrPRBranchNotPushed),
		errors.Is(err, review.ErrCommentRunning),
		errors.Is(err, agentedit.ErrEditInProgress),
		errors.Is(err, agentedit.ErrWorktreeDirty),
		errors.Is(err, agentedit.ErrNotRevertible),
		errors.Is(err, agentedit.ErrNotCancellable),
		errors.Is(err, agentedit.ErrMergeCommitTarget),
		errors.Is(err, agentedit.ErrMergeCommitInRange),
		errors.Is(err, agentedit.ErrDetachedHead),
		errors.Is(err, agentedit.ErrRebaseConflict),
		errors.Is(err, agentedit.ErrNoMessageChanges),
		errors.Is(err, agentedit.ErrQuestionRunning),
		errors.Is(err, agentedit.ErrQuestionNotCancellable),
		errors.Is(err, agentedit.ErrNotQueued),
		errors.Is(err, agentedit.ErrCommentInUse),
		errors.Is(err, agentedit.ErrSessionRunning),
		errors.Is(err, agentedit.ErrSessionNotCancellable),
		errors.Is(err, agentedit.ErrSessionNotQueued),
		errors.Is(err, agentedit.ErrSessionWorkspaceLocked):
		http.Error(w, err.Error(), http.StatusConflict)
	default:
		http.Error(w, err.Error(), http.StatusBadRequest)
	}
}

func (s *Server) eventsAfter(after int64) []Event {
	s.mu.Lock()
	defer s.mu.Unlock()
	var out []Event
	for _, ev := range s.events {
		if ev.Seq > after {
			out = append(out, ev)
		}
	}
	return out
}

func (s *Server) subscribe() (chan Event, func()) {
	ch := make(chan Event, 64)
	s.mu.Lock()
	s.subs[ch] = struct{}{}
	s.mu.Unlock()
	return ch, func() {
		s.mu.Lock()
		delete(s.subs, ch)
		s.mu.Unlock()
	}
}

func (s *Server) handleEvents(w http.ResponseWriter, r *http.Request) {
	var after int64
	if raw := r.URL.Query().Get("after"); raw != "" {
		n, err := strconv.ParseInt(raw, 10, 64)
		if err != nil || n < 0 {
			http.Error(w, "invalid after parameter", http.StatusBadRequest)
			return
		}
		after = n
	}

	if r.URL.Query().Get("mode") == "poll" {
		timeout := 25 * time.Second
		if raw := r.URL.Query().Get("timeoutMs"); raw != "" {
			if ms, err := strconv.Atoi(raw); err == nil && ms > 0 && ms <= 60000 {
				timeout = time.Duration(ms) * time.Millisecond
			}
		}
		ch, unsub := s.subscribe()
		defer unsub()
		if backlog := s.eventsAfter(after); len(backlog) > 0 {
			writeJSON(w, http.StatusOK, map[string]any{"events": backlog})
			return
		}
		timer := time.NewTimer(timeout)
		defer timer.Stop()
		select {
		case ev := <-ch:
			if ev.Seq > after {
				writeJSON(w, http.StatusOK, map[string]any{"events": []Event{ev}})
				return
			}
			writeJSON(w, http.StatusOK, map[string]any{"events": []Event{}})
		case <-timer.C:
			writeJSON(w, http.StatusOK, map[string]any{"events": []Event{}})
		case <-s.shutdownCh:
			writeJSON(w, http.StatusOK, map[string]any{"events": []Event{}})
		case <-r.Context().Done():
			return
		}
		return
	}

	flusher, ok := w.(http.Flusher)
	if !ok {
		http.Error(w, "streaming unsupported", http.StatusInternalServerError)
		return
	}

	ch, unsub := s.subscribe()
	defer unsub()

	w.Header().Set("Content-Type", "text/event-stream")
	w.Header().Set("X-Accel-Buffering", "no")
	w.WriteHeader(http.StatusOK)

	writeEvent := func(ev Event) error {
		b, err := json.Marshal(ev)
		if err != nil {
			return err
		}
		if _, err := fmt.Fprintf(w, "id: %d\nevent: %s\ndata: %s\n\n", ev.Seq, ev.Kind, b); err != nil {
			return err
		}
		flusher.Flush()
		return nil
	}

	lastSent := after
	for _, ev := range s.eventsAfter(after) {
		if err := writeEvent(ev); err != nil {
			return
		}
		lastSent = ev.Seq
	}
	flusher.Flush()

	hb := time.NewTicker(s.cfg.HeartbeatInterval)
	defer hb.Stop()

	for {
		select {
		case ev := <-ch:
			if ev.Seq <= lastSent {
				continue
			}
			if err := writeEvent(ev); err != nil {
				return
			}
			lastSent = ev.Seq
		case <-hb.C:
			if _, err := fmt.Fprintf(w, ": heartbeat %d\n\n", time.Now().Unix()); err != nil {
				return
			}
			flusher.Flush()
		case <-s.shutdownCh:
			return
		case <-r.Context().Done():
			return
		}
	}
}

func (s *Server) handleTranscribeStatus(w http.ResponseWriter, r *http.Request) {
	if s.cfg.Transcriber == nil {
		writeJSON(w, http.StatusOK, transcribe.Status{
			Available: false,
			Engine:    "none",
			Error:     "server transcription not configured",
		})
		return
	}
	writeJSON(w, http.StatusOK, s.cfg.Transcriber.Status(r.Context()))
}

func (s *Server) handleTranscribe(w http.ResponseWriter, r *http.Request) {
	if s.cfg.Transcriber == nil {
		http.Error(w, "server transcription not configured", http.StatusServiceUnavailable)
		return
	}
	const maxUploadBytes = 25 << 20 // 25 MiB
	r.Body = http.MaxBytesReader(w, r.Body, maxUploadBytes)
	if err := r.ParseMultipartForm(8 << 20); err != nil {
		var maxErr *http.MaxBytesError
		if errors.As(err, &maxErr) {
			http.Error(w, "audio upload exceeds 25 MiB limit", http.StatusRequestEntityTooLarge)
			return
		}
		http.Error(w, "invalid multipart form: "+err.Error(), http.StatusBadRequest)
		return
	}
	if r.MultipartForm != nil {
		defer r.MultipartForm.RemoveAll()
	}

	file, hdr, err := r.FormFile("file")
	if err != nil {
		http.Error(w, "missing audio file field: "+err.Error(), http.StatusBadRequest)
		return
	}
	defer file.Close()

	var hints []string
	if rawHints := strings.TrimSpace(r.FormValue("hints")); rawHints != "" {
		var parsed []string
		if strings.HasPrefix(rawHints, "[") && json.Unmarshal([]byte(rawHints), &parsed) == nil {
			hints = append(hints, parsed...)
		} else {
			for _, part := range strings.Split(rawHints, ",") {
				if p := strings.TrimSpace(part); p != "" {
					hints = append(hints, p)
				}
			}
		}
	}
	if r.MultipartForm != nil {
		for _, h := range r.MultipartForm.Value["hint"] {
			if p := strings.TrimSpace(h); p != "" {
				hints = append(hints, p)
			}
		}
	}

	res, err := s.cfg.Transcriber.Transcribe(r.Context(), transcribe.Request{
		Audio:    file,
		Filename: hdr.Filename,
		Prompt:   r.FormValue("prompt"),
		Hints:    hints,
		Language: r.FormValue("language"),
	})
	if err != nil {
		if errors.Is(err, context.Canceled) {
			return
		}
		if errors.Is(err, transcribe.ErrAudioTooLarge) {
			http.Error(w, err.Error(), http.StatusRequestEntityTooLarge)
			return
		}
		if errors.Is(err, transcribe.ErrUnavailable) {
			http.Error(w, err.Error(), http.StatusServiceUnavailable)
			return
		}
		http.Error(w, err.Error(), http.StatusBadRequest)
		return
	}
	writeJSON(w, http.StatusOK, res)
}

func writeJSON(w http.ResponseWriter, status int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(v)
}
