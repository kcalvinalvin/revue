package api

import (
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"strings"
	"testing"

	"github.com/kcalvinalvin/revue/server/internal/review"
)

func TestReviewQueueHTTPEndpointsAndCanonicalNumbering(t *testing.T) {
	ctx := context.Background()
	scanRoot := t.TempDir()
	stateDir := t.TempDir()

	runGit := func(dir string, args ...string) string {
		t.Helper()
		cmd := exec.Command("git", append([]string{"-C", dir}, args...)...)
		cmd.Env = append(os.Environ(),
			"GIT_CONFIG_NOSYSTEM=1", "GIT_CONFIG_GLOBAL=/dev/null",
			"GIT_AUTHOR_NAME=Calvin", "GIT_AUTHOR_EMAIL=calvin@example.com",
			"GIT_COMMITTER_NAME=Calvin", "GIT_COMMITTER_EMAIL=calvin@example.com",
		)
		out, err := cmd.CombinedOutput()
		if err != nil {
			t.Fatalf("git -C %s %v: %v\n%s", dir, args, err, out)
		}
		return strings.TrimSpace(string(out))
	}

	makeRepo := func(name string) (string, string) {
		dir := filepath.Join(scanRoot, name)
		if err := os.MkdirAll(dir, 0755); err != nil {
			t.Fatal(err)
		}
		runGit(dir, "init", "-b", "main")
		_ = os.WriteFile(filepath.Join(dir, "a.go"), []byte("package a\n"), 0644)
		runGit(dir, "add", ".")
		runGit(dir, "commit", "-m", "base")
		base := runGit(dir, "rev-parse", "HEAD")
		runGit(dir, "checkout", "-b", "feat")
		_ = os.WriteFile(filepath.Join(dir, "a.go"), []byte("package a\n// work\n"), 0644)
		runGit(dir, "add", ".")
		runGit(dir, "commit", "-m", "feat work")
		return dir, base
	}

	repoA, baseA := makeRepo("alpha")
	repoB, baseB := makeRepo("beta")
	repoC, baseC := makeRepo("gamma")

	mgr, err := review.NewManager(stateDir, []string{scanRoot}, nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	regA, err := mgr.Register(ctx, repoA, "feat", baseA)
	if err != nil {
		t.Fatal(err)
	}
	regB, err := mgr.Register(ctx, repoB, "feat", baseB)
	if err != nil {
		t.Fatal(err)
	}

	srv := NewServer(Config{Reviews: mgr})
	ts := httptest.NewServer(srv)
	defer ts.Close()

	fetchList := func() (reviews []review.ReviewSummary, queue review.ReviewQueueState) {
		t.Helper()
		resp, err := http.Get(ts.URL + "/v1/reviews")
		if err != nil {
			t.Fatalf("GET /v1/reviews: %v", err)
		}
		defer resp.Body.Close()
		if resp.StatusCode != http.StatusOK {
			t.Fatalf("GET /v1/reviews status = %d", resp.StatusCode)
		}
		var body struct {
			Reviews []review.ReviewSummary  `json:"reviews"`
			Queue   review.ReviewQueueState `json:"queue"`
		}
		if err := json.NewDecoder(resp.Body).Decode(&body); err != nil {
			t.Fatalf("decode /v1/reviews: %v", err)
		}
		return body.Reviews, body.Queue
	}

	// 1. Initial GET /v1/reviews returns uninitialized queue (version 0) and populated queuePositions.
	reviews0, q0 := fetchList()
	if q0.Version != 0 {
		t.Fatalf("expected initial queue version 0, got %d", q0.Version)
	}
	var initQueued []string
	for _, r := range reviews0 {
		if r.QueuePosition > 0 {
			initQueued = append(initQueued, r.ID)
		}
	}
	if len(initQueued) != 2 {
		t.Fatalf("expected 2 queued reviews initially, got %v", initQueued)
	}

	// 2. PUT /v1/reviews/queue with onlyIfUninitialized=true seeds initial order.
	putBody, _ := json.Marshal(map[string]any{
		"orderedIds":          []string{regA.ID, regB.ID},
		"onlyIfUninitialized": true,
	})
	putReq, _ := http.NewRequest(http.MethodPut, ts.URL+"/v1/reviews/queue", bytes.NewReader(putBody))
	putReq.Header.Set("Content-Type", "application/json")
	putResp, err := http.DefaultClient.Do(putReq)
	if err != nil {
		t.Fatal(err)
	}
	defer putResp.Body.Close()
	if putResp.StatusCode != http.StatusOK {
		t.Fatalf("PUT /v1/reviews/queue status = %d", putResp.StatusCode)
	}
	var putOut struct {
		Applied bool                    `json:"applied"`
		Queue   review.ReviewQueueState `json:"queue"`
	}
	if err := json.NewDecoder(putResp.Body).Decode(&putOut); err != nil {
		t.Fatal(err)
	}
	if !putOut.Applied || putOut.Queue.Version != 1 {
		t.Fatalf("expected migration applied v1, got %+v", putOut)
	}

	// Second onlyIfUninitialized PUT is safely rejected (applied=false) without clobbering.
	putBody2, _ := json.Marshal(map[string]any{
		"orderedIds":          []string{regB.ID, regA.ID},
		"onlyIfUninitialized": true,
	})
	putReq2, _ := http.NewRequest(http.MethodPut, ts.URL+"/v1/reviews/queue", bytes.NewReader(putBody2))
	putReq2.Header.Set("Content-Type", "application/json")
	putResp2, err := http.DefaultClient.Do(putReq2)
	if err != nil {
		t.Fatal(err)
	}
	defer putResp2.Body.Close()
	var putOut2 struct {
		Applied bool                    `json:"applied"`
		Queue   review.ReviewQueueState `json:"queue"`
	}
	if err := json.NewDecoder(putResp2.Body).Decode(&putOut2); err != nil {
		t.Fatal(err)
	}
	if putOut2.Applied || putOut2.Queue.Version != 1 || !reflect.DeepEqual(putOut2.Queue.OrderedIDs, []string{regA.ID, regB.ID}) {
		t.Fatalf("expected second migration ignored, got %+v", putOut2)
	}

	// 3. POST /v1/reviews/queue/action moves regB to top (#1).
	actBody, _ := json.Marshal(review.ReviewQueueActionRequest{
		Action:   "move_to_top",
		ReviewID: regB.ID,
	})
	actResp, err := http.Post(ts.URL+"/v1/reviews/queue/action", "application/json", bytes.NewReader(actBody))
	if err != nil {
		t.Fatal(err)
	}
	defer actResp.Body.Close()
	if actResp.StatusCode != http.StatusOK {
		t.Fatalf("POST /v1/reviews/queue/action status = %d", actResp.StatusCode)
	}

	reviews1, q1 := fetchList()
	if q1.Version != 2 {
		t.Fatalf("expected version 2 after move_to_top, got %d", q1.Version)
	}
	if reviews1[0].ID != regB.ID || reviews1[0].QueuePosition != 1 || reviews1[1].ID != regA.ID || reviews1[1].QueuePosition != 2 {
		t.Fatalf("unexpected order after move_to_top: #1=%s(%d) #2=%s(%d)",
			reviews1[0].ID, reviews1[0].QueuePosition, reviews1[1].ID, reviews1[1].QueuePosition)
	}

	// 4. POST /v1/reviews/register with enqueueAtTop=true registers repoC directly at #1.
	regPayload, _ := json.Marshal(map[string]any{
		"repoPath":     repoC,
		"branch":       "feat",
		"baseRef":      baseC,
		"enqueueAtTop": true,
	})
	regResp, err := http.Post(ts.URL+"/v1/reviews/register", "application/json", bytes.NewReader(regPayload))
	if err != nil {
		t.Fatal(err)
	}
	defer regResp.Body.Close()
	if regResp.StatusCode != http.StatusOK {
		t.Fatalf("POST /v1/reviews/register status = %d", regResp.StatusCode)
	}
	var regC review.RegisteredReview
	if err := json.NewDecoder(regResp.Body).Decode(&regC); err != nil {
		t.Fatal(err)
	}

	reviews2, _ := fetchList()
	gotTop3 := []string{reviews2[0].ID, reviews2[1].ID, reviews2[2].ID}
	wantTop3 := []string{regC.ID, regB.ID, regA.ID}
	if !reflect.DeepEqual(gotTop3, wantTop3) {
		t.Fatalf("after register enqueueAtTop=true, top3 = %v, want %v", gotTop3, wantTop3)
	}
	if reviews2[0].QueuePosition != 1 || reviews2[1].QueuePosition != 2 || reviews2[2].QueuePosition != 3 {
		t.Fatalf("unexpected queue positions: %d %d %d", reviews2[0].QueuePosition, reviews2[1].QueuePosition, reviews2[2].QueuePosition)
	}

	// 5. Invalid action returns 400 Bad Request; unknown review ID returns 404 Not Found.
	badBody, _ := json.Marshal(review.ReviewQueueActionRequest{Action: "bogus", ReviewID: regA.ID})
	badResp, err := http.Post(ts.URL+"/v1/reviews/queue/action", "application/json", bytes.NewReader(badBody))
	if err != nil {
		t.Fatal(err)
	}
	defer badResp.Body.Close()
	if badResp.StatusCode != http.StatusBadRequest {
		t.Fatalf("expected 400 for invalid action, got %d", badResp.StatusCode)
	}

	missingBody, _ := json.Marshal(review.ReviewQueueActionRequest{Action: "settle", ReviewID: "rev_missing"})
	missingResp, err := http.Post(ts.URL+"/v1/reviews/queue/action", "application/json", bytes.NewReader(missingBody))
	if err != nil {
		t.Fatal(err)
	}
	defer missingResp.Body.Close()
	if missingResp.StatusCode != http.StatusNotFound {
		t.Fatalf("expected 404 for unknown reviewId settle, got %d", missingResp.StatusCode)
	}

	// 6. GET /v1/reviews/queue returns current persisted state.
	qResp, err := http.Get(ts.URL + "/v1/reviews/queue")
	if err != nil {
		t.Fatal(err)
	}
	defer qResp.Body.Close()
	if qResp.StatusCode != http.StatusOK {
		t.Fatalf("GET /v1/reviews/queue status = %d", qResp.StatusCode)
	}
	var qGot review.ReviewQueueState
	if err := json.NewDecoder(qResp.Body).Decode(&qGot); err != nil {
		t.Fatal(err)
	}
	if !reflect.DeepEqual(qGot.OrderedIDs, wantTop3) {
		t.Fatalf("GET /v1/reviews/queue orderedIds = %v, want %v", qGot.OrderedIDs, wantTop3)
	}
}
