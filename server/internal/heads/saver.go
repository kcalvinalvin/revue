package heads

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"time"
)

// PRRef describes one open pull request head returned by GitHub (or a test stub).
type PRRef struct {
	Repo       string `json:"repo"` // owner/name
	Number     int    `json:"number"`
	HeadRefOid string `json:"headRefOid"`
	BaseRefOid string `json:"baseRefOid,omitempty"`
	Title      string `json:"title,omitempty"`
}

// SavedRecord is appended to heads-log.jsonl whenever a new head SHA is saved.
type SavedRecord struct {
	SavedAt    string `json:"savedAt"`
	Repo       string `json:"repo"`
	Number     int    `json:"number"`
	HeadRefOid string `json:"headRefOid"`
	BaseRefOid string `json:"baseRefOid,omitempty"`
	Title      string `json:"title,omitempty"`
	RefName    string `json:"refName"`
}

// Lister lists open PR heads to save for a given repository.
type Lister interface {
	ListInvolvedOpenPRs(ctx context.Context, repo, login string) ([]PRRef, error)
}

// GHLister queries GitHub using the gh CLI.
type GHLister struct{}

// ListInvolvedOpenPRs finds open PRs in repo authored by, commented on, or reviewed by login.
func (GHLister) ListInvolvedOpenPRs(ctx context.Context, repo, login string) ([]PRRef, error) {
	args := []string{
		"pr", "list",
		"--repo", repo,
		"--state", "open",
		"--limit", "100",
		"--search", "involves:" + login,
		"--json", "number,headRefOid,baseRefOid,title",
	}
	cmd := exec.CommandContext(ctx, "gh", args...)
	var stdout, stderr bytes.Buffer
	cmd.Stdout = &stdout
	cmd.Stderr = &stderr
	if err := cmd.Run(); err != nil {
		return nil, fmt.Errorf("gh %s: %w: %s", strings.Join(args, " "), err, strings.TrimSpace(stderr.String()))
	}
	var raw []PRRef
	if err := json.Unmarshal(stdout.Bytes(), &raw); err != nil {
		return nil, fmt.Errorf("parse gh output for %s: %w", repo, err)
	}
	for i := range raw {
		raw[i].Repo = repo
	}
	return raw, nil
}

// Saver fetches PR heads into immutable refs inside per-repository bare git mirrors.
type Saver struct {
	StateDir     string
	Lister       Lister
	RemoteURLFn  func(repo string) string // Optional override (for tests or SSH vs HTTPS)
}

// SyncResult summarizes one Saver run.
type SyncResult struct {
	Checked int
	Saved   int
	Skipped int
	Errors  []string
}

// Sync fetches and preserves every unseen head SHA for login across repos.
func (s *Saver) Sync(ctx context.Context, login string, repos []string) (SyncResult, error) {
	if s.Lister == nil {
		s.Lister = GHLister{}
	}
	if err := os.MkdirAll(s.StateDir, 0700); err != nil {
		return SyncResult{}, err
	}

	var res SyncResult
	for _, repo := range repos {
		prs, err := s.Lister.ListInvolvedOpenPRs(ctx, repo, login)
		if err != nil {
			res.Errors = append(res.Errors, fmt.Sprintf("%s: %v", repo, err))
			continue
		}
		if len(prs) == 0 {
			continue
		}
		mirrorDir, err := s.ensureMirror(ctx, repo)
		if err != nil {
			res.Errors = append(res.Errors, fmt.Sprintf("%s mirror: %v", repo, err))
			continue
		}
		remoteURL := fmt.Sprintf("https://github.com/%s.git", repo)
		if s.RemoteURLFn != nil {
			remoteURL = s.RemoteURLFn(repo)
		}

		for _, pr := range prs {
			res.Checked++
			if pr.HeadRefOid == "" || pr.Number <= 0 {
				continue
			}
			refName := fmt.Sprintf("refs/revue/pr/%d/%s", pr.Number, pr.HeadRefOid)
			if refExists(ctx, mirrorDir, refName) {
				res.Skipped++
				continue
			}
			// Fetch the PR head into an immutable per-SHA ref so later force-pushes never overwrite it.
			spec := fmt.Sprintf("+refs/pull/%d/head:%s", pr.Number, refName)
			if err := runGit(ctx, mirrorDir, "fetch", "--no-tags", "--quiet", remoteURL, spec); err != nil {
				res.Errors = append(res.Errors, fmt.Sprintf("%s#%d (%s): %v", repo, pr.Number, pr.HeadRefOid, err))
				continue
			}
			// Verify the fetched ref actually resolves to the expected commit (PR may have raced mid-push).
			gotOID, err := gitOutput(ctx, mirrorDir, "rev-parse", "--verify", refName+"^{commit}")
			if err == nil && gotOID != pr.HeadRefOid && gotOID != "" {
				// Also pin under the real fetched OID if it moved during the fetch.
				altRef := fmt.Sprintf("refs/revue/pr/%d/%s", pr.Number, gotOID)
				_ = runGit(ctx, mirrorDir, "update-ref", altRef, gotOID)
				_ = runGit(ctx, mirrorDir, "update-ref", "-d", refName)
				refName = altRef
				pr.HeadRefOid = gotOID
			}
			if err := s.appendLog(SavedRecord{
				SavedAt:    time.Now().UTC().Format(time.RFC3339),
				Repo:       repo,
				Number:     pr.Number,
				HeadRefOid: pr.HeadRefOid,
				BaseRefOid: pr.BaseRefOid,
				Title:      pr.Title,
				RefName:    refName,
			}); err != nil {
				res.Errors = append(res.Errors, fmt.Sprintf("log %s#%d: %v", repo, pr.Number, err))
			}
			res.Saved++
		}
	}
	return res, nil
}

func (s *Saver) mirrorPath(repo string) string {
	clean := strings.TrimSuffix(strings.TrimSpace(repo), ".git")
	return filepath.Join(s.StateDir, "mirrors", filepath.FromSlash(clean)+".git")
}

func (s *Saver) ensureMirror(ctx context.Context, repo string) (string, error) {
	dir := s.mirrorPath(repo)
	if _, err := os.Stat(filepath.Join(dir, "HEAD")); err == nil {
		return dir, nil
	}
	if err := os.MkdirAll(dir, 0700); err != nil {
		return "", err
	}
	if err := runGit(ctx, dir, "init", "--bare", "--quiet"); err != nil {
		return "", err
	}
	return dir, nil
}

func (s *Saver) appendLog(rec SavedRecord) error {
	logPath := filepath.Join(s.StateDir, "heads-log.jsonl")
	f, err := os.OpenFile(logPath, os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0600)
	if err != nil {
		return err
	}
	defer f.Close()
	b, err := json.Marshal(rec)
	if err != nil {
		return err
	}
	_, err = f.Write(append(b, '\n'))
	return err
}

func refExists(ctx context.Context, repoDir, refName string) bool {
	return runGit(ctx, repoDir, "show-ref", "--verify", "--quiet", refName) == nil
}

func runGit(ctx context.Context, dir string, args ...string) error {
	_, err := gitOutput(ctx, dir, args...)
	return err
}

func gitOutput(ctx context.Context, dir string, args ...string) (string, error) {
	cmd := exec.CommandContext(ctx, "git", append([]string{"-C", dir}, args...)...)
	cmd.Env = append(os.Environ(), "GIT_CONFIG_NOSYSTEM=1", "GIT_CONFIG_GLOBAL=/dev/null", "GIT_TERMINAL_PROMPT=0")
	var stdout, stderr bytes.Buffer
	cmd.Stdout = &stdout
	cmd.Stderr = &stderr
	if err := cmd.Run(); err != nil {
		return "", fmt.Errorf("git %s: %w: %s", strings.Join(args, " "), err, strings.TrimSpace(stderr.String()))
	}
	return strings.TrimSpace(stdout.String()), nil
}
