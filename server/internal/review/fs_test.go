package review

import (
	"context"
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

func runFSGitTest(t *testing.T, dir string, args ...string) string {
	t.Helper()
	cmd := exec.Command("git", append([]string{"-C", dir}, args...)...)
	cmd.Env = append(os.Environ(),
		"GIT_CONFIG_NOSYSTEM=1", "GIT_CONFIG_GLOBAL=/dev/null",
		"GIT_AUTHOR_NAME=Calvin", "GIT_AUTHOR_EMAIL=calvin@example.com",
		"GIT_COMMITTER_NAME=Calvin", "GIT_COMMITTER_EMAIL=calvin@example.com",
	)
	out, err := cmd.CombinedOutput()
	if err != nil {
		t.Fatalf("git %v in %s: %v\n%s", args, dir, err, out)
	}
	return strings.TrimSpace(string(out))
}

func TestFilesystemBrowseSecurityGitProjectsAndFiles(t *testing.T) {
	ctx := context.Background()
	scanRoot := t.TempDir()
	outsideDir := t.TempDir()
	stateDir := filepath.Join(scanRoot, ".revue-state")

	// Create stub .git dir on scanRoot and container dir (mirrors real workspace layout).
	if err := os.MkdirAll(filepath.Join(scanRoot, ".git", "info"), 0755); err != nil {
		t.Fatal(err)
	}
	container := filepath.Join(scanRoot, "btcd3")
	if err := os.MkdirAll(filepath.Join(container, ".git"), 0755); err != nil {
		t.Fatal(err)
	}

	// Standalone root files: markdown, image, binary, hidden dotfile.
	if err := os.WriteFile(filepath.Join(scanRoot, "NOTES.md"), []byte("# Workspace Notes\n\nHello **world**\n"), 0644); err != nil {
		t.Fatal(err)
	}
	pngBytes := []byte{0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n', 0, 0, 0, 1}
	if err := os.WriteFile(filepath.Join(scanRoot, "diagram.png"), pngBytes, 0644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(scanRoot, "blob.bin"), []byte{0x00, 0x01, 0x02, 0xff}, 0644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(scanRoot, ".envrc"), []byte("use nix\n"), 0644); err != nil {
		t.Fatal(err)
	}

	// Sensitive directory inside scanRoot (must never appear or be readable).
	sensitiveDir := filepath.Join(scanRoot, "secret-disclosure")
	if err := os.MkdirAll(sensitiveDir, 0755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(sensitiveDir, "advisory.txt"), []byte("top secret\n"), 0644); err != nil {
		t.Fatal(err)
	}

	// Symlink escape pointing outside scanRoot.
	outsideSecret := filepath.Join(outsideDir, "outside.txt")
	if err := os.WriteFile(outsideSecret, []byte("outside\n"), 0644); err != nil {
		t.Fatal(err)
	}
	escapeLink := filepath.Join(scanRoot, "escape.txt")
	if err := os.Symlink(outsideSecret, escapeLink); err != nil {
		t.Fatal(err)
	}

	// Real git repository nested inside container (btcd3/myrepo) with 2 commits + worktree.
	nestedRepo := filepath.Join(container, "myrepo")
	if err := os.MkdirAll(filepath.Join(nestedRepo, "pkg"), 0755); err != nil {
		t.Fatal(err)
	}
	runFSGitTest(t, nestedRepo, "init", "-b", "main")
	if err := os.WriteFile(filepath.Join(nestedRepo, "README.md"), []byte("# MyRepo\n"), 0644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(nestedRepo, "pkg", "hello.go"), []byte("package pkg\n\nfunc Hello() string { return \"hi\" }\n"), 0644); err != nil {
		t.Fatal(err)
	}
	runFSGitTest(t, nestedRepo, "add", ".")
	runFSGitTest(t, nestedRepo, "commit", "-m", "initial commit")

	runFSGitTest(t, nestedRepo, "checkout", "-b", "feat/cool")
	if err := os.WriteFile(filepath.Join(nestedRepo, "pkg", "hello.go"), []byte("package pkg\n\nfunc Hello() string { return \"hello revue\" }\n"), 0644); err != nil {
		t.Fatal(err)
	}
	runFSGitTest(t, nestedRepo, "add", ".")
	runFSGitTest(t, nestedRepo, "commit", "-m", "update greeting")

	// Add a linked worktree inside btcd3/myrepo-wt
	wtDir := filepath.Join(container, "myrepo-wt")
	runFSGitTest(t, nestedRepo, "worktree", "add", "-b", "wt-branch", wtDir, "main")

	// Single-commit repo at top level
	singleRepo := filepath.Join(scanRoot, "solo")
	if err := os.MkdirAll(singleRepo, 0755); err != nil {
		t.Fatal(err)
	}
	runFSGitTest(t, singleRepo, "init", "-b", "main")
	if err := os.WriteFile(filepath.Join(singleRepo, "main.go"), []byte("package main\n\nfunc main() {}\n"), 0644); err != nil {
		t.Fatal(err)
	}
	runFSGitTest(t, singleRepo, "add", ".")
	runFSGitTest(t, singleRepo, "commit", "-m", "only commit")

	mgr, err := NewManager(stateDir, []string{scanRoot}, []string{sensitiveDir}, nil)
	if err != nil {
		t.Fatal(err)
	}

	// 1. List root directory (default hides dotfiles, excludes sensitive, stateDir, .git, symlink escapes).
	rootListing, err := mgr.ListDirectory(ctx, "", false)
	if err != nil {
		t.Fatalf("ListDirectory root: %v", err)
	}
	if rootListing.Path != filepath.Clean(scanRoot) || rootListing.ParentPath != "" {
		t.Fatalf("unexpected root listing header: path=%q parent=%q", rootListing.Path, rootListing.ParentPath)
	}
	if rootListing.GitProject != nil {
		t.Fatalf("stub .git dir on scanRoot should NOT be treated as a GitProject: %+v", rootListing.GitProject)
	}

	entryByName := make(map[string]FSEntry)
	for _, e := range rootListing.Entries {
		entryByName[e.Name] = e
	}
	for _, forbidden := range []string{".git", ".envrc", ".revue-state", "secret-disclosure", "escape.txt"} {
		if _, ok := entryByName[forbidden]; ok {
			t.Fatalf("expected %q to be excluded from default root listing", forbidden)
		}
	}
	if btcd3, ok := entryByName["btcd3"]; !ok || btcd3.Kind != "dir" || btcd3.IsGitRepo {
		t.Fatalf("btcd3 with empty stub .git should be a plain dir, got: %+v", btcd3)
	}
	if solo, ok := entryByName["solo"]; !ok || !solo.IsGitRepo || solo.GitBranch != "main" {
		t.Fatalf("expected solo git repo on main, got: %+v", solo)
	}
	if notes, ok := entryByName["NOTES.md"]; !ok || !notes.IsMarkdown || notes.Kind != "file" {
		t.Fatalf("expected NOTES.md markdown file, got: %+v", notes)
	}
	if diag, ok := entryByName["diagram.png"]; !ok || !diag.IsImage {
		t.Fatalf("expected diagram.png image file, got: %+v", diag)
	}

	// showHidden=true shows .envrc but STILL hides .git, .revue-state, secret-disclosure, escape.txt.
	hiddenListing, err := mgr.ListDirectory(ctx, scanRoot, true)
	if err != nil {
		t.Fatalf("ListDirectory showHidden: %v", err)
	}
	hasEnvrc := false
	for _, e := range hiddenListing.Entries {
		if e.Name == ".envrc" {
			hasEnvrc = true
		}
		if e.Name == ".git" || e.Name == ".revue-state" || e.Name == "secret-disclosure" || e.Name == "escape.txt" {
			t.Fatalf("security violation: %q surfaced when showHidden=true", e.Name)
		}
	}
	if !hasEnvrc {
		t.Fatalf("expected .envrc when showHidden=true")
	}

	// 2. ListRepos also now finds btcd3/myrepo and btcd3/myrepo-wt despite stub btcd3/.git!
	repos, err := mgr.ListRepos(ctx)
	if err != nil {
		t.Fatalf("ListRepos: %v", err)
	}
	foundNested, foundWT := false, false
	for _, r := range repos {
		if r.Path == filepath.Clean(nestedRepo) {
			foundNested = true
		}
		if r.Path == filepath.Clean(wtDir) {
			foundWT = true
		}
	}
	if !foundNested || !foundWT {
		t.Fatalf("expected ListRepos to discover nested repo and worktree inside stub-.git container; got %+v", repos)
	}

	// 3. List nested container btcd3 -> sees myrepo (feat/cool) and myrepo-wt (wt-branch, worktree=true).
	btcd3Listing, err := mgr.ListDirectory(ctx, container, false)
	if err != nil {
		t.Fatalf("ListDirectory btcd3: %v", err)
	}
	if btcd3Listing.ParentPath != filepath.Clean(scanRoot) || btcd3Listing.GitProject != nil {
		t.Fatalf("unexpected btcd3 listing metadata: %+v", btcd3Listing)
	}
	var gotRepo, gotWT FSEntry
	for _, e := range btcd3Listing.Entries {
		if e.Name == "myrepo" {
			gotRepo = e
		}
		if e.Name == "myrepo-wt" {
			gotWT = e
		}
	}
	if !gotRepo.IsGitRepo || gotRepo.GitBranch != "feat/cool" || gotRepo.GitWorktree {
		t.Fatalf("unexpected myrepo entry: %+v", gotRepo)
	}
	if !gotWT.IsGitRepo || gotWT.GitBranch != "wt-branch" || !gotWT.GitWorktree {
		t.Fatalf("unexpected myrepo-wt entry: %+v", gotWT)
	}

	// 4. Listing deep subdirectory inside myrepo detects enclosing GitProject!
	pkgDir := filepath.Join(nestedRepo, "pkg")
	pkgListing, err := mgr.ListDirectory(ctx, pkgDir, false)
	if err != nil {
		t.Fatalf("ListDirectory pkg: %v", err)
	}
	if pkgListing.GitProject == nil || pkgListing.GitProject.RepoPath != filepath.Clean(nestedRepo) || pkgListing.IsGitProjectRoot {
		t.Fatalf("expected enclosing GitProject for subdir, got %+v (isRoot=%v)", pkgListing.GitProject, pkgListing.IsGitProjectRoot)
	}
	if pkgListing.GitProject.Branch != "feat/cool" || pkgListing.GitProject.CommitCount != 1 || pkgListing.GitProject.HasReadme != "README.md" {
		t.Fatalf("unexpected GitProject details: %+v", pkgListing.GitProject)
	}

	// 5. Read code file, markdown file, image file, and binary file.
	goFile, err := mgr.ReadFSFile(ctx, filepath.Join(pkgDir, "hello.go"), 0, 0)
	if err != nil {
		t.Fatalf("ReadFSFile hello.go: %v", err)
	}
	if goFile.Language != "go" || goFile.TotalLines != 3 || len(goFile.Lines) != 3 || goFile.RepoRelPath != "pkg/hello.go" || goFile.GitProject == nil {
		t.Fatalf("unexpected Go file read: %+v", goFile)
	}
	if len(goFile.Lines[0].Spans) == 0 {
		t.Fatalf("expected Chroma syntax spans on hello.go line 1")
	}

	mdFile, err := mgr.ReadFSFile(ctx, filepath.Join(scanRoot, "NOTES.md"), 0, 0)
	if err != nil {
		t.Fatalf("ReadFSFile NOTES.md: %v", err)
	}
	if !mdFile.IsMarkdown || !strings.Contains(mdFile.RawText, "Hello **world**") {
		t.Fatalf("expected markdown rawText, got %+v", mdFile)
	}

	imgFile, err := mgr.ReadFSFile(ctx, filepath.Join(scanRoot, "diagram.png"), 0, 0)
	if err != nil {
		t.Fatalf("ReadFSFile diagram.png: %v", err)
	}
	if !imgFile.IsImage || !imgFile.IsBinary || len(imgFile.Lines) != 0 {
		t.Fatalf("expected binary image metadata, got %+v", imgFile)
	}

	rawImg, mimeType, _, err := mgr.ReadFSRawFile(ctx, filepath.Join(scanRoot, "diagram.png"))
	if err != nil {
		t.Fatalf("ReadFSRawFile diagram.png: %v", err)
	}
	if len(rawImg) != len(pngBytes) || !strings.HasPrefix(mimeType, "image/png") {
		t.Fatalf("unexpected raw image response: len=%d mime=%q", len(rawImg), mimeType)
	}

	binFile, err := mgr.ReadFSFile(ctx, filepath.Join(scanRoot, "blob.bin"), 0, 0)
	if err != nil {
		t.Fatalf("ReadFSFile blob.bin: %v", err)
	}
	if !binFile.IsBinary || binFile.IsImage {
		t.Fatalf("expected non-image binary metadata, got %+v", binFile)
	}

	// 6. Security rejections: outside root, symlink escape, sensitive path, .git internals, stateDir.
	if _, err := mgr.ListDirectory(ctx, outsideDir, false); !errors.Is(err, ErrFSPathNotAllowed) {
		t.Fatalf("expected ErrFSPathNotAllowed for outsideDir, got %v", err)
	}
	if _, err := mgr.ReadFSFile(ctx, escapeLink, 0, 0); !errors.Is(err, ErrFSPathNotAllowed) {
		t.Fatalf("expected ErrFSPathNotAllowed for symlink escape, got %v", err)
	}
	if _, err := mgr.ReadFSFile(ctx, filepath.Join(sensitiveDir, "advisory.txt"), 0, 0); !errors.Is(err, ErrSensitiveRefused) {
		t.Fatalf("expected ErrSensitiveRefused for sensitive file, got %v", err)
	}
	if _, err := mgr.ReadFSFile(ctx, filepath.Join(nestedRepo, ".git", "HEAD"), 0, 0); !errors.Is(err, ErrFSPathNotAllowed) {
		t.Fatalf("expected ErrFSPathNotAllowed for .git/HEAD, got %v", err)
	}
	if _, err := mgr.ListDirectory(ctx, stateDir, false); !errors.Is(err, ErrFSPathNotAllowed) {
		t.Fatalf("expected ErrFSPathNotAllowed for stateDir, got %v", err)
	}

	// 7. Recursive search finds deep hello.go and nested git worktree while omitting sensitive files.
	searchRes, err := mgr.SearchFS(ctx, "", "hello", false, 20)
	if err != nil {
		t.Fatalf("SearchFS hello: %v", err)
	}
	if len(searchRes.Results) == 0 || searchRes.Results[0].Name != "hello.go" {
		t.Fatalf("expected hello.go in search results, got %+v", searchRes.Results)
	}
	secretSearch, err := mgr.SearchFS(ctx, "", "advisory", false, 20)
	if err != nil {
		t.Fatalf("SearchFS advisory: %v", err)
	}
	if len(secretSearch.Results) != 0 {
		t.Fatalf("sensitive file leaked into search results: %+v", secretSearch.Results)
	}

	// 8. Registering a single-commit repo and loading it succeeds and returns its root commit.
	soloReg, err := mgr.Register(ctx, singleRepo, "", "")
	if err != nil {
		t.Fatalf("Register single-commit repo: %v", err)
	}
	soloDetail, err := mgr.LoadReview(ctx, soloReg.ID)
	if err != nil {
		t.Fatalf("LoadReview single-commit repo: %v", err)
	}
	if len(soloDetail.Commits) != 1 || soloDetail.Commits[0].Subject != "only commit" {
		t.Fatalf("expected single root commit in LoadReview, got %+v", soloDetail.Commits)
	}

	// 9. Registering from a subdirectory inside a git repo canonicalizes to repo root.
	subReg, err := mgr.Register(ctx, pkgDir, "", "")
	if err != nil {
		t.Fatalf("Register from subdir: %v", err)
	}
	if subReg.RepoPath != filepath.Clean(nestedRepo) || subReg.Branch != "feat/cool" {
		t.Fatalf("expected subdir register to canonicalize to %s @ feat/cool, got %+v", nestedRepo, subReg)
	}

	// 10. Explicit line-range slice sets Truncated=true when more lines remain and false on final chunk.
	sliceMid, err := mgr.ReadFSFile(ctx, filepath.Join(pkgDir, "hello.go"), 1, 2)
	if err != nil {
		t.Fatalf("ReadFSFile slice 1..2: %v", err)
	}
	if !sliceMid.Truncated || sliceMid.EndLine != 2 || sliceMid.TotalLines != 3 {
		t.Fatalf("expected Truncated=true on partial range 1..2 of 3, got %+v", sliceMid)
	}
	sliceEnd, err := mgr.ReadFSFile(ctx, filepath.Join(pkgDir, "hello.go"), 2, 3)
	if err != nil {
		t.Fatalf("ReadFSFile slice 2..3: %v", err)
	}
	if sliceEnd.Truncated || sliceEnd.EndLine != 3 {
		t.Fatalf("expected Truncated=false on final range 2..3 of 3, got %+v", sliceEnd)
	}

	// 11. Local-only default branch without upstream does not falsely report commits ahead.
	localMulti := filepath.Join(scanRoot, "local-main-only")
	if err := os.MkdirAll(localMulti, 0755); err != nil {
		t.Fatal(err)
	}
	runFSGitTest(t, localMulti, "init", "-b", "main")
	for i := 0; i < 3; i++ {
		if err := os.WriteFile(filepath.Join(localMulti, "log.txt"), []byte(strings.Repeat("x\n", i+1)), 0644); err != nil {
			t.Fatal(err)
		}
		runFSGitTest(t, localMulti, "add", ".")
		runFSGitTest(t, localMulti, "commit", "-m", "commit")
	}
	localList, err := mgr.ListDirectory(ctx, localMulti, false)
	if err != nil {
		t.Fatalf("ListDirectory localMulti: %v", err)
	}
	if localList.GitProject == nil || localList.GitProject.CommitCount != 0 {
		t.Fatalf("expected local-only main repo to report 0 ahead, got %+v", localList.GitProject)
	}

	// 12. Registered custom baseRef is honored by GitProjectInfo.CommitCount.
	firstSHA := runFSGitTest(t, localMulti, "rev-list", "--max-parents=0", "HEAD")
	if _, err := mgr.Register(ctx, localMulti, "main", firstSHA); err != nil {
		t.Fatalf("Register localMulti with custom base: %v", err)
	}
	localListReg, err := mgr.ListDirectory(ctx, localMulti, false)
	if err != nil {
		t.Fatalf("ListDirectory localMulti after register: %v", err)
	}
	if localListReg.GitProject == nil || !localListReg.GitProject.Registered || localListReg.GitProject.CommitCount != 2 {
		t.Fatalf("expected registered custom baseRef commitCount=2, got %+v", localListReg.GitProject)
	}
}
