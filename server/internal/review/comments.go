package review

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"
)

var (
	ErrCommentNotFound = errors.New("comment not found")
	ErrCommentRunning  = errors.New("cannot delete a comment while an agent edit is running")
)

// LineComment is a reviewer note anchored to a file and line on a specific commit.
type LineComment struct {
	ID        string `json:"id"`
	ReviewID  string `json:"reviewId"`
	CommitSHA string `json:"commitSha"`
	CommitKey string `json:"commitKey"`
	FilePath  string `json:"filePath"`
	Line      int    `json:"line"`
	OldLine   int    `json:"oldLine,omitempty"`
	NewLine   int    `json:"newLine,omitempty"`
	Side      string `json:"side"` // "new", "old", "context"
	LineText  string `json:"lineText,omitempty"`
	TokenText string `json:"tokenText,omitempty"`
	Body      string `json:"body"`
	Status    string `json:"status"` // "open", "running", "applied", "failed", "resolved"
	JobID     string `json:"jobId,omitempty"`
	CreatedAt string `json:"createdAt"`
	UpdatedAt string `json:"updatedAt"`
}

// CreateCommentInput describes a new line comment to attach to a commit in a review.
type CreateCommentInput struct {
	CommitSHA string `json:"commitSha"`
	FilePath  string `json:"filePath"`
	Line      int    `json:"line"`
	OldLine   int    `json:"oldLine,omitempty"`
	NewLine   int    `json:"newLine,omitempty"`
	Side      string `json:"side,omitempty"`
	LineText  string `json:"lineText,omitempty"`
	TokenText string `json:"tokenText,omitempty"`
	Body      string `json:"body"`
}

// RecordHead appends a branch head observation to durable history for compare target discovery.
func (m *Manager) RecordHead(repoPath string, rec HeadHistoryRecord) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.recordHeadLocked(repoPath, rec)
}

// CreateComment validates and persists a line comment anchored to a commit on the review branch.
func (m *Manager) CreateComment(ctx context.Context, reviewID string, in CreateCommentInput) (LineComment, error) {
	reg, err := m.ResolveReview(ctx, reviewID)
	if err != nil {
		return LineComment{}, err
	}

	body := strings.TrimSpace(in.Body)
	if body == "" {
		return LineComment{}, fmt.Errorf("comment body is required")
	}
	cleanRel, err := sanitizeRepoRelPath(in.FilePath)
	if err != nil {
		return LineComment{}, err
	}
	line := in.Line
	if line < 1 {
		if in.NewLine >= 1 {
			line = in.NewLine
		} else if in.OldLine >= 1 {
			line = in.OldLine
		} else {
			return LineComment{}, fmt.Errorf("line must be >= 1")
		}
	}

	shaArg := strings.TrimSpace(in.CommitSHA)
	if shaArg == "" {
		shaArg = reg.Branch
	}
	fullSHA, err := gitOut(ctx, reg.RepoPath, "rev-parse", "--verify", shaArg+"^{commit}")
	if err != nil {
		return LineComment{}, fmt.Errorf("resolve commit %q: %w", shaArg, err)
	}
	if _, err := gitOut(ctx, reg.RepoPath, "merge-base", "--is-ancestor", fullSHA, reg.Branch); err != nil {
		return LineComment{}, ErrCommitNotInBranch
	}
	commitKey, err := ComputeCommitKey(ctx, reg.RepoPath, fullSHA)
	if err != nil {
		commitKey = fullSHA
	}

	side := normalizeCommentSide(in.Side, in.OldLine, in.NewLine)
	now := time.Now().UTC().Format(time.RFC3339)
	comment := LineComment{
		ID:        newOpaqueID("cmt"),
		ReviewID:  reviewID,
		CommitSHA: fullSHA,
		CommitKey: commitKey,
		FilePath:  cleanRel,
		Line:      line,
		OldLine:   in.OldLine,
		NewLine:   in.NewLine,
		Side:      side,
		LineText:  strings.TrimRight(in.LineText, "\r\n"),
		TokenText: strings.TrimSpace(in.TokenText),
		Body:      body,
		Status:    "open",
		CreatedAt: now,
		UpdatedAt: now,
	}

	m.mu.Lock()
	defer m.mu.Unlock()
	list, _ := m.loadCommentsLocked(reg.RepoPath)
	list = append(list, comment)
	if err := m.saveCommentsLocked(reg.RepoPath, list); err != nil {
		return LineComment{}, err
	}
	return comment, nil
}

// ListComments returns comments belonging to reviewID, optionally filtered to one commit (by SHA or CommitKey).
func (m *Manager) ListComments(ctx context.Context, reviewID, commitSHA string) ([]LineComment, error) {
	reg, err := m.ResolveReview(ctx, reviewID)
	if err != nil {
		return nil, err
	}

	var wantSHA, wantKey string
	if trimmed := strings.TrimSpace(commitSHA); trimmed != "" {
		if resolved, err := gitOut(ctx, reg.RepoPath, "rev-parse", "--verify", trimmed+"^{commit}"); err == nil {
			wantSHA = resolved
			if key, err := ComputeCommitKey(ctx, reg.RepoPath, resolved); err == nil {
				wantKey = key
			}
		} else {
			wantSHA = trimmed
		}
	}

	m.mu.Lock()
	all, _ := m.loadCommentsLocked(reg.RepoPath)
	m.mu.Unlock()

	out := make([]LineComment, 0, len(all))
	for _, c := range all {
		if c.ReviewID != reviewID {
			continue
		}
		if wantSHA != "" {
			if c.CommitSHA != wantSHA && (wantKey == "" || c.CommitKey != wantKey) {
				continue
			}
		}
		out = append(out, c)
	}
	sort.SliceStable(out, func(i, j int) bool {
		return out[i].CreatedAt < out[j].CreatedAt
	})
	return out, nil
}

// GetCommentsByIDs fetches specific comments for a review in the requested order.
func (m *Manager) GetCommentsByIDs(ctx context.Context, reviewID string, ids []string) ([]LineComment, error) {
	reg, err := m.ResolveReview(ctx, reviewID)
	if err != nil {
		return nil, err
	}

	m.mu.Lock()
	all, _ := m.loadCommentsLocked(reg.RepoPath)
	m.mu.Unlock()

	byID := make(map[string]LineComment, len(all))
	for _, c := range all {
		if c.ReviewID == reviewID {
			byID[c.ID] = c
		}
	}

	out := make([]LineComment, 0, len(ids))
	seen := make(map[string]bool, len(ids))
	for _, id := range ids {
		if seen[id] {
			continue
		}
		c, ok := byID[id]
		if !ok {
			return nil, fmt.Errorf("%w: %s", ErrCommentNotFound, id)
		}
		seen[id] = true
		out = append(out, c)
	}
	return out, nil
}

// DeleteComment removes a comment from a review unless an edit job is actively running on it.
func (m *Manager) DeleteComment(ctx context.Context, reviewID, commentID string) error {
	reg, err := m.ResolveReview(ctx, reviewID)
	if err != nil {
		return err
	}

	m.mu.Lock()
	defer m.mu.Unlock()
	all, _ := m.loadCommentsLocked(reg.RepoPath)
	found := false
	next := make([]LineComment, 0, len(all))
	for _, c := range all {
		if c.ReviewID == reviewID && c.ID == commentID {
			if c.Status == "running" {
				return ErrCommentRunning
			}
			found = true
			continue
		}
		next = append(next, c)
	}
	if !found {
		return ErrCommentNotFound
	}
	return m.saveCommentsLocked(reg.RepoPath, next)
}

// UpdateCommentsStatus updates status/jobId (and optionally remaps commitSHA/commitKey) on a set of comments.
func (m *Manager) UpdateCommentsStatus(ctx context.Context, reviewID string, commentIDs []string, status, jobID, newCommitSHA, newCommitKey string) error {
	if len(commentIDs) == 0 {
		return nil
	}
	reg, err := m.ResolveReview(ctx, reviewID)
	if err != nil {
		return err
	}
	wanted := make(map[string]bool, len(commentIDs))
	for _, id := range commentIDs {
		wanted[id] = true
	}
	now := time.Now().UTC().Format(time.RFC3339)

	m.mu.Lock()
	defer m.mu.Unlock()
	all, _ := m.loadCommentsLocked(reg.RepoPath)
	changed := false
	for i := range all {
		if all[i].ReviewID == reviewID && wanted[all[i].ID] {
			all[i].Status = status
			if jobID != "" {
				all[i].JobID = jobID
			}
			if newCommitSHA != "" {
				all[i].CommitSHA = newCommitSHA
			}
			if newCommitKey != "" {
				all[i].CommitKey = newCommitKey
			}
			all[i].UpdatedAt = now
			changed = true
		}
	}
	if !changed {
		return nil
	}
	return m.saveCommentsLocked(reg.RepoPath, all)
}

// FormatCommentsMarkdown renders open review comments in tuicr-style numbered markdown for CLI/agents.
func (m *Manager) FormatCommentsMarkdown(ctx context.Context, reviewID string) (string, error) {
	reg, err := m.ResolveReview(ctx, reviewID)
	if err != nil {
		return "", err
	}
	comments, err := m.ListComments(ctx, reviewID, "")
	if err != nil {
		return "", err
	}
	var open []LineComment
	for _, c := range comments {
		if c.Status == "open" || c.Status == "failed" {
			open = append(open, c)
		}
	}
	if len(open) == 0 {
		return fmt.Sprintf("No open line comments for %s (%s @ %s).\n", reg.RepoName, reg.ID, reg.Branch), nil
	}
	var b strings.Builder
	fmt.Fprintf(&b, "# Review comments for %s (%s @ %s)\n\n", reg.RepoName, reg.ID, reg.Branch)
	for i, c := range open {
		shortSHA := c.CommitSHA
		if len(shortSHA) > 10 {
			shortSHA = shortSHA[:10]
		}
		fmt.Fprintf(&b, "%d. `%s:%d` (commit `%s`, side=%s, status=%s)\n", i+1, c.FilePath, c.Line, shortSHA, c.Side, c.Status)
		if c.LineText != "" {
			fmt.Fprintf(&b, "   > `%s`\n", c.LineText)
		}
		fmt.Fprintf(&b, "   %s\n\n", c.Body)
	}
	return b.String(), nil
}

func (m *Manager) commentsPath(repoPath string) string {
	h := sha256.Sum256([]byte(filepath.Clean(repoPath)))
	return filepath.Join(m.StateDir, "comments", hex.EncodeToString(h[:8])+".json")
}

func (m *Manager) loadCommentsLocked(repoPath string) ([]LineComment, error) {
	b, err := os.ReadFile(m.commentsPath(repoPath))
	if err != nil {
		return nil, err
	}
	var out []LineComment
	if err := json.Unmarshal(b, &out); err != nil {
		return nil, err
	}
	return out, nil
}

func (m *Manager) saveCommentsLocked(repoPath string, list []LineComment) error {
	p := m.commentsPath(repoPath)
	if err := os.MkdirAll(filepath.Dir(p), 0700); err != nil {
		return err
	}
	b, err := json.MarshalIndent(list, "", "  ")
	if err != nil {
		return err
	}
	tmp := p + ".tmp"
	if err := os.WriteFile(tmp, b, 0600); err != nil {
		return err
	}
	return os.Rename(tmp, p)
}

func sanitizeRepoRelPath(raw string) (string, error) {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return "", fmt.Errorf("filePath is required")
	}
	clean := filepath.ToSlash(filepath.Clean(trimmed))
	if clean == "." || strings.HasPrefix(clean, "/") || strings.HasPrefix(clean, "..") {
		return "", fmt.Errorf("invalid relative filePath %q", raw)
	}
	return clean, nil
}

func normalizeCommentSide(side string, oldLine, newLine int) string {
	switch strings.ToLower(strings.TrimSpace(side)) {
	case "old", "del", "delete":
		return "old"
	case "context":
		return "context"
	case "new", "add":
		return "new"
	default:
		if newLine <= 0 && oldLine > 0 {
			return "old"
		}
		return "new"
	}
}

func newOpaqueID(prefix string) string {
	var raw [6]byte
	_, _ = rand.Read(raw[:])
	return fmt.Sprintf("%s_%s", prefix, hex.EncodeToString(raw[:]))
}
