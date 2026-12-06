package api

import (
	"crypto/subtle"
	"encoding/json"
	"fmt"
	"net/http"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/kcalvinalvin/revue/server/internal/diff"
	"github.com/kcalvinalvin/revue/server/internal/tunables"
)

// Event is a sequenced server event delivered over SSE or long polling (Experiment A3).
type Event struct {
	Seq       int64  `json:"seq"`
	Kind      string `json:"kind"`
	Message   string `json:"message,omitempty"`
	Timestamp int64  `json:"timestampNs"`
}

// Config configures the Stage 1 revued HTTP server.
type Config struct {
	AllowedTailscaleUser string
	BearerToken          string
	Tunables             tunables.Config
	Fixture              *diff.ReviewFixture
	HeartbeatInterval    time.Duration
}

// Server serves the Stage 1 revue API on loopback behind tailscale serve.
type Server struct {
	cfg     Config
	mux     *http.ServeMux
	pingSeq atomic.Int64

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
		cfg:      cfg,
		mux:      http.NewServeMux(),
		tunables: cfg.Tunables,
		nextSeq:  1,
		subs:     make(map[chan Event]struct{}),
	}
	s.Publish("server_ready", "stage1")

	s.mux.HandleFunc("GET /v1/health", s.handleHealth)
	s.mux.HandleFunc("GET /v1/ping", s.handlePing)
	s.mux.HandleFunc("GET /v1/tunables", s.handleTunables)
	s.mux.HandleFunc("GET /v1/fixture", s.handleFixture)
	s.mux.HandleFunc("GET /v1/events", s.handleEvents)
	return s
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
		"stage":  1,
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

	// Long-polling fallback (?mode=poll) for Experiment A3 if SSE stalls through tailscale serve.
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
		case <-r.Context().Done():
			return
		}
	}
}

func writeJSON(w http.ResponseWriter, status int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(v)
}
