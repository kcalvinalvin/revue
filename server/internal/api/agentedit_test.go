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
	"strings"
	"testing"
	"time"

	"github.com/kcalvinalvin/revue/server/internal/agentedit"
	"github.com/kcalvinalvin/revue/server/internal/review"
)

type apiMockRunner struct {
	fn func(ctx context.Context, req agentedit.RunRequest) (agentedit.RunResult, error)
}

func (m apiMockRunner) Run(ctx context.Context, req agentedit.RunRequest) (agentedit.RunResult, error) {
	return m.fn(ctx, req)
}

func runGitTest(t *testing.T, dir string, args ...string) string {
	t.Helper()
	cmd := exec.Command("git", append([]string{"-C", dir}, args...)...)
	cmd.Env = append(os.Environ(),
		"GIT_CONFIG_NOSYSTEM=1",
		"GIT_CONFIG_GLOBAL=/dev/null",
		"GIT_AUTHOR_NAME=Tester",
		"GIT_AUTHOR_EMAIL=tester@example.com",
		"GIT_COMMITTER_NAME=Tester",
		"GIT_COMMITTER_EMAIL=tester@example.com",
	)
	out, err := cmd.CombinedOutput()
	if err != nil {
		t.Fatalf("git %v: %v\n%s", args, err, string(out))
	}
	return strings.TrimSpace(string(out))
}

func TestAgentEditHTTPLifecycle(t *testing.T) {
	repoDir := t.TempDir()
	runGitTest(t, repoDir, "init", "-b", "main")
	if err := os.WriteFile(filepath.Join(repoDir, "calc.go"), []byte("package calc\n\nfunc Add(a, b int) int { return a - b }\n"), 0644); err != nil {
		t.Fatal(err)
	}
	runGitTest(t, repoDir, "add", "calc.go")
	runGitTest(t, repoDir, "commit", "-m", "init")
	baseSHA := runGitTest(t, repoDir, "rev-parse", "HEAD")

	runGitTest(t, repoDir, "checkout", "-b", "fix/add")
	if err := os.WriteFile(filepath.Join(repoDir, "calc.go"), []byte("package calc\n\nfunc Add(a, b int) int { return a - b + 0 }\n"), 0644); err != nil {
		t.Fatal(err)
	}
	runGitTest(t, repoDir, "add", "calc.go")
	runGitTest(t, repoDir, "commit", "-m", "wip: touch Add")
	headSHA := runGitTest(t, repoDir, "rev-parse", "HEAD")

	stateDir := t.TempDir()
	revMgr, err := review.NewManager(stateDir, nil, nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	reg, err := revMgr.Register(context.Background(), repoDir, "fix/add", baseSHA)
	if err != nil {
		t.Fatal(err)
	}

	editMgr, err := agentedit.NewManager(agentedit.Config{
		StateDir:       stateDir,
		Reviews:        revMgr,
		DefaultBackend: "agy",
		Runner: apiMockRunner{fn: func(ctx context.Context, req agentedit.RunRequest) (agentedit.RunResult, error) {
			if err := os.WriteFile(filepath.Join(req.Workdir, "calc.go"), []byte("package calc\n\nfunc Add(a, b int) int { return a + b }\n"), 0644); err != nil {
				return agentedit.RunResult{}, err
			}
			return agentedit.RunResult{Summary: "Fixed subtraction to addition."}, nil
		}},
	})
	if err != nil {
		t.Fatal(err)
	}

	srv := NewServer(Config{
		Reviews:    revMgr,
		AgentEdits: editMgr,
	})

	// 1. Check /v1/agent/backends
	rec := httptest.NewRecorder()
	srv.ServeHTTP(rec, httptest.NewRequest("GET", "/v1/agent/backends", nil))
	if rec.Code != http.StatusOK {
		t.Fatalf("GET /v1/agent/backends: status=%d body=%s", rec.Code, rec.Body.String())
	}
	var backendsResp struct {
		DefaultBackend string                  `json:"defaultBackend"`
		Backends       []agentedit.BackendInfo `json:"backends"`
	}
	if err := json.Unmarshal(rec.Body.Bytes(), &backendsResp); err != nil {
		t.Fatal(err)
	}
	if backendsResp.DefaultBackend != "agy" || len(backendsResp.Backends) != 4 {
		t.Fatalf("unexpected backends response: %+v", backendsResp)
	}

	// 2. Create & delete a queued line comment
	createBody, _ := json.Marshal(review.CreateCommentInput{
		CommitSHA: headSHA,
		FilePath:  "calc.go",
		Line:      3,
		Body:      "Temporary note",
	})
	rec = httptest.NewRecorder()
	srv.ServeHTTP(rec, httptest.NewRequest("POST", "/v1/reviews/"+reg.ID+"/comments", bytes.NewReader(createBody)))
	if rec.Code != http.StatusCreated {
		t.Fatalf("POST comment: status=%d body=%s", rec.Code, rec.Body.String())
	}
	var cmt review.LineComment
	if err := json.Unmarshal(rec.Body.Bytes(), &cmt); err != nil {
		t.Fatal(err)
	}
	rec = httptest.NewRecorder()
	srv.ServeHTTP(rec, httptest.NewRequest("DELETE", "/v1/reviews/"+reg.ID+"/comments/"+cmt.ID, nil))
	if rec.Code != http.StatusOK {
		t.Fatalf("DELETE comment: status=%d body=%s", rec.Code, rec.Body.String())
	}

	// 3. Start inline agent edit via POST /v1/reviews/{id}/edits
	editReqBody, _ := json.Marshal(agentedit.StartEditRequest{
		CommitSHA:       headSHA,
		ExpectedHeadSHA: headSHA,
		FilePath:        "calc.go",
		Line:            3,
		Side:            "new",
		LineText:        "func Add(a, b int) int { return a - b + 0 }",
		Instruction:     "Change subtraction to addition: return a + b",
	})
	rec = httptest.NewRecorder()
	srv.ServeHTTP(rec, httptest.NewRequest("POST", "/v1/reviews/"+reg.ID+"/edits", bytes.NewReader(editReqBody)))
	if rec.Code != http.StatusAccepted {
		t.Fatalf("POST edit: status=%d body=%s", rec.Code, rec.Body.String())
	}
	var job agentedit.Job
	if err := json.Unmarshal(rec.Body.Bytes(), &job); err != nil {
		t.Fatal(err)
	}

	// 4. Poll GET /v1/reviews/{id}/edits/{jobId} until succeeded
	deadline := time.Now().Add(10 * time.Second)
	for time.Now().Before(deadline) {
		rec = httptest.NewRecorder()
		srv.ServeHTTP(rec, httptest.NewRequest("GET", "/v1/reviews/"+reg.ID+"/edits/"+job.ID, nil))
		if rec.Code != http.StatusOK {
			t.Fatalf("GET edit: status=%d body=%s", rec.Code, rec.Body.String())
		}
		if err := json.Unmarshal(rec.Body.Bytes(), &job); err != nil {
			t.Fatal(err)
		}
		if job.Status != "running" && job.Status != "queued" {
			break
		}
		time.Sleep(25 * time.Millisecond)
	}
	if job.Status != "succeeded" || !job.Revertible {
		t.Fatalf("expected succeeded revertible job, got %+v", job)
	}

	// 5. Revert via POST /v1/reviews/{id}/edits/{jobId}/revert
	rec = httptest.NewRecorder()
	srv.ServeHTTP(rec, httptest.NewRequest("POST", "/v1/reviews/"+reg.ID+"/edits/"+job.ID+"/revert", nil))
	if rec.Code != http.StatusOK {
		t.Fatalf("POST revert: status=%d body=%s", rec.Code, rec.Body.String())
	}
	if err := json.Unmarshal(rec.Body.Bytes(), &job); err != nil {
		t.Fatal(err)
	}
	if job.Status != "reverted" {
		t.Fatalf("expected reverted status, got %s", job.Status)
	}
}

func TestCommitMessageHTTPEndpoints(t *testing.T) {
	repoDir := t.TempDir()
	runGitTest(t, repoDir, "init", "-b", "main")
	if err := os.WriteFile(filepath.Join(repoDir, "calc.go"), []byte("package calc\n\nfunc Add(a, b int) int { return a + b }\n"), 0644); err != nil {
		t.Fatal(err)
	}
	runGitTest(t, repoDir, "add", "calc.go")
	runGitTest(t, repoDir, "commit", "-m", "init")
	baseSHA := runGitTest(t, repoDir, "rev-parse", "HEAD")

	runGitTest(t, repoDir, "checkout", "-b", "fix/msg")
	if err := os.WriteFile(filepath.Join(repoDir, "calc.go"), []byte("package calc\n\nfunc Add(a, b int) int { return a + b + 0 }\n"), 0644); err != nil {
		t.Fatal(err)
	}
	runGitTest(t, repoDir, "add", "calc.go")
	runGitTest(t, repoDir, "commit", "-m", "calc: old subject\n\nOld body line.")
	headSHA := runGitTest(t, repoDir, "rev-parse", "HEAD")

	stateDir := t.TempDir()
	revMgr, err := review.NewManager(stateDir, nil, nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	reg, err := revMgr.Register(context.Background(), repoDir, "fix/msg", baseSHA)
	if err != nil {
		t.Fatal(err)
	}
	editMgr, err := agentedit.NewManager(agentedit.Config{
		StateDir: stateDir,
		Reviews:  revMgr,
	})
	if err != nil {
		t.Fatal(err)
	}
	srv := NewServer(Config{
		Reviews:    revMgr,
		AgentEdits: editMgr,
	})

	// 1. Create a commit-message comment via POST /v1/reviews/{id}/comments
	cmtBody, _ := json.Marshal(review.CreateCommentInput{
		CommitSHA: headSHA,
		FilePath:  review.CommitMessageFilePath,
		Line:      3,
		Side:      review.CommitMessageSide,
		LineText:  "Old body line.",
		Body:      "Explain why zero is added",
	})
	rec := httptest.NewRecorder()
	srv.ServeHTTP(rec, httptest.NewRequest("POST", "/v1/reviews/"+reg.ID+"/comments", bytes.NewReader(cmtBody)))
	if rec.Code != http.StatusCreated {
		t.Fatalf("POST commit-message comment: status=%d body=%s", rec.Code, rec.Body.String())
	}
	var cmt review.LineComment
	if err := json.Unmarshal(rec.Body.Bytes(), &cmt); err != nil {
		t.Fatal(err)
	}
	if !cmt.IsCommitMessage() || cmt.FilePath != review.CommitMessageFilePath || cmt.Line != 3 {
		t.Fatalf("unexpected commit-message comment: %+v", cmt)
	}

	// 2. Directly edit commit message via POST /v1/reviews/{id}/commit-message
	msgReq, _ := json.Marshal(agentedit.EditCommitMessageRequest{
		CommitSHA:       headSHA,
		ExpectedHeadSHA: headSHA,
		Message:         "calc: clarified subject\n\nUpdated body explanation.",
	})
	rec = httptest.NewRecorder()
	srv.ServeHTTP(rec, httptest.NewRequest("POST", "/v1/reviews/"+reg.ID+"/commit-message", bytes.NewReader(msgReq)))
	if rec.Code != http.StatusOK {
		t.Fatalf("POST commit-message: status=%d body=%s", rec.Code, rec.Body.String())
	}
	var job agentedit.Job
	if err := json.Unmarshal(rec.Body.Bytes(), &job); err != nil {
		t.Fatal(err)
	}
	if job.Backend != "direct" || job.Status != "succeeded" || !job.Revertible {
		t.Fatalf("unexpected commit-message job: %+v", job)
	}
	gotSubject := runGitTest(t, repoDir, "show", "-s", "--format=%s", "HEAD")
	if gotSubject != "calc: clarified subject" {
		t.Fatalf("expected updated subject in git, got %q", gotSubject)
	}

	// 3. Re-submitting unchanged message returns 409 Conflict
	unchangedReq, _ := json.Marshal(agentedit.EditCommitMessageRequest{
		CommitSHA:       job.NewCommitSHA,
		ExpectedHeadSHA: job.NewHeadSHA,
		Message:         "calc: clarified subject\n\nUpdated body explanation.",
	})
	rec = httptest.NewRecorder()
	srv.ServeHTTP(rec, httptest.NewRequest("POST", "/v1/reviews/"+reg.ID+"/commit-message", bytes.NewReader(unchangedReq)))
	if rec.Code != http.StatusConflict {
		t.Fatalf("expected 409 Conflict for unchanged commit message, got %d (%s)", rec.Code, rec.Body.String())
	}

	// 4. Revert via POST /v1/reviews/{id}/edits/{jobId}/revert restores original subject
	rec = httptest.NewRecorder()
	srv.ServeHTTP(rec, httptest.NewRequest("POST", "/v1/reviews/"+reg.ID+"/edits/"+job.ID+"/revert", nil))
	if rec.Code != http.StatusOK {
		t.Fatalf("POST revert: status=%d body=%s", rec.Code, rec.Body.String())
	}
	revertedSubject := runGitTest(t, repoDir, "show", "-s", "--format=%s", "HEAD")
	if revertedSubject != "calc: old subject" {
		t.Fatalf("expected original subject restored, got %q", revertedSubject)
	}
}

func TestAgentQuestionHTTPLifecycle(t *testing.T) {
	repoDir := t.TempDir()
	runGitTest(t, repoDir, "init", "-b", "main")
	if err := os.WriteFile(filepath.Join(repoDir, "calc.go"), []byte("package calc\n\nfunc Add(a, b int) int { return a + b }\n"), 0644); err != nil {
		t.Fatal(err)
	}
	runGitTest(t, repoDir, "add", "calc.go")
	runGitTest(t, repoDir, "commit", "-m", "init")
	baseSHA := runGitTest(t, repoDir, "rev-parse", "HEAD")

	runGitTest(t, repoDir, "checkout", "-b", "feat/ask")
	if err := os.WriteFile(filepath.Join(repoDir, "calc.go"), []byte("package calc\n\nfunc Add(a, b int) int { return a + b + 1 }\n"), 0644); err != nil {
		t.Fatal(err)
	}
	runGitTest(t, repoDir, "add", "calc.go")
	runGitTest(t, repoDir, "commit", "-m", "calc: offset Add by 1")
	headSHA := runGitTest(t, repoDir, "rev-parse", "HEAD")

	stateDir := t.TempDir()
	revMgr, err := review.NewManager(stateDir, nil, nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	reg, err := revMgr.Register(context.Background(), repoDir, "feat/ask", baseSHA)
	if err != nil {
		t.Fatal(err)
	}

	turnCount := 0
	editMgr, err := agentedit.NewManager(agentedit.Config{
		StateDir:       stateDir,
		Reviews:        revMgr,
		DefaultBackend: "agy",
		Runner: apiMockRunner{fn: func(ctx context.Context, req agentedit.RunRequest) (agentedit.RunResult, error) {
			if !req.ReadOnly {
				t.Errorf("expected ReadOnly=true for question runner")
			}
			turnCount++
			if turnCount == 1 {
				return agentedit.RunResult{Response: "Add adds an off-by-one +1 on line 3."}, nil
			}
			return agentedit.RunResult{Response: "Yes, removing +1 restores standard addition."}, nil
		}},
	})
	if err != nil {
		t.Fatal(err)
	}

	srv := NewServer(Config{
		Reviews:    revMgr,
		AgentEdits: editMgr,
	})

	// 1. Start read-only question via POST /v1/reviews/{id}/questions
	askBody, _ := json.Marshal(agentedit.StartQuestionRequest{
		CommitSHA: headSHA,
		FilePath:  "calc.go",
		Line:      3,
		Side:      "new",
		LineText:  "func Add(a, b int) int { return a + b + 1 }",
		Question:  "Why is + 1 here?",
	})
	rec := httptest.NewRecorder()
	srv.ServeHTTP(rec, httptest.NewRequest("POST", "/v1/reviews/"+reg.ID+"/questions", bytes.NewReader(askBody)))
	if rec.Code != http.StatusAccepted {
		t.Fatalf("POST question: status=%d body=%s", rec.Code, rec.Body.String())
	}
	var q agentedit.Question
	if err := json.Unmarshal(rec.Body.Bytes(), &q); err != nil {
		t.Fatal(err)
	}

	pollQuestion := func(qID string) agentedit.Question {
		t.Helper()
		deadline := time.Now().Add(10 * time.Second)
		for time.Now().Before(deadline) {
			r := httptest.NewRecorder()
			srv.ServeHTTP(r, httptest.NewRequest("GET", "/v1/reviews/"+reg.ID+"/questions/"+qID, nil))
			if r.Code != http.StatusOK {
				t.Fatalf("GET question: status=%d body=%s", r.Code, r.Body.String())
			}
			var latest agentedit.Question
			if err := json.Unmarshal(r.Body.Bytes(), &latest); err != nil {
				t.Fatal(err)
			}
			if latest.Status != "running" && latest.Status != "queued" {
				return latest
			}
			time.Sleep(25 * time.Millisecond)
		}
		t.Fatalf("timed out waiting for question %s", qID)
		return agentedit.Question{}
	}

	q = pollQuestion(q.ID)
	if q.Status != "succeeded" || !strings.Contains(q.Answer, "off-by-one") {
		t.Fatalf("unexpected completed question: %+v", q)
	}

	// 2. Follow-up via POST /v1/reviews/{id}/questions/{questionId}/followup
	followBody, _ := json.Marshal(agentedit.FollowUpQuestionRequest{
		Question: "Should we remove +1?",
	})
	rec = httptest.NewRecorder()
	srv.ServeHTTP(rec, httptest.NewRequest("POST", "/v1/reviews/"+reg.ID+"/questions/"+q.ID+"/followup", bytes.NewReader(followBody)))
	if rec.Code != http.StatusAccepted {
		t.Fatalf("POST followup: status=%d body=%s", rec.Code, rec.Body.String())
	}
	q = pollQuestion(q.ID)
	if q.Status != "succeeded" || len(q.Turns) != 2 || !strings.Contains(q.Answer, "standard addition") {
		t.Fatalf("unexpected follow-up result: %+v", q)
	}

	// 3. List questions via GET /v1/reviews/{id}/questions
	rec = httptest.NewRecorder()
	srv.ServeHTTP(rec, httptest.NewRequest("GET", "/v1/reviews/"+reg.ID+"/questions?commitSha="+headSHA, nil))
	if rec.Code != http.StatusOK {
		t.Fatalf("GET questions: status=%d body=%s", rec.Code, rec.Body.String())
	}
	var listResp struct {
		Questions []agentedit.Question `json:"questions"`
	}
	if err := json.Unmarshal(rec.Body.Bytes(), &listResp); err != nil {
		t.Fatal(err)
	}
	if len(listResp.Questions) != 1 || listResp.Questions[0].ID != q.ID {
		t.Fatalf("unexpected questions list: %+v", listResp.Questions)
	}

	// 4. Delete question via DELETE /v1/reviews/{id}/questions/{questionId}
	rec = httptest.NewRecorder()
	srv.ServeHTTP(rec, httptest.NewRequest("DELETE", "/v1/reviews/"+reg.ID+"/questions/"+q.ID, nil))
	if rec.Code != http.StatusOK {
		t.Fatalf("DELETE question: status=%d body=%s", rec.Code, rec.Body.String())
	}

	// 5. Empty question returns 400 Bad Request
	emptyBody, _ := json.Marshal(agentedit.StartQuestionRequest{CommitSHA: headSHA, Question: "   "})
	rec = httptest.NewRecorder()
	srv.ServeHTTP(rec, httptest.NewRequest("POST", "/v1/reviews/"+reg.ID+"/questions", bytes.NewReader(emptyBody)))
	if rec.Code != http.StatusBadRequest {
		t.Fatalf("expected 400 for empty question, got %d", rec.Code)
	}
}

func TestQuestionToFixHTTPEndpoint(t *testing.T) {
	repoDir := t.TempDir()
	runGitTest(t, repoDir, "init", "-b", "main")
	if err := os.WriteFile(filepath.Join(repoDir, "calc.go"), []byte("package calc\n\nfunc Add(a, b int) int { return 0 }\n"), 0644); err != nil {
		t.Fatal(err)
	}
	runGitTest(t, repoDir, "add", "calc.go")
	runGitTest(t, repoDir, "commit", "-m", "init")
	baseSHA := runGitTest(t, repoDir, "rev-parse", "HEAD")

	runGitTest(t, repoDir, "checkout", "-b", "feat/ask-fix")
	if err := os.WriteFile(filepath.Join(repoDir, "calc.go"), []byte("package calc\n\nfunc Add(a, b int) int { return a - b }\n"), 0644); err != nil {
		t.Fatal(err)
	}
	runGitTest(t, repoDir, "add", "calc.go")
	runGitTest(t, repoDir, "commit", "-m", "calc: accidental subtraction")
	headSHA := runGitTest(t, repoDir, "rev-parse", "HEAD")

	stateDir := t.TempDir()
	revMgr, err := review.NewManager(stateDir, nil, nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	reg, err := revMgr.Register(context.Background(), repoDir, "feat/ask-fix", baseSHA)
	if err != nil {
		t.Fatal(err)
	}

	var lastFixPrompt string
	editMgr, err := agentedit.NewManager(agentedit.Config{
		StateDir:       stateDir,
		Reviews:        revMgr,
		DefaultBackend: "agy",
		Runner: apiMockRunner{fn: func(ctx context.Context, req agentedit.RunRequest) (agentedit.RunResult, error) {
			if req.ReadOnly {
				return agentedit.RunResult{Response: "Add subtracts b instead of adding b."}, nil
			}
			lastFixPrompt = req.Prompt
			if err := os.WriteFile(filepath.Join(req.Workdir, "calc.go"), []byte("package calc\n\nfunc Add(a, b int) int { return a + b }\n"), 0644); err != nil {
				return agentedit.RunResult{}, err
			}
			return agentedit.RunResult{Summary: "Restored addition in Add()."}, nil
		}},
	})
	if err != nil {
		t.Fatal(err)
	}

	srv := NewServer(Config{
		Reviews:    revMgr,
		AgentEdits: editMgr,
	})

	// 1. Ask a whole-commit read-only question.
	askBody, _ := json.Marshal(agentedit.StartQuestionRequest{
		CommitSHA: headSHA,
		Question:  "Is Add() broken in this commit?",
	})
	rec := httptest.NewRecorder()
	srv.ServeHTTP(rec, httptest.NewRequest("POST", "/v1/reviews/"+reg.ID+"/questions", bytes.NewReader(askBody)))
	if rec.Code != http.StatusAccepted {
		t.Fatalf("POST question: status=%d body=%s", rec.Code, rec.Body.String())
	}
	var q agentedit.Question
	if err := json.Unmarshal(rec.Body.Bytes(), &q); err != nil {
		t.Fatal(err)
	}

	deadline := time.Now().Add(10 * time.Second)
	for time.Now().Before(deadline) {
		r := httptest.NewRecorder()
		srv.ServeHTTP(r, httptest.NewRequest("GET", "/v1/reviews/"+reg.ID+"/questions/"+q.ID, nil))
		if err := json.Unmarshal(r.Body.Bytes(), &q); err != nil {
			t.Fatal(err)
		}
		if q.Status != "running" && q.Status != "queued" {
			break
		}
		time.Sleep(25 * time.Millisecond)
	}
	if q.Status != "succeeded" {
		t.Fatalf("expected succeeded question, got %+v", q)
	}

	// 2. Redirect question to write-and-fix via POST /v1/reviews/{id}/questions/{questionId}/fix.
	fixBody, _ := json.Marshal(agentedit.FixFromQuestionRequest{
		ExpectedHeadSHA: headSHA,
		Instruction:     "Fix Add() to return a + b",
	})
	rec = httptest.NewRecorder()
	srv.ServeHTTP(rec, httptest.NewRequest("POST", "/v1/reviews/"+reg.ID+"/questions/"+q.ID+"/fix", bytes.NewReader(fixBody)))
	if rec.Code != http.StatusAccepted {
		t.Fatalf("POST question fix: status=%d body=%s", rec.Code, rec.Body.String())
	}
	var job agentedit.Job
	if err := json.Unmarshal(rec.Body.Bytes(), &job); err != nil {
		t.Fatal(err)
	}
	if job.SourceQuestionID != q.ID {
		t.Fatalf("expected sourceQuestionId=%q, got %q", q.ID, job.SourceQuestionID)
	}

	deadline = time.Now().Add(10 * time.Second)
	for time.Now().Before(deadline) {
		r := httptest.NewRecorder()
		srv.ServeHTTP(r, httptest.NewRequest("GET", "/v1/reviews/"+reg.ID+"/edits/"+job.ID, nil))
		if err := json.Unmarshal(r.Body.Bytes(), &job); err != nil {
			t.Fatal(err)
		}
		if job.Status != "running" && job.Status != "queued" {
			break
		}
		time.Sleep(25 * time.Millisecond)
	}
	if job.Status != "succeeded" || !job.Revertible {
		t.Fatalf("expected succeeded revertible fix job, got %+v", job)
	}
	if !strings.Contains(lastFixPrompt, "Add subtracts b instead of adding b.") {
		t.Fatalf("expected Q&A answer in fix prompt, got:\n%s", lastFixPrompt)
	}

	// 3. Question now lists editJobIds and points to the amended commit SHA.
	rec = httptest.NewRecorder()
	srv.ServeHTTP(rec, httptest.NewRequest("GET", "/v1/reviews/"+reg.ID+"/questions/"+q.ID, nil))
	if rec.Code != http.StatusOK {
		t.Fatalf("GET question: status=%d body=%s", rec.Code, rec.Body.String())
	}
	if err := json.Unmarshal(rec.Body.Bytes(), &q); err != nil {
		t.Fatal(err)
	}
	if len(q.EditJobIDs) != 1 || q.EditJobIDs[0] != job.ID || q.TargetSHA != job.NewCommitSHA {
		t.Fatalf("expected question linked and remapped, got %+v", q)
	}

	// 4. Unknown question ID returns 404.
	rec = httptest.NewRecorder()
	srv.ServeHTTP(rec, httptest.NewRequest("POST", "/v1/reviews/"+reg.ID+"/questions/ask_missing/fix", bytes.NewReader(fixBody)))
	if rec.Code != http.StatusNotFound {
		t.Fatalf("expected 404 for unknown question, got %d", rec.Code)
	}
}

