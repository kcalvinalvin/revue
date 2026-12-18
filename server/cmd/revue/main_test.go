package main

import (
	"bytes"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/kcalvinalvin/revue/server/internal/review"
)

func TestPrintReviewsTableAndResolveReviewSelector(t *testing.T) {
	reviews := []review.ReviewSummary{
		{
			ID:            "rev_1111111111111111",
			RepoName:      "utreexod-netsync-checkpoint",
			Branch:        "2026-12-18-netsync-internal-checkpoint",
			CommitCount:   2,
			Pending:       2,
			Registered:    true,
			QueuePosition: 1,
		},
		{
			ID:            "rev_2222222222222222",
			RepoName:      "utreexod-netsync-deep",
			Branch:        "netsync-deep-internal",
			CommitCount:   5,
			Pending:       5,
			Registered:    true,
			QueuePosition: 2,
		},
		{
			ID:          "rev_3333333333333333",
			RepoName:    "btcd-done",
			Branch:      "feat-done",
			CommitCount: 1,
			Approved:    1,
			Registered:  true,
			Settled:     true,
		},
	}

	var allBuf bytes.Buffer
	printReviewsTable(&allBuf, reviews, false)
	lines := strings.Split(strings.TrimRight(allBuf.String(), "\n"), "\n")
	if len(lines) != 3 {
		t.Fatalf("expected 3 lines, got %d:\n%s", len(lines), allBuf.String())
	}
	if !strings.HasPrefix(lines[0], "#1   * rev_1111111111111111") {
		t.Fatalf("unexpected #1 line: %q", lines[0])
	}
	if !strings.HasPrefix(lines[1], "#2   * rev_2222222222222222") {
		t.Fatalf("unexpected #2 line: %q", lines[1])
	}
	if !strings.HasPrefix(lines[2], "     * rev_3333333333333333") || !strings.Contains(lines[2], "[done]") {
		t.Fatalf("unexpected done line: %q", lines[2])
	}

	var queueBuf bytes.Buffer
	printReviewsTable(&queueBuf, reviews, true)
	qLines := strings.Split(strings.TrimRight(queueBuf.String(), "\n"), "\n")
	if len(qLines) != 2 {
		t.Fatalf("expected 2 queued lines, got %d:\n%s", len(qLines), queueBuf.String())
	}

	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_ = json.NewEncoder(w).Encode(map[string]any{"reviews": reviews})
	}))
	defer ts.Close()

	if got, err := resolveReviewSelector(ts.URL, "#2"); err != nil || got != "rev_2222222222222222" {
		t.Fatalf("resolveReviewSelector(#2) = (%q, %v)", got, err)
	}
	if got, err := resolveReviewSelector(ts.URL, "rev_1111111111111111"); err != nil || got != "rev_1111111111111111" {
		t.Fatalf("resolveReviewSelector(raw) = (%q, %v)", got, err)
	}
	if _, err := resolveReviewSelector(ts.URL, "#9"); err == nil {
		t.Fatalf("expected error for missing #9")
	}
}

func TestParseQueueArgsFlexibility(t *testing.T) {
	def := "http://127.0.0.1:8790"

	cases := []struct {
		name    string
		args    []string
		want    parsedQueueCmd
		wantErr bool
	}{
		{
			name: "default list",
			args: nil,
			want: parsedQueueCmd{serverURL: def, sub: "list"},
		},
		{
			name: "list with trailing --server",
			args: []string{"list", "--server", "http://host:9999"},
			want: parsedQueueCmd{serverURL: "http://host:9999", sub: "list"},
		},
		{
			name: "add with trailing --top",
			args: []string{"add", "rev_abc", "--top"},
			want: parsedQueueCmd{serverURL: def, sub: "add", selector: "rev_abc", atTop: true},
		},
		{
			name: "top with interleaved --server",
			args: []string{"top", "--server=http://host:9999", "#3"},
			want: parsedQueueCmd{serverURL: "http://host:9999", sub: "top", selector: "#3"},
		},
		{
			name: "reopen defaults atTop=true",
			args: []string{"reopen", "rev_abc"},
			want: parsedQueueCmd{serverURL: def, sub: "reopen", selector: "rev_abc", atTop: true},
		},
		{
			name: "reopen allows --top=false before or after selector",
			args: []string{"--top=false", "reopen", "rev_abc"},
			want: parsedQueueCmd{serverURL: def, sub: "reopen", selector: "rev_abc", atTop: false},
		},
		{
			name: "reopen allows trailing --top=false",
			args: []string{"reopen", "rev_abc", "--top=false"},
			want: parsedQueueCmd{serverURL: def, sub: "reopen", selector: "rev_abc", atTop: false},
		},
		{
			name:    "missing selector errors",
			args:    []string{"up"},
			wantErr: true,
		},
		{
			name:    "unknown flag errors",
			args:    []string{"top", "--bogus", "#1"},
			wantErr: true,
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			got, err := parseQueueArgs(tc.args, def)
			if tc.wantErr {
				if err == nil {
					t.Fatalf("expected error, got %+v", got)
				}
				return
			}
			if err != nil {
				t.Fatalf("unexpected error: %v", err)
			}
			if got != tc.want {
				t.Fatalf("parseQueueArgs(%v) = %+v, want %+v", tc.args, got, tc.want)
			}
		})
	}
}
