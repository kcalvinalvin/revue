package main

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"log"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"strings"
	"syscall"
	"time"

	"github.com/kcalvinalvin/revue/server/internal/agentedit"
	"github.com/kcalvinalvin/revue/server/internal/api"
	"github.com/kcalvinalvin/revue/server/internal/broker"
	"github.com/kcalvinalvin/revue/server/internal/diff"
	"github.com/kcalvinalvin/revue/server/internal/review"
	"github.com/kcalvinalvin/revue/server/internal/transcribe"
	"github.com/kcalvinalvin/revue/server/internal/tunables"
)

func main() {
	home, _ := os.UserHomeDir()
	runWorkerDir := flag.String("run-worker", "", "internal: execute one detached agent run directory and exit")
	listen := flag.String("listen", "127.0.0.1:8790", "loopback listen address")
	stateDir := flag.String("state", filepath.Join(home, ".local/share/revue"), "durable state directory")
	scanRootsCSV := flag.String("scan-roots", filepath.Join(home, "bitcoin-projects"), "comma-separated directories to auto-discover git repos")
	sensitiveCSV := flag.String("sensitive", "", "comma-separated clone paths refused until Stage 6")
	shellsDir := flag.String("shells", filepath.Join(home, "bitcoin-projects/revue/server/shells"), "directory of server-owned nix shell files")
	fixturePath := flag.String("fixture", filepath.Join(home, "bitcoin-projects/revue/fixtures/btcd-12-commits.json"), "optional Stage 1 fixture JSON")
	tunablesPath := flag.String("tunables", "", "optional path to tunables JSON override")
	allowedUser := flag.String("allowed-user", "", "required Tailscale-User-Login header (optional in local dev)")
	tokenFile := flag.String("token-file", "", "optional path to bearer token file (mode 0600)")
	agentBackend := flag.String("agent-backend", "agy", "default coding agent CLI for in-app commit edits (agy, claude, codex, opencode)")
	agentModel := flag.String("agent-model", "", "optional default model override for the coding agent")
	agentEffort := flag.String("agent-effort", "", "optional default reasoning effort for Antigravity (low, medium, high, xhigh, max)")
	agentTimeout := flag.Duration("agent-timeout", 10*time.Minute, "timeout per in-app agent edit job")
	whisperURL := flag.String("whisper-url", "http://127.0.0.1:8791", "loopback whisper-server URL for POST /v1/transcribe (empty disables)")
	whisperModel := flag.String("whisper-model", "large-v3-turbo-q8_0", "display name of the whisper model served at -whisper-url")
	flag.Parse()

	if dir := strings.TrimSpace(*runWorkerDir); dir != "" {
		if err := agentedit.RunWorker(dir); err != nil {
			log.Fatalf("revued worker %s: %v", dir, err)
		}
		return
	}

	var fix *diff.ReviewFixture
	if *fixturePath != "" {
		if b, err := os.ReadFile(*fixturePath); err == nil {
			var parsed diff.ReviewFixture
			if err := json.Unmarshal(b, &parsed); err == nil {
				fix = &parsed
			}
		}
	}

	t := tunables.Default()
	if *tunablesPath != "" {
		b, err := os.ReadFile(*tunablesPath)
		if err != nil {
			log.Fatalf("read tunables %s: %v", *tunablesPath, err)
		}
		if err := json.Unmarshal(b, &t); err != nil {
			log.Fatalf("parse tunables %s: %v", *tunablesPath, err)
		}
	}

	var token string
	if *tokenFile != "" {
		fi, err := os.Stat(*tokenFile)
		if err != nil {
			log.Fatalf("stat token file: %v", err)
		}
		if fi.Mode().Perm()&0077 != 0 {
			log.Fatalf("refusing token file %s with group/world permissions %o", *tokenFile, fi.Mode().Perm())
		}
		b, err := os.ReadFile(*tokenFile)
		if err != nil {
			log.Fatalf("read token file: %v", err)
		}
		token = strings.TrimSpace(string(b))
	}

	mgr, err := review.NewManager(*stateDir, splitCSV(*scanRootsCSV), splitCSV(*sensitiveCSV), nil)
	if err != nil {
		log.Fatalf("init review manager: %v", err)
	}
	lspBroker := broker.NewBroker(*stateDir, *shellsDir)
	defer lspBroker.Close()

	agentMgr, err := agentedit.NewManager(agentedit.Config{
		StateDir:       *stateDir,
		Reviews:        mgr,
		DefaultBackend: *agentBackend,
		DefaultModel:   *agentModel,
		DefaultEffort:  *agentEffort,
		Timeout:        *agentTimeout,
	})
	if err != nil {
		log.Fatalf("init agent editor: %v", err)
	}

	var transcriber transcribe.Transcriber
	if trimmed := strings.TrimSpace(*whisperURL); trimmed != "" {
		transcriber = transcribe.NewWhisperClient(trimmed, *whisperModel)
	}

	srv := api.NewServer(api.Config{
		AllowedTailscaleUser: *allowedUser,
		BearerToken:          token,
		Tunables:             t,
		Fixture:              fix,
		Reviews:              mgr,
		Broker:               lspBroker,
		AgentEdits:           agentMgr,
		Transcriber:          transcriber,
		HeartbeatInterval:    15 * time.Second,
	})

	httpSrv := &http.Server{
		Addr:              *listen,
		Handler:           srv,
		ReadHeaderTimeout: 10 * time.Second,
	}
	fmt.Printf("revued (Stage 2+Edit) listening on http://%s (state=%s, scan=%s, agent=%s, whisper=%s)\n", *listen, *stateDir, *scanRootsCSV, agentMgr.DefaultBackend(), strings.TrimSpace(*whisperURL))

	sigCtx, stopSignals := signal.NotifyContext(context.Background(), syscall.SIGTERM, syscall.SIGINT)
	defer stopSignals()

	serveErrCh := make(chan error, 1)
	go func() {
		if err := httpSrv.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
			serveErrCh <- err
		}
		close(serveErrCh)
	}()

	select {
	case err := <-serveErrCh:
		if err != nil {
			log.Fatalf("http server: %v", err)
		}
	case <-sigCtx.Done():
		log.Printf("revued shutting down gracefully (detached agents continue running)...")
		// Unblock any open SSE / long-poll /v1/events streams first so HTTP shutdown returns promptly.
		srv.Close()
		httpCtx, httpCancel := context.WithTimeout(context.Background(), 5*time.Second)
		_ = httpSrv.Shutdown(httpCtx)
		httpCancel()

		// Give agentMgr its own independent budget so HTTP draining never starves critical git-apply completion.
		agentCtx, agentCancel := context.WithTimeout(context.Background(), 10*time.Second)
		agentMgr.Shutdown(agentCtx)
		agentCancel()
	}
}

func splitCSV(s string) []string {
	var out []string
	for _, p := range strings.Split(s, ",") {
		if trimmed := strings.TrimSpace(p); trimmed != "" {
			out = append(out, trimmed)
		}
	}
	return out
}
