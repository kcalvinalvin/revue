package api

import (
	"bytes"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"

	"github.com/kcalvinalvin/revue/server/internal/review"
)

func TestFilesystemHTTPEndpointsAndRegisterFlow(t *testing.T) {
	scanRoot := t.TempDir()
	stateDir := t.TempDir()
	outsideDir := t.TempDir()

	// Create a nested git repo inside a folder (mirrors btcd3/myproj).
	repoDir := filepath.Join(scanRoot, "group", "demo-proj")
	if err := os.MkdirAll(repoDir, 0755); err != nil {
		t.Fatal(err)
	}
	runGit := func(args ...string) {
		t.Helper()
		cmd := exec.Command("git", append([]string{"-C", repoDir}, args...)...)
		cmd.Env = append(os.Environ(),
			"GIT_CONFIG_NOSYSTEM=1", "GIT_CONFIG_GLOBAL=/dev/null",
			"GIT_AUTHOR_NAME=Calvin", "GIT_AUTHOR_EMAIL=calvin@example.com",
			"GIT_COMMITTER_NAME=Calvin", "GIT_COMMITTER_EMAIL=calvin@example.com",
		)
		if out, err := cmd.CombinedOutput(); err != nil {
			t.Fatalf("git %v: %v\n%s", args, err, out)
		}
	}
	runGit("init", "-b", "main")
	if err := os.WriteFile(filepath.Join(repoDir, "README.md"), []byte("# Demo\n\nLine 2\nLine 3\n"), 0644); err != nil {
		t.Fatal(err)
	}
	runGit("add", ".")
	runGit("commit", "-m", "init demo")
	runGit("checkout", "-b", "feat/files")
	if err := os.WriteFile(filepath.Join(repoDir, "app.go"), []byte("package main\n\nfunc main() {}\n"), 0644); err != nil {
		t.Fatal(err)
	}
	runGit("add", ".")
	runGit("commit", "-m", "add app")

	pngData := []byte{0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n', 0, 0, 0, 1}
	if err := os.WriteFile(filepath.Join(scanRoot, "logo.png"), pngData, 0644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(outsideDir, "nope.txt"), []byte("secret"), 0644); err != nil {
		t.Fatal(err)
	}

	mgr, err := review.NewManager(stateDir, []string{scanRoot}, nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	ts := httptest.NewServer(NewServer(Config{Reviews: mgr}))
	defer ts.Close()

	// 1. GET /v1/fs/list (default root)
	resp, err := http.Get(ts.URL + "/v1/fs/list")
	if err != nil || resp.StatusCode != http.StatusOK {
		t.Fatalf("GET /v1/fs/list: err=%v status=%v", err, resp)
	}
	var rootList review.DirectoryListing
	if err := json.NewDecoder(resp.Body).Decode(&rootList); err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	if rootList.Path != filepath.Clean(scanRoot) || len(rootList.Entries) != 2 {
		t.Fatalf("unexpected root listing: %+v", rootList)
	}

	// 2. GET /v1/fs/list?path=<repoDir> reports GitProject metadata
	resp, err = http.Get(ts.URL + "/v1/fs/list?path=" + url.QueryEscape(repoDir))
	if err != nil || resp.StatusCode != http.StatusOK {
		t.Fatalf("GET /v1/fs/list repoDir: err=%v status=%v", err, resp)
	}
	var repoList review.DirectoryListing
	if err := json.NewDecoder(resp.Body).Decode(&repoList); err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	if repoList.GitProject == nil || !repoList.IsGitProjectRoot || repoList.GitProject.Branch != "feat/files" || repoList.GitProject.CommitCount != 1 {
		t.Fatalf("unexpected git project listing: %+v", repoList)
	}

	// 3. GET /v1/fs/file with line range
	resp, err = http.Get(ts.URL + "/v1/fs/file?path=" + url.QueryEscape(filepath.Join(repoDir, "README.md")) + "&start=2&end=4")
	if err != nil || resp.StatusCode != http.StatusOK {
		t.Fatalf("GET /v1/fs/file: err=%v status=%v", err, resp)
	}
	var fc review.FSFileContent
	if err := json.NewDecoder(resp.Body).Decode(&fc); err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	if !fc.IsMarkdown || fc.StartLine != 2 || fc.EndLine != 4 || len(fc.Lines) != 3 {
		t.Fatalf("unexpected sliced FSFileContent: %+v", fc)
	}

	// 4. GET /v1/fs/raw serves PNG image with nosniff
	resp, err = http.Get(ts.URL + "/v1/fs/raw?path=" + url.QueryEscape(filepath.Join(scanRoot, "logo.png")))
	if err != nil || resp.StatusCode != http.StatusOK {
		t.Fatalf("GET /v1/fs/raw: err=%v status=%v", err, resp)
	}
	rawBody, _ := io.ReadAll(resp.Body)
	resp.Body.Close()
	if !bytes.Equal(rawBody, pngData) || resp.Header.Get("X-Content-Type-Options") != "nosniff" {
		t.Fatalf("unexpected raw response: len=%d nosniff=%q", len(rawBody), resp.Header.Get("X-Content-Type-Options"))
	}

	// 5. GET /v1/fs/search finds nested repo by name
	resp, err = http.Get(ts.URL + "/v1/fs/search?q=demo-proj")
	if err != nil || resp.StatusCode != http.StatusOK {
		t.Fatalf("GET /v1/fs/search: err=%v status=%v", err, resp)
	}
	var searchRes review.FSSearchResponse
	if err := json.NewDecoder(resp.Body).Decode(&searchRes); err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	if len(searchRes.Results) == 0 || !searchRes.Results[0].IsGitRepo || searchRes.Results[0].Name != "demo-proj" {
		t.Fatalf("unexpected search results: %+v", searchRes.Results)
	}

	// 6. Outside scan root returns 403 Forbidden
	resp, err = http.Get(ts.URL + "/v1/fs/file?path=" + url.QueryEscape(filepath.Join(outsideDir, "nope.txt")))
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusForbidden {
		t.Fatalf("want 403 for outside path, got %d", resp.StatusCode)
	}

	// 7. Registering the discovered git repo via POST /v1/reviews/register makes it immediately reviewable
	regPayload, _ := json.Marshal(map[string]string{"repoPath": repoDir})
	resp, err = http.Post(ts.URL+"/v1/reviews/register", "application/json", bytes.NewReader(regPayload))
	if err != nil || resp.StatusCode != http.StatusOK {
		t.Fatalf("POST /v1/reviews/register: err=%v status=%v", err, resp)
	}
	var reg review.RegisteredReview
	if err := json.NewDecoder(resp.Body).Decode(&reg); err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()

	// Re-listing shows registered=true on GitProject
	resp, err = http.Get(ts.URL + "/v1/fs/list?path=" + url.QueryEscape(repoDir))
	if err != nil || resp.StatusCode != http.StatusOK {
		t.Fatalf("GET /v1/fs/list after register: err=%v status=%v", err, resp)
	}
	var repoListAfter review.DirectoryListing
	if err := json.NewDecoder(resp.Body).Decode(&repoListAfter); err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	if repoListAfter.GitProject == nil || !repoListAfter.GitProject.Registered || repoListAfter.GitProject.ReviewID != reg.ID {
		t.Fatalf("expected registered=true with matching reviewId %s, got %+v", reg.ID, repoListAfter.GitProject)
	}

	// Missing path param returns 400
	resp, err = http.Get(ts.URL + "/v1/fs/file")
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusBadRequest {
		t.Fatalf("want 400 for missing path, got %d", resp.StatusCode)
	}

	// Nonexistent path inside scanRoot returns 404
	resp, err = http.Get(ts.URL + "/v1/fs/file?path=" + url.QueryEscape(filepath.Join(scanRoot, "missing.txt")))
	if err != nil {
		t.Fatal(err)
	}
	bodyBytes, _ := io.ReadAll(resp.Body)
	resp.Body.Close()
	if resp.StatusCode != http.StatusNotFound || !strings.Contains(string(bodyBytes), "not found") {
		t.Fatalf("want 404 not found, got %d: %s", resp.StatusCode, string(bodyBytes))
	}
}
