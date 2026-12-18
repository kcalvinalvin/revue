package review

import (
	"bufio"
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"github.com/kcalvinalvin/revue/server/internal/diff"
	"github.com/kcalvinalvin/revue/server/internal/outbound"
)

var (
	ErrReviewNotFound    = errors.New("review not found")
	ErrSensitiveRefused  = errors.New("sensitive repository refused until Stage 6")
	ErrHeadMoved         = errors.New("branch head moved since review was shown")
	ErrCommitNotInBranch = errors.New("commit is no longer on this branch")
	ErrNotAllApproved    = errors.New("all commits must be approved before pushing")
)

// ReviewSummary is one row in GET /v1/reviews (the iPad Inbox).
type ReviewSummary struct {
	ID               string `json:"id"`
	RepoName         string `json:"repoName"`
	RepoPath         string `json:"repoPath"`
	Branch           string `json:"branch"`
	BaseRef          string `json:"baseRef"`
	HeadSHA          string `json:"headSha"`
	ShortHead        string `json:"shortHead"`
	CommitCount      int    `json:"commitCount"`
	Approved         int    `json:"approved"`
	Rejected         int    `json:"rejected"`
	Pending          int    `json:"pending"`
	Registered       bool   `json:"registered"`
	QueuePosition    int    `json:"queuePosition,omitempty"`
	Settled          bool   `json:"settled,omitempty"`
	UpdatedAt        string `json:"updatedAt"`
	CompareRef       string `json:"compareRef,omitempty"`
	CompareSHA       string `json:"compareSha,omitempty"`
	RunningEdits     int    `json:"runningEdits,omitempty"`
	RunningQuestions int    `json:"runningQuestions,omitempty"`
	QueuedEdits      int    `json:"queuedEdits,omitempty"`
	QueuedQuestions  int    `json:"queuedQuestions,omitempty"`
	LastPushedAt     string `json:"lastPushedAt,omitempty"`
	LastPushedSHA    string `json:"lastPushedSha,omitempty"`
	LastPushedRemote string `json:"lastPushedRemote,omitempty"`
	LastPushedBranch string `json:"lastPushedBranch,omitempty"`
	LastPushedURL    string `json:"lastPushedUrl,omitempty"`
	PRNumber         int    `json:"prNumber,omitempty"`
	PRURL            string `json:"prUrl,omitempty"`
	PRState          string `json:"prState,omitempty"`
}

// CommitWithState extends diff.Commit with its content-addressed key and current decision.
type CommitWithState struct {
	diff.Commit
	CommitKey string `json:"commitKey"`
	Decision  string `json:"decision"` // undecided, yes, no
}

// PushInfo describes the remote target for the Push Card and quick status bar.
type PushInfo struct {
	Remote           string `json:"remote"`
	RemoteURL        string `json:"remoteUrl"`
	Host             string `json:"host"`
	GitHubRepo       string `json:"githubRepo,omitempty"`
	Branch           string `json:"branch"`
	HeadSHA          string `json:"headSha"`
	Rewrites         bool   `json:"rewrites"`
	Allowed          bool   `json:"allowed"`
	Ready            bool   `json:"ready"`
	LastPushedAt     string `json:"lastPushedAt,omitempty"`
	LastPushedSHA    string `json:"lastPushedSha,omitempty"`
	LastPushedRemote string `json:"lastPushedRemote,omitempty"`
	LastPushedBranch string `json:"lastPushedBranch,omitempty"`
	PRNumber         int    `json:"prNumber,omitempty"`
	PRURL            string `json:"prUrl,omitempty"`
	PRState          string `json:"prState,omitempty"`
}

// ReviewDetail is returned by GET /v1/reviews/{id}.
type ReviewDetail struct {
	ID            string            `json:"id"`
	SchemaVersion int               `json:"schemaVersion"`
	RepoName      string            `json:"repoName"`
	RepoPath      string            `json:"repoPath"`
	Branch        string            `json:"branch"`
	BaseSHA       string            `json:"baseSha"`
	HeadSHA       string            `json:"headSha"`
	Commits       []CommitWithState `json:"commits"`
	Push          *PushInfo         `json:"push,omitempty"`
	CompareRef    string            `json:"compareRef,omitempty"`
	CompareSHA    string            `json:"compareSha,omitempty"`
}

// FileContent is returned by GET /v1/reviews/{id}/file (whole file or line range at a revision, syntax highlighted).
type FileContent struct {
	Path       string      `json:"path"`
	SHA        string      `json:"sha"`
	Language   string      `json:"language"`
	TotalLines int         `json:"totalLines"`
	StartLine  int         `json:"startLine,omitempty"`
	EndLine    int         `json:"endLine,omitempty"`
	Lines      []diff.Line `json:"lines"`

	// Section at StartLine, each subsequent line where the heading changes,
	// and EndLine+1 when EndLine < TotalLines so downward expansion knows the
	// heading active immediately after the fetched slice.
	Sections map[int]string `json:"sections,omitempty"`
}

// DecisionRecord is one immutable append-only line in decisions.jsonl.
type DecisionRecord struct {
	OpID        string `json:"opId"`
	At          string `json:"at"`
	ReviewID    string `json:"reviewId"`
	RepoPath    string `json:"repoPath"`
	Branch      string `json:"branch"`
	CommitKey   string `json:"commitKey"`
	SHA         string `json:"sha"`
	Decision    string `json:"decision"` // yes, no, undo, push
	SeenStops   int    `json:"seenStops,omitempty"`
	UnseenStops int    `json:"unseenStops,omitempty"`
}

// RegisteredReview is persisted in <stateDir>/inbox.json by `revue send`.
type RegisteredReview struct {
	ID         string `json:"id"`
	RepoName   string `json:"repoName"`
	RepoPath   string `json:"repoPath"`
	Branch     string `json:"branch"`
	BaseRef    string `json:"baseRef"`
	UpdatedAt  string `json:"updatedAt"`
	CompareRef string `json:"compareRef,omitempty"`
	CompareSHA string `json:"compareSha,omitempty"`
}

// Manager manages registered reviews, local repo discovery, commit keys, decisions, and pushing.
type Manager struct {
	StateDir       string
	ScanRoots      []string
	SensitivePaths map[string]bool
	Guard          *outbound.Guard

	mu                sync.Mutex
	pushMu            map[string]*sync.Mutex
	commitKeyMu       sync.RWMutex
	commitKeyCache    map[string]string
	ghRunner          func(ctx context.Context, repoDir string, args ...string) ([]byte, error)
	gitNetworkRunner  func(ctx context.Context, repoDir string, args ...string) (string, error)
	ghUserCache       string
	ghAvailCache      bool
	ghUserCheckedAt   time.Time
	allowLocalRemotes bool
}

// NewManager initializes a Manager and ensures StateDir exists.
func NewManager(stateDir string, scanRoots []string, sensitivePaths []string, guard *outbound.Guard) (*Manager, error) {
	if err := os.MkdirAll(stateDir, 0700); err != nil {
		return nil, err
	}
	sens := make(map[string]bool, len(sensitivePaths))
	for _, p := range sensitivePaths {
		if p != "" {
			sens[filepath.Clean(p)] = true
		}
	}
	return &Manager{
		StateDir:       stateDir,
		ScanRoots:      scanRoots,
		SensitivePaths: sens,
		Guard:          guard,
	}, nil
}

func (m *Manager) isSensitive(repoPath string) bool {
	clean := filepath.Clean(repoPath)
	if m.SensitivePaths[clean] {
		return true
	}
	for p := range m.SensitivePaths {
		if strings.HasPrefix(clean, p+string(filepath.Separator)) {
			return true
		}
	}
	return false
}

// StableReviewID derives an opaque, stable ID from clone path + branch (never leaks paths in URLs).
func StableReviewID(repoPath, branch string) string {
	h := sha256.Sum256([]byte(filepath.Clean(repoPath) + "\x00" + branch))
	return "rev_" + hex.EncodeToString(h[:8])
}

// Register adds or updates an agent branch in inbox.json (`revue send`).
func (m *Manager) Register(ctx context.Context, repoPath, branch, baseRef string) (RegisteredReview, error) {
	return m.RegisterWithCompare(ctx, repoPath, branch, baseRef, "")
}

// RegisterWithCompare adds or updates an agent branch in inbox.json with an optional default compare target (`revue send --against`).
func (m *Manager) RegisterWithCompare(ctx context.Context, repoPath, branch, baseRef, compareRef string) (RegisteredReview, error) {
	return m.RegisterNamed(ctx, repoPath, "", branch, baseRef, compareRef)
}

// RegisterNamed adds or updates an agent branch in inbox.json with an optional explicit display repoName
// (useful when registering an isolated session worktree whose directory name is an opaque ID).
func (m *Manager) RegisterNamed(ctx context.Context, repoPath, repoName, branch, baseRef, compareRef string) (RegisteredReview, error) {
	absRepo, err := filepath.Abs(repoPath)
	if err != nil {
		return RegisteredReview{}, err
	}
	absRepo = filepath.Clean(absRepo)
	if m.isSensitiveResolved(absRepo) {
		return RegisteredReview{}, ErrSensitiveRefused
	}
	if !isGitRepoDir(absRepo) {
		if top, err := gitOut(ctx, absRepo, "rev-parse", "--show-toplevel"); err == nil && top != "" {
			topClean := filepath.Clean(top)
			if m.isSensitiveResolved(topClean) {
				return RegisteredReview{}, ErrSensitiveRefused
			}
			absRepo = topClean
		}
	}
	if branch == "" {
		b, err := gitOut(ctx, absRepo, "rev-parse", "--abbrev-ref", "HEAD")
		if err != nil {
			return RegisteredReview{}, fmt.Errorf("detect branch: %w", err)
		}
		branch = b
	}
	if baseRef == "" {
		baseRef = detectBaseRef(ctx, absRepo, branch)
	}
	// Verify repo & commit range exist.
	headSHA, err := gitOut(ctx, absRepo, "rev-parse", "--verify", branch+"^{commit}")
	if err != nil {
		return RegisteredReview{}, fmt.Errorf("invalid branch %q: %w", branch, err)
	}
	baseSHA, err := gitOut(ctx, absRepo, "rev-parse", "--verify", baseRef+"^{commit}")
	if err != nil {
		return RegisteredReview{}, fmt.Errorf("invalid base %q: %w", baseRef, err)
	}
	if mb, err := gitOut(ctx, absRepo, "merge-base", baseSHA, headSHA); err == nil && mb != "" {
		baseSHA = mb
	}

	compareRef = strings.TrimSpace(compareRef)
	var compareSHA string
	if compareRef != "" {
		if err := diff.ValidateRefName(compareRef); err != nil {
			return RegisteredReview{}, fmt.Errorf("invalid compare ref %q: %w", compareRef, err)
		}
		csha, err := gitOut(ctx, absRepo, "rev-parse", "--verify", compareRef+"^{commit}")
		if err != nil {
			return RegisteredReview{}, fmt.Errorf("invalid compare ref %q: %w", compareRef, err)
		}
		compareSHA = csha
	}

	displayRepoName := strings.TrimSpace(repoName)
	if displayRepoName == "" {
		displayRepoName = filepath.Base(absRepo)
	}

	entry := RegisteredReview{
		ID:         StableReviewID(absRepo, branch),
		RepoName:   displayRepoName,
		RepoPath:   absRepo,
		Branch:     branch,
		BaseRef:    baseRef,
		UpdatedAt:  time.Now().UTC().Format(time.RFC3339),
		CompareRef: compareRef,
		CompareSHA: compareSHA,
	}

	m.mu.Lock()
	defer m.mu.Unlock()
	list, _ := m.loadInboxLocked()
	replaced := false
	for i := range list {
		if list[i].ID == entry.ID {
			list[i] = entry
			replaced = true
			break
		}
	}
	if !replaced {
		list = append(list, entry)
	}
	if err := m.saveInboxLocked(list); err != nil {
		return RegisteredReview{}, err
	}
	if err := m.cleanQueueOnRegisterLocked(entry.ID); err != nil {
		return RegisteredReview{}, err
	}
	_ = m.recordHeadLocked(absRepo, HeadHistoryRecord{
		At:       entry.UpdatedAt,
		ReviewID: entry.ID,
		Branch:   branch,
		HeadSHA:  headSHA,
		BaseSHA:  baseSHA,
		Event:    "register",
	})
	return entry, nil
}

// Unregister removes a review entry from inbox.json by review ID if present.
func (m *Manager) Unregister(id string) error {
	id = strings.TrimSpace(id)
	if id == "" {
		return nil
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	list, err := m.loadInboxLocked()
	if err != nil {
		if os.IsNotExist(err) {
			return nil
		}
		return err
	}
	filtered := make([]RegisteredReview, 0, len(list))
	removed := false
	for _, item := range list {
		if item.ID == id {
			removed = true
			continue
		}
		filtered = append(filtered, item)
	}
	if !removed {
		return nil
	}
	if err := m.saveInboxLocked(filtered); err != nil {
		return err
	}
	return m.cleanQueueOnUnregisterLocked(id)
}

// ListReviews returns registered reviews plus auto-discovered local git repos (excluding sensitive paths).
func (m *Manager) ListReviews(ctx context.Context) ([]ReviewSummary, error) {
	m.mu.Lock()
	registered, _ := m.loadInboxLocked()
	m.mu.Unlock()

	seen := make(map[string]bool)
	var entries []struct {
		reg   RegisteredReview
		isReg bool
	}
	for _, r := range registered {
		if m.isSensitive(r.RepoPath) {
			continue
		}
		seen[r.ID] = true
		entries = append(entries, struct {
			reg   RegisteredReview
			isReg bool
		}{reg: r, isReg: true})
	}

	// Auto-discover top-level git repos in ScanRoots (up to 40 non-sensitive repos with Go/Rust/C++/Python/Lean).
	for _, root := range m.ScanRoots {
		dents, err := os.ReadDir(root)
		if err != nil {
			continue
		}
		for _, de := range dents {
			if !de.IsDir() || strings.HasPrefix(de.Name(), ".") {
				continue
			}
			repoPath := filepath.Clean(filepath.Join(root, de.Name()))
			if m.isSensitive(repoPath) {
				continue
			}
			if !isGitRepoDir(repoPath) {
				continue
			}
			branch := readGitHeadBranch(repoPath)
			if branch == "" {
				var err error
				branch, err = gitOut(ctx, repoPath, "rev-parse", "--abbrev-ref", "HEAD")
				if err != nil || branch == "" {
					continue
				}
			}
			id := StableReviewID(repoPath, branch)
			if seen[id] {
				continue
			}
			seen[id] = true
			entries = append(entries, struct {
				reg   RegisteredReview
				isReg bool
			}{
				reg: RegisteredReview{
					ID:        id,
					RepoName:  de.Name(),
					RepoPath:  repoPath,
					Branch:    branch,
					BaseRef:   "",
					UpdatedAt: "",
				},
				isReg: false,
			})
		}
	}

	m.mu.Lock()
	pushRecords, _ := m.loadPushRecordsLocked()
	m.mu.Unlock()

	results := make([]*ReviewSummary, len(entries))
	workers := repoWorkerCount(len(entries))
	summarizeOne := func(i int) {
		e := entries[i]
		sum, err := m.summarize(ctx, e.reg, e.isReg)
		if err != nil {
			return
		}
		if pr, ok := pushRecords[sum.ID]; ok {
			sum.LastPushedAt = pr.PushedAt
			sum.LastPushedSHA = pr.HeadSHA
			sum.LastPushedRemote = pr.Remote
			sum.LastPushedBranch = pr.RemoteBranch
			sum.LastPushedURL = pr.BranchURL
			if pr.PullRequest != nil {
				sum.PRNumber = pr.PullRequest.Number
				sum.PRURL = pr.PullRequest.URL
				sum.PRState = pr.PullRequest.State
			}
		}
		results[i] = &sum
	}

	if workers == 1 {
		for i := range entries {
			summarizeOne(i)
		}
	} else {
		jobs := make(chan int, len(entries))
		for i := range entries {
			jobs <- i
		}
		close(jobs)
		var wg sync.WaitGroup
		wg.Add(workers)
		for w := 0; w < workers; w++ {
			go func() {
				defer wg.Done()
				for i := range jobs {
					if ctx.Err() != nil {
						return
					}
					summarizeOne(i)
				}
			}()
		}
		wg.Wait()
	}
	if err := ctx.Err(); err != nil {
		return nil, err
	}

	out := make([]ReviewSummary, 0, len(entries))
	for _, sum := range results {
		if sum != nil {
			out = append(out, *sum)
		}
	}

	m.mu.Lock()
	queueState, err := m.loadQueueStateLocked()
	m.mu.Unlock()
	if err != nil {
		return nil, err
	}

	return ApplyReviewQueue(out, queueState), nil
}

// ResolveReview locates the RegisteredReview metadata for id.
func (m *Manager) ResolveReview(ctx context.Context, id string) (RegisteredReview, error) {
	reg, _, err := m.resolveReviewWithFlag(ctx, id)
	return reg, err
}

func (m *Manager) resolveReviewWithFlag(ctx context.Context, id string) (RegisteredReview, bool, error) {
	m.mu.Lock()
	registered, _ := m.loadInboxLocked()
	m.mu.Unlock()
	for _, r := range registered {
		if r.ID == id {
			if m.isSensitive(r.RepoPath) {
				return RegisteredReview{}, false, ErrSensitiveRefused
			}
			return r, true, nil
		}
	}

	// Also check discovered repos.
	for _, root := range m.ScanRoots {
		dents, err := os.ReadDir(root)
		if err != nil {
			continue
		}
		for _, de := range dents {
			if !de.IsDir() || strings.HasPrefix(de.Name(), ".") {
				continue
			}
			repoPath := filepath.Clean(filepath.Join(root, de.Name()))
			if !isGitRepoDir(repoPath) {
				continue
			}
			branch := readGitHeadBranch(repoPath)
			if branch == "" {
				var err error
				branch, err = gitOut(ctx, repoPath, "rev-parse", "--abbrev-ref", "HEAD")
				if err != nil || branch == "" {
					continue
				}
			}
			if StableReviewID(repoPath, branch) == id {
				if m.isSensitive(repoPath) {
					return RegisteredReview{}, false, ErrSensitiveRefused
				}
				return RegisteredReview{
					ID:       id,
					RepoName: de.Name(),
					RepoPath: repoPath,
					Branch:   branch,
					BaseRef:  detectBaseRef(ctx, repoPath, branch),
				}, false, nil
			}
		}
	}
	return RegisteredReview{}, false, ErrReviewNotFound
}

// LoadReview returns the full Stage 2 diff, commit keys, decisions, and push readiness for id.
func (m *Manager) LoadReview(ctx context.Context, id string) (*ReviewDetail, error) {
	reg, err := m.ResolveReview(ctx, id)
	if err != nil {
		return nil, err
	}
	fix, err := diff.ExtractRange(ctx, reg.RepoPath, reg.RepoName, reg.BaseRef, reg.Branch)
	if err != nil {
		return nil, err
	}
	// If branch equals base (0 commits ahead), show the latest 5 commits so exploring any repo at HEAD works!
	if len(fix.Commits) == 0 {
		fallbackBase, err := gitOut(ctx, reg.RepoPath, "rev-parse", "--verify", reg.Branch+"~5^{commit}")
		if err != nil {
			rootsRaw, _ := gitOut(ctx, reg.RepoPath, "rev-list", "--max-parents=0", reg.Branch)
			if fields := strings.Fields(rootsRaw); len(fields) > 0 {
				fallbackBase = fields[0]
			}
		}
		if fallbackBase != "" && fallbackBase != fix.HeadSHA {
			if alt, err := diff.ExtractRange(ctx, reg.RepoPath, reg.RepoName, fallbackBase, reg.Branch); err == nil {
				fix = alt
			}
		}
		// Single-commit repository (HEAD is the root commit): show that root commit directly.
		if len(fix.Commits) == 0 && fix.HeadSHA != "" {
			if single, err := diff.ExtractSingleCommit(ctx, reg.RepoPath, reg.RepoName, fix.HeadSHA); err == nil {
				fix = single
			}
		}
	}

	records, _ := m.loadDecisions(reg.RepoPath)
	decisions := computeEffectiveDecisions(records)

	commits := make([]CommitWithState, 0, len(fix.Commits))
	allApproved := len(fix.Commits) > 0
	for _, c := range fix.Commits {
		key, err := m.commitKey(ctx, reg.RepoPath, c.SHA)
		if err != nil {
			key = c.SHA
		}
		state := decisions.stateFor(key, c.SHA)
		if state != "yes" {
			allApproved = false
		}
		commits = append(commits, CommitWithState{
			Commit:    c,
			CommitKey: key,
			Decision:  state,
		})
	}

	pushInfo := m.buildPushInfo(ctx, reg, fix.HeadSHA, allApproved)

	m.mu.Lock()
	_ = m.recordHeadLocked(reg.RepoPath, HeadHistoryRecord{
		At:       time.Now().UTC().Format(time.RFC3339),
		ReviewID: reg.ID,
		Branch:   reg.Branch,
		HeadSHA:  fix.HeadSHA,
		BaseSHA:  fix.BaseSHA,
		Event:    "open",
	})
	m.mu.Unlock()

	return &ReviewDetail{
		ID:            reg.ID,
		SchemaVersion: 2,
		RepoName:      reg.RepoName,
		RepoPath:      reg.RepoPath,
		Branch:        reg.Branch,
		BaseSHA:       fix.BaseSHA,
		HeadSHA:       fix.HeadSHA,
		Commits:       commits,
		Push:          pushInfo,
		CompareRef:    reg.CompareRef,
		CompareSHA:    reg.CompareSHA,
	}, nil
}

// Decide records an idempotent yes, no, or undo decision for a commit in review id.
func (m *Manager) Decide(ctx context.Context, id, opID, sha, decision string, seenStops, unseenStops int) (*DecisionRecord, error) {
	if decision != "yes" && decision != "no" && decision != "undo" {
		return nil, fmt.Errorf("invalid decision %q", decision)
	}
	reg, err := m.ResolveReview(ctx, id)
	if err != nil {
		return nil, err
	}

	m.mu.Lock()
	defer m.mu.Unlock()

	records, _ := m.loadDecisions(reg.RepoPath)
	if opID != "" {
		for _, r := range records {
			if r.OpID == opID {
				return &r, nil // idempotent replay
			}
		}
	}

	var key string
	if decision == "undo" {
		// Find last yes/no decision for this review before any push.
		var target *DecisionRecord
		for i := len(records) - 1; i >= 0; i-- {
			r := records[i]
			if r.ReviewID != id {
				continue
			}
			if r.Decision == "push" {
				return nil, fmt.Errorf("cannot undo past a push")
			}
			if r.Decision == "yes" || r.Decision == "no" {
				cp := r
				target = &cp
				break
			}
		}
		if target == nil {
			return nil, fmt.Errorf("nothing to undo")
		}
		sha = target.SHA
		key = target.CommitKey
	} else {
		// Verify commit is currently on the branch.
		if _, err := gitOut(ctx, reg.RepoPath, "merge-base", "--is-ancestor", sha, reg.Branch); err != nil {
			return nil, ErrCommitNotInBranch
		}
		key, err = ComputeCommitKey(ctx, reg.RepoPath, sha)
		if err != nil {
			return nil, err
		}
	}

	rec := DecisionRecord{
		OpID:        opID,
		At:          time.Now().UTC().Format(time.RFC3339),
		ReviewID:    id,
		RepoPath:    reg.RepoPath,
		Branch:      reg.Branch,
		CommitKey:   key,
		SHA:         sha,
		Decision:    decision,
		SeenStops:   seenStops,
		UnseenStops: unseenStops,
	}
	if err := m.appendDecisionLocked(reg.RepoPath, rec); err != nil {
		return nil, err
	}
	return &rec, nil
}

// Push executes a safe push using the legacy contract (all commits approved, smart default remote).
func (m *Manager) Push(ctx context.Context, id, expectedHeadSHA string) (string, error) {
	res, err := m.PushWithOptions(ctx, id, PushOptions{
		ExpectedHeadSHA:    expectedHeadSHA,
		ForceWithLease:     true,
		RequireAllApproved: true,
	})
	if err != nil {
		return "", err
	}
	return res.Output, nil
}

// ReadFileAtCommit returns the full syntax-highlighted file at sha:relPath.
func (m *Manager) ReadFileAtCommit(ctx context.Context, id, sha, relPath string) (*FileContent, error) {
	return m.ReadFileRangeAtCommit(ctx, id, sha, relPath, 0, 0)
}

// ReadFileRangeAtCommit returns a syntax-highlighted 1-based inclusive line slice [startLine, endLine]
// of sha:relPath, or the whole file when both startLine and endLine are 0.
// When startLine is beyond the end of the file, it returns an empty Lines slice alongside the exact TotalLines.
func (m *Manager) ReadFileRangeAtCommit(ctx context.Context, id, sha, relPath string, startLine, endLine int) (*FileContent, error) {
	if startLine < 0 || endLine < 0 {
		return nil, fmt.Errorf("invalid line range: start=%d end=%d", startLine, endLine)
	}
	if startLine > 0 && endLine > 0 && endLine < startLine {
		return nil, fmt.Errorf("invalid line range: end (%d) < start (%d)", endLine, startLine)
	}
	reg, err := m.ResolveReview(ctx, id)
	if err != nil {
		return nil, err
	}
	if sha == "" {
		sha = reg.Branch
	} else if err := diff.ValidateRefName(sha); err != nil {
		return nil, fmt.Errorf("invalid sha %q: %w", sha, err)
	}
	cleanRel := filepath.ToSlash(filepath.Clean(relPath))
	if strings.HasPrefix(cleanRel, "/") || strings.HasPrefix(cleanRel, "..") {
		return nil, fmt.Errorf("invalid relative path %q", relPath)
	}

	revPath := sha + ":" + cleanRel
	raw, err := gitRaw(ctx, reg.RepoPath, "show", revPath)
	if err != nil {
		return nil, err
	}

	rawLines := strings.Split(string(raw), "\n")
	// Drop trailing empty line caused by final newline.
	if len(rawLines) > 0 && rawLines[len(rawLines)-1] == "" {
		rawLines = rawLines[:len(rawLines)-1]
	}
	totalLines := len(rawLines)

	effStart := 1
	effEnd := totalLines
	if startLine > 0 || endLine > 0 {
		if startLine > 0 {
			effStart = startLine
		}
		if endLine > 0 && endLine < effEnd {
			effEnd = endLine
		}
	}

	lexer := diff.ResolveLexer(cleanRel, "")
	lang := ""
	if lexer != nil {
		lang = strings.ToLower(lexer.Config().Name)
	} else {
		lang = strings.TrimPrefix(filepath.Ext(cleanRel), ".")
		if lang == "" {
			lang = "text"
		}
	}

	if totalLines == 0 || effStart > totalLines || effEnd < effStart {
		return &FileContent{
			Path:       cleanRel,
			SHA:        sha,
			Language:   lang,
			TotalLines: totalLines,
			Lines:      []diff.Line{},
		}, nil
	}

	count := effEnd - effStart + 1
	sliceTexts := make([]string, count)
	lines := make([]diff.Line, count)
	for i := 0; i < count; i++ {
		text := strings.TrimRight(rawLines[effStart-1+i], "\r")
		sliceTexts[i] = text
		lineNo := effStart + i
		lines[i] = diff.Line{
			Kind:  "context",
			OldNo: lineNo,
			NewNo: lineNo,
			Text:  text,
		}
	}

	if spansByLine := diff.HighlightLines(cleanRel, "", sliceTexts); len(spansByLine) == count {
		for i := range lines {
			if len(spansByLine[i]) > 0 {
				lines[i].Spans = spansByLine[i]
			}
		}
	}

	sectionEnd := effEnd
	if effEnd < totalLines {
		sectionEnd = effEnd + 1
	}
	sections, err := diff.HunkSections(ctx, reg.RepoPath, revPath, raw, effStart, sectionEnd)
	if err != nil {
		return nil, fmt.Errorf("read hunk sections: %w", err)
	}

	return &FileContent{
		Path:       cleanRel,
		SHA:        sha,
		Language:   lang,
		TotalLines: totalLines,
		StartLine:  effStart,
		EndLine:    effEnd,
		Lines:      lines,
		Sections:   sections,
	}, nil
}

// ComputeCommitKey computes a content-addressed commit key (survives pure rebases that only move line positions).
func ComputeCommitKey(ctx context.Context, repoDir, sha string) (string, error) {
	msg, err := gitRaw(ctx, repoDir, "show", "-s", "--format=%B", sha)
	if err != nil {
		return "", err
	}
	patch, err := gitRaw(ctx, repoDir,
		"diff-tree", "--root", "-p", "--no-commit-id",
		"--no-ext-diff", "--no-textconv",
		"--diff-algorithm=myers", "-U3", "-M",
		"--src-prefix=a/", "--dst-prefix=b/",
		sha,
	)
	if err != nil {
		return "", err
	}

	h := sha256.New()
	h.Write([]byte("revue key v1\x00"))
	fmt.Fprintf(h, "%d\x00", len(msg))
	h.Write(msg)
	h.Write([]byte{0})

	// Strip line numbers from @@ headers so moving a commit in a rebase keeps the same key.
	sc := bufio.NewScanner(bytes.NewReader(patch))
	sc.Buffer(make([]byte, 64*1024), 16*1024*1024)
	for sc.Scan() {
		line := sc.Text()
		if strings.HasPrefix(line, "index ") {
			continue
		}
		if strings.HasPrefix(line, "@@ ") {
			if idx := strings.Index(line[3:], " @@"); idx >= 0 {
				section := strings.TrimSpace(line[3+idx+3:])
				h.Write([]byte("@@ " + section + "\n"))
				continue
			}
		}
		h.Write([]byte(line))
		h.Write([]byte{'\n'})
	}
	return hex.EncodeToString(h.Sum(nil)), nil
}

// commitKey returns the content-addressed commit key for (repoDir, sha), memoizing the
// immutable result in memory so repeated list/open operations avoid re-running git diff-tree.
func (m *Manager) commitKey(ctx context.Context, repoDir, sha string) (string, error) {
	cacheKey := filepath.Clean(repoDir) + "\x00" + sha
	m.commitKeyMu.RLock()
	if cached, ok := m.commitKeyCache[cacheKey]; ok {
		m.commitKeyMu.RUnlock()
		return cached, nil
	}
	m.commitKeyMu.RUnlock()

	key, err := ComputeCommitKey(ctx, repoDir, sha)
	if err != nil {
		return "", err
	}

	m.commitKeyMu.Lock()
	if m.commitKeyCache == nil || len(m.commitKeyCache) >= 8192 {
		m.commitKeyCache = make(map[string]string, 256)
	}
	m.commitKeyCache[cacheKey] = key
	m.commitKeyMu.Unlock()
	return key, nil
}

func (m *Manager) summarize(ctx context.Context, reg RegisteredReview, isReg bool) (ReviewSummary, error) {
	headInfo, err := gitOut(ctx, reg.RepoPath, "-c", "log.showSignature=false", "show", "-s", "--no-notes", "--format=%H%n%cI", reg.Branch+"^{commit}", "--")
	if err != nil {
		return ReviewSummary{}, err
	}
	lines := strings.SplitN(headInfo, "\n", 2)
	headSHA := strings.TrimSpace(lines[0])
	if headSHA == "" {
		return ReviewSummary{}, fmt.Errorf("empty head sha for %s", reg.Branch)
	}
	commitTS := ""
	if len(lines) > 1 {
		commitTS = strings.TrimSpace(lines[1])
	}
	shortHead := headSHA
	if len(shortHead) > 10 {
		shortHead = shortHead[:10]
	}

	baseRef := reg.BaseRef
	if baseRef == "" {
		baseRef = detectBaseRefWithHead(ctx, reg.RepoPath, reg.Branch, headSHA)
		if baseRef == "" {
			return ReviewSummary{}, fmt.Errorf("unable to detect base ref for %s", reg.Branch)
		}
	}

	var shas []string
	if baseRef != headSHA {
		revList, err := gitOut(ctx, reg.RepoPath, "rev-list", "--reverse", baseRef+".."+reg.Branch)
		if err == nil && revList != "" {
			shas = strings.Fields(revList)
		}
	}

	approved, rejected, pending := 0, 0, 0
	if len(shas) > 0 {
		records, _ := m.loadDecisions(reg.RepoPath)
		eff := computeEffectiveDecisions(records)
		if len(eff.yesByKey) == 0 && len(eff.noBySHA) == 0 {
			pending = len(shas)
		} else if len(eff.yesByKey) == 0 {
			for _, sha := range shas {
				if eff.noBySHA[sha] {
					rejected++
				} else {
					pending++
				}
			}
		} else {
			for _, sha := range shas {
				if eff.noBySHA[sha] {
					rejected++
					continue
				}
				key, err := m.commitKey(ctx, reg.RepoPath, sha)
				if err != nil {
					key = sha
				}
				if eff.yesByKey[key] {
					approved++
				} else {
					pending++
				}
			}
		}
	}

	updatedAt := reg.UpdatedAt
	if updatedAt == "" {
		updatedAt = commitTS
	}

	return ReviewSummary{
		ID:          reg.ID,
		RepoName:    reg.RepoName,
		RepoPath:    reg.RepoPath,
		Branch:      reg.Branch,
		BaseRef:     baseRef,
		HeadSHA:     headSHA,
		ShortHead:   shortHead,
		CommitCount: len(shas),
		Approved:    approved,
		Rejected:    rejected,
		Pending:     pending,
		Registered:  isReg,
		UpdatedAt:   updatedAt,
		CompareRef:  reg.CompareRef,
		CompareSHA:  reg.CompareSHA,
	}, nil
}

func (m *Manager) buildPushInfo(ctx context.Context, reg RegisteredReview, headSHA string, allApproved bool) *PushInfo {
	m.mu.Lock()
	savedPush, hasSaved := m.getPushRecordLocked(reg.ID)
	m.mu.Unlock()

	ghUser := ""
	if !m.isSensitive(reg.RepoPath) {
		ghUser, _ = m.detectGitHubUser(ctx, reg.RepoPath)
	}
	remoteNames := listGitRemotes(ctx, reg.RepoPath)
	trackedRemote, _ := gitOut(ctx, reg.RepoPath, "config", "--get", "branch."+reg.Branch+".remote")
	trackedMergeRaw, _ := gitOut(ctx, reg.RepoPath, "config", "--get", "branch."+reg.Branch+".merge")
	trackedMerge := strings.TrimPrefix(trackedMergeRaw, "refs/heads/")
	originURL, _ := gitOut(ctx, reg.RepoPath, "remote", "get-url", "--", "origin")
	_, originRepoName, _ := ParseGitHubRepo(originURL)

	targets := make([]PushRemoteTarget, 0, len(remoteNames))
	for _, name := range remoteNames {
		u, err := gitOut(ctx, reg.RepoPath, "remote", "get-url", "--", name)
		if err != nil || u == "" {
			continue
		}
		host, _ := outbound.ExtractRemoteHost(u)
		owner, repoName, isGH := ParseGitHubRepo(u)
		ghSlug := ""
		if isGH {
			ghSlug = owner + "/" + repoName
		}
		allowed := m.isRemoteURLAllowed(reg.RepoPath, u, host)
		isTrackedFeature := trackedRemote == name && trackedMerge != "" &&
			(trackedMerge == reg.Branch || (!isDefaultBranchName(trackedMerge) && !isDefaultBranchName(reg.Branch)))
		isForkMatch := ghUser != "" && isGH && strings.EqualFold(owner, ghUser) &&
			(originRepoName == "" || strings.EqualFold(repoName, originRepoName))
		targets = append(targets, PushRemoteTarget{
			Name:              name,
			URL:               u,
			Host:              host,
			GitHubRepo:        ghSlug,
			Allowed:           allowed,
			IsTrackedUpstream: isTrackedFeature,
			IsForkMatch:       isForkMatch,
		})
	}
	chosenName := pickDefaultPushRemote(targets, savedPush, hasSaved, ghUser)
	var chosen *PushRemoteTarget
	for i := range targets {
		if targets[i].Name == chosenName {
			cp := targets[i]
			chosen = &cp
			break
		}
	}
	if chosen == nil {
		return nil
	}
	rewrites := false
	if remoteSHA, err := gitOut(ctx, reg.RepoPath, "rev-parse", "--verify", "refs/remotes/"+chosen.Name+"/"+reg.Branch); err == nil && remoteSHA != "" {
		if _, err := gitOut(ctx, reg.RepoPath, "merge-base", "--is-ancestor", remoteSHA, headSHA); err != nil {
			rewrites = true
		}
	}
	info := &PushInfo{
		Remote:     chosen.Name,
		RemoteURL:  chosen.URL,
		Host:       chosen.Host,
		GitHubRepo: chosen.GitHubRepo,
		Branch:     reg.Branch,
		HeadSHA:    headSHA,
		Rewrites:   rewrites,
		Allowed:    chosen.Allowed,
		Ready:      allApproved && chosen.Allowed,
	}
	if hasSaved {
		info.LastPushedAt = savedPush.PushedAt
		info.LastPushedSHA = savedPush.HeadSHA
		info.LastPushedRemote = savedPush.Remote
		info.LastPushedBranch = savedPush.RemoteBranch
		if savedPush.PullRequest != nil {
			info.PRNumber = savedPush.PullRequest.Number
			info.PRURL = savedPush.PullRequest.URL
			info.PRState = savedPush.PullRequest.State
		}
	}
	return info
}

type effectiveDecisions struct {
	yesByKey map[string]bool
	noBySHA  map[string]bool
}

func (e effectiveDecisions) stateFor(key, sha string) string {
	if e.noBySHA[sha] {
		return "no"
	}
	if e.yesByKey[key] {
		return "yes"
	}
	return "undecided"
}

func computeEffectiveDecisions(records []DecisionRecord) effectiveDecisions {
	eff := effectiveDecisions{
		yesByKey: make(map[string]bool),
		noBySHA:  make(map[string]bool),
	}
	for _, r := range records {
		switch r.Decision {
		case "yes":
			eff.yesByKey[r.CommitKey] = true
			delete(eff.noBySHA, r.SHA)
		case "no":
			eff.noBySHA[r.SHA] = true
			delete(eff.yesByKey, r.CommitKey)
		case "undo":
			delete(eff.yesByKey, r.CommitKey)
			delete(eff.noBySHA, r.SHA)
		}
	}
	return eff
}

func (m *Manager) inboxPath() string {
	return filepath.Join(m.StateDir, "inbox.json")
}

func (m *Manager) loadInboxLocked() ([]RegisteredReview, error) {
	b, err := os.ReadFile(m.inboxPath())
	if err != nil {
		return nil, err
	}
	var out []RegisteredReview
	if err := json.Unmarshal(b, &out); err != nil {
		return nil, err
	}
	return out, nil
}

func (m *Manager) saveInboxLocked(list []RegisteredReview) error {
	b, err := json.MarshalIndent(list, "", "  ")
	if err != nil {
		return err
	}
	tmp := m.inboxPath() + ".tmp"
	if err := os.WriteFile(tmp, b, 0600); err != nil {
		return err
	}
	return os.Rename(tmp, m.inboxPath())
}

func (m *Manager) decisionsPath(repoPath string) string {
	h := sha256.Sum256([]byte(filepath.Clean(repoPath)))
	return filepath.Join(m.StateDir, "decisions", hex.EncodeToString(h[:8])+".jsonl")
}

func (m *Manager) loadDecisions(repoPath string) ([]DecisionRecord, error) {
	b, err := os.ReadFile(m.decisionsPath(repoPath))
	if err != nil {
		return nil, err
	}
	var out []DecisionRecord
	sc := bufio.NewScanner(bytes.NewReader(b))
	for sc.Scan() {
		line := strings.TrimSpace(sc.Text())
		if line == "" {
			continue
		}
		var rec DecisionRecord
		if err := json.Unmarshal([]byte(line), &rec); err != nil {
			return nil, fmt.Errorf("malformed decision record: %w", err)
		}
		out = append(out, rec)
	}
	return out, nil
}

func (m *Manager) appendDecisionLocked(repoPath string, rec DecisionRecord) error {
	p := m.decisionsPath(repoPath)
	if err := os.MkdirAll(filepath.Dir(p), 0700); err != nil {
		return err
	}
	f, err := os.OpenFile(p, os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0600)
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

func detectBaseRef(ctx context.Context, repoPath, branch string) string {
	return detectBaseRefWithHead(ctx, repoPath, branch, "")
}

func detectBaseRefWithHead(ctx context.Context, repoPath, branch, headSHA string) string {
	refs := inspectStandardRefs(ctx, repoPath)
	if base := detectUpstreamMergeBaseFromRefs(ctx, repoPath, branch, headSHA, refs); base != "" {
		return base
	}
	if prev, err := gitOut(ctx, repoPath, "rev-parse", "--verify", branch+"~5^{commit}"); err == nil && prev != "" {
		return prev
	}
	if prev, err := gitOut(ctx, repoPath, "rev-parse", "--verify", branch+"~1^{commit}"); err == nil && prev != "" {
		return prev
	}
	if headSHA != "" {
		return headSHA
	}
	if head, err := gitOut(ctx, repoPath, "rev-parse", "--verify", branch+"^{commit}"); err == nil && head != "" {
		return head
	}
	return ""
}

func detectUpstreamMergeBaseFromRefs(ctx context.Context, repoPath, branch, headSHA string, refs map[string]candidateRefInfo) string {
	order := []struct {
		full  string
		short string
	}{
		{"refs/remotes/origin/HEAD", "origin/HEAD"},
		{"refs/remotes/origin/master", "origin/master"},
		{"refs/remotes/origin/main", "origin/main"},
		{"refs/remotes/upstream/master", "upstream/master"},
		{"refs/remotes/upstream/main", "upstream/main"},
		{"refs/heads/master", "master"},
		{"refs/heads/main", "main"},
	}
	for _, cand := range order {
		if cand.short == branch {
			continue
		}
		info, ok := refs[cand.full]
		if !ok || info.objectName == "" {
			continue
		}
		if headSHA != "" && info.objectName == headSHA {
			return headSHA
		}
		if base, err := gitOut(ctx, repoPath, "merge-base", info.objectName, branch); err == nil && base != "" {
			return base
		}
	}
	return ""
}

func gitOut(ctx context.Context, repoDir string, args ...string) (string, error) {
	b, err := gitRaw(ctx, repoDir, args...)
	if err != nil {
		return "", err
	}
	return strings.TrimSpace(string(b)), nil
}

func gitRaw(ctx context.Context, repoDir string, args ...string) ([]byte, error) {
	cmd := exec.CommandContext(ctx, "git", append([]string{"-C", repoDir}, args...)...)
	cmd.Env = append(os.Environ(), "GIT_CONFIG_NOSYSTEM=1", "GIT_CONFIG_GLOBAL=/dev/null", "GIT_TERMINAL_PROMPT=0", "LC_ALL=C")
	var stdout, stderr bytes.Buffer
	cmd.Stdout = &stdout
	cmd.Stderr = &stderr
	if err := cmd.Run(); err != nil {
		return nil, fmt.Errorf("git %s: %w: %s", strings.Join(args, " "), err, strings.TrimSpace(stderr.String()))
	}
	return stdout.Bytes(), nil
}
