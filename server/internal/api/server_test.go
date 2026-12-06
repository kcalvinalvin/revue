package api

import (
	"bufio"
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/kcalvinalvin/revue/server/internal/diff"
	"github.com/kcalvinalvin/revue/server/internal/tunables"
)

func TestServerAuthAndCoreEndpoints(t *testing.T) {
	srv := NewServer(Config{
		AllowedTailscaleUser: "calvin@example.com",
		BearerToken:          "secret-token",
		Tunables:             tunables.Default(),
		Fixture: &diff.ReviewFixture{
			SchemaVersion: 1,
			RepoName:      "btcd",
			BaseSHA:       "aaaa",
			HeadSHA:       "bbbb",
		},
	})
	ts := httptest.NewServer(srv)
	defer ts.Close()

	// Wrong Tailscale user -> 403
	resp, err := http.Get(ts.URL + "/v1/ping")
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusForbidden {
		t.Fatalf("want 403 without Tailscale-User-Login, got %d", resp.StatusCode)
	}

	// Correct Tailscale user, missing token -> 401
	req, _ := http.NewRequest(http.MethodGet, ts.URL+"/v1/ping", nil)
	req.Header.Set("Tailscale-User-Login", "calvin@example.com")
	resp, err = http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("want 401 without bearer token, got %d", resp.StatusCode)
	}

	// Authorized tunables check (verify left rail default)
	req, _ = http.NewRequest(http.MethodGet, ts.URL+"/v1/tunables", nil)
	req.Header.Set("Tailscale-User-Login", "calvin@example.com")
	req.Header.Set("Authorization", "Bearer secret-token")
	resp, err = http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("want 200, got %d", resp.StatusCode)
	}
	if resp.Header.Get("Cache-Control") != "no-store" {
		t.Fatalf("missing Cache-Control: no-store")
	}
	var got tunables.Config
	if err := json.NewDecoder(resp.Body).Decode(&got); err != nil {
		t.Fatal(err)
	}
	if got.RailSide != "left" || got.FontFamily != "Iosevka Fixed" {
		t.Fatalf("unexpected tunables: %+v", got)
	}
}

func TestEventsSSEAndLongPollResume(t *testing.T) {
	srv := NewServer(Config{HeartbeatInterval: 50 * time.Millisecond})
	ts := httptest.NewServer(srv)
	defer ts.Close()

	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()

	// Test SSE backlog delivery + live push
	req, _ := http.NewRequestWithContext(ctx, http.MethodGet, ts.URL+"/v1/events?after=0", nil)
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()

	sc := bufio.NewScanner(resp.Body)
	var gotReady bool
	for sc.Scan() {
		line := sc.Text()
		if strings.HasPrefix(line, "event: server_ready") {
			gotReady = true
			break
		}
	}
	if !gotReady {
		t.Fatalf("did not receive initial server_ready SSE event")
	}

	ev2 := srv.Publish("ping_test", "hello")
	var gotPing bool
	for sc.Scan() {
		line := sc.Text()
		if strings.HasPrefix(line, "data: ") && strings.Contains(line, "hello") {
			gotPing = true
			break
		}
	}
	if !gotPing {
		t.Fatalf("did not receive published SSE event")
	}

	// Test long-polling fallback resuming after ev2.Seq
	go func() {
		time.Sleep(40 * time.Millisecond)
		srv.Publish("poll_test", "resumed")
	}()
	pollResp, err := http.Get(ts.URL + "/v1/events?mode=poll&timeoutMs=1000&after=" + string(rune('0'+ev2.Seq)))
	if err != nil {
		t.Fatal(err)
	}
	defer pollResp.Body.Close()
	var payload struct {
		Events []Event `json:"events"`
	}
	if err := json.NewDecoder(pollResp.Body).Decode(&payload); err != nil {
		t.Fatal(err)
	}
	if len(payload.Events) != 1 || payload.Events[0].Message != "resumed" {
		t.Fatalf("unexpected poll events: %+v", payload.Events)
	}
}
