package review

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/kcalvinalvin/revue/server/internal/diff"
	"github.com/kcalvinalvin/revue/server/internal/outbound"
)

var (
	ErrForcePushRequired = errors.New("remote branch diverged; confirm force-with-lease to rewrite remote history")
	ErrRejectedCommits   = errors.New("one or more commits are marked rejected")
	ErrRemoteNotFound    = errors.New("git remote not found")
	ErrInvalidBranchName = errors.New("invalid remote branch name")
	ErrGHUnavailable     = errors.New("gh CLI is not installed or not authenticated")
	ErrPRBranchNotPushed = errors.New("push the branch to GitHub before creating a pull request")
	ErrInvalidPRRequest  = errors.New("invalid pull request request")
)

var (
	datePrefixRe = regexp.MustCompile(`^\d{4}-\d{2}-\d{2}[-_/]+`)
	ghUserLineRe = regexp.MustCompile(`Logged in to github\.com account ([^\s(]+)`)
	prNumberRe   = regexp.MustCompile(`/pull/(\d+)(?:$|[/?#])`)
)

// PushRemoteTarget describes one git remote configured on the repository and what pushing to it would do.
type PushRemoteTarget struct {
	Name              string `json:"name"`
	URL               string `json:"url"`
	Host              string `json:"host"`
	GitHubRepo        string `json:"githubRepo,omitempty"`
	Allowed           bool   `json:"allowed"`
	IsTrackedUpstream bool   `json:"isTrackedUpstream,omitempty"`
	IsForkMatch       bool   `json:"isForkMatch,omitempty"`
	IsDefault         bool   `json:"isDefault,omitempty"`
	RemoteBranch      string `json:"remoteBranch"`
	RemoteHeadSHA     string `json:"remoteHeadSha,omitempty"`
	RemoteShortSHA    string `json:"remoteShortSha,omitempty"`
	BranchExists      bool   `json:"branchExists"`
	PushKind          string `json:"pushKind"` // new_branch, up_to_date, fast_forward, force_with_lease
	Ahead             int    `json:"ahead,omitempty"`
	Behind            int    `json:"behind,omitempty"`
	BranchURL         string `json:"branchUrl,omitempty"`
	CompareURL        string `json:"compareUrl,omitempty"`
}

// PullRequestInfo describes an existing or newly created GitHub pull request for the review branch.
type PullRequestInfo struct {
	Number     int    `json:"number"`
	Title      string `json:"title"`
	URL        string `json:"url"`
	State      string `json:"state"` // OPEN, MERGED, CLOSED
	IsDraft    bool   `json:"isDraft"`
	BaseRepo   string `json:"baseRepo"`
	BaseBranch string `json:"baseBranch"`
	HeadRef    string `json:"headRef"`
}

// PushCommitSummary is a compact commit entry shown inside the Push sheet.
type PushCommitSummary struct {
	SHA      string `json:"sha"`
	ShortSHA string `json:"shortSha"`
	Subject  string `json:"subject"`
	Decision string `json:"decision"` // yes, no, undecided
}

// PushStatus is returned by GET /v1/reviews/{id}/push-status.
type PushStatus struct {
	ReviewID           string              `json:"reviewId"`
	RepoName           string              `json:"repoName"`
	Branch             string              `json:"branch"`
	BaseRef            string              `json:"baseRef"`
	BaseSHA            string              `json:"baseSha"`
	HeadSHA            string              `json:"headSha"`
	ShortHead          string              `json:"shortHead"`
	Registered         bool                `json:"registered"`
	IsDetachedHead     bool                `json:"isDetachedHead,omitempty"`
	IsDefaultBranch    bool                `json:"isDefaultBranch,omitempty"`
	CommitCount        int                 `json:"commitCount"`
	Approved           int                 `json:"approved"`
	Rejected           int                 `json:"rejected"`
	Pending            int                 `json:"pending"`
	AllApproved        bool                `json:"allApproved"`
	WorktreeDirty      bool                `json:"worktreeDirty,omitempty"`
	DirtyFiles         []string            `json:"dirtyFiles,omitempty"`
	ActiveAgentEdits   int                 `json:"activeAgentEdits,omitempty"`
	Commits            []PushCommitSummary `json:"commits"`
	GitHubUser         string              `json:"githubUser,omitempty"`
	GHAvailable        bool                `json:"ghAvailable"`
	UpstreamRepo       string              `json:"upstreamRepo,omitempty"`
	UpstreamBaseBranch string              `json:"upstreamBaseBranch,omitempty"`
	DefaultRemote      string              `json:"defaultRemote"`
	DefaultSetUpstream bool                `json:"defaultSetUpstream"`
	Remotes            []PushRemoteTarget  `json:"remotes"`
	PullRequest        *PullRequestInfo    `json:"pullRequest,omitempty"`
	SuggestedPRTitle   string              `json:"suggestedPrTitle,omitempty"`
	SuggestedPRBody    string              `json:"suggestedPrBody,omitempty"`
	LastPushedAt       string              `json:"lastPushedAt,omitempty"`
	LastPushedSHA      string              `json:"lastPushedSha,omitempty"`
	LastPushedRemote   string              `json:"lastPushedRemote,omitempty"`
	LastPushedBranch   string              `json:"lastPushedBranch,omitempty"`
	LastPushedURL      string              `json:"lastPushedUrl,omitempty"`
	Warnings           []string            `json:"warnings,omitempty"`
}

// PushOptions configures POST /v1/reviews/{id}/push.
type PushOptions struct {
	ExpectedHeadSHA    string `json:"expectedHeadSha"`
	Remote             string `json:"remote,omitempty"`
	RemoteBranch       string `json:"remoteBranch,omitempty"`
	ForceWithLease     bool   `json:"forceWithLease,omitempty"`
	ExpectedRemoteSHA  string `json:"expectedRemoteSha,omitempty"`
	SetUpstream        *bool  `json:"setUpstream,omitempty"`
	ApproveAll         bool   `json:"approveAll,omitempty"`
	AllowUnapproved    bool   `json:"allowUnapproved,omitempty"`
	AllowRejected      bool   `json:"allowRejected,omitempty"`
	RequireAllApproved bool   `json:"requireAllApproved,omitempty"`
}

// PushResult is returned by POST /v1/reviews/{id}/push.
type PushResult struct {
	Status            string           `json:"status"` // pushed, up_to_date
	Remote            string           `json:"remote"`
	RemoteURL         string           `json:"remoteUrl"`
	GitHubRepo        string           `json:"githubRepo,omitempty"`
	Branch            string           `json:"branch"`
	RemoteBranch      string           `json:"remoteBranch"`
	HeadSHA           string           `json:"headSha"`
	ShortHead         string           `json:"shortHead"`
	PreviousRemoteSHA string           `json:"previousRemoteSha,omitempty"`
	ForceWithLease    bool             `json:"forceWithLease"`
	SetUpstream       bool             `json:"setUpstream"`
	Output            string           `json:"output"`
	BranchURL         string           `json:"branchUrl,omitempty"`
	CompareURL        string           `json:"compareUrl,omitempty"`
	PullRequest       *PullRequestInfo `json:"pullRequest,omitempty"`
	PushedAt          string           `json:"pushedAt"`
}

// CreatePRRequest configures POST /v1/reviews/{id}/pull-request.
type CreatePRRequest struct {
	Remote       string `json:"remote,omitempty"`
	RemoteBranch string `json:"remoteBranch,omitempty"`
	BaseRepo     string `json:"baseRepo,omitempty"`
	BaseBranch   string `json:"baseBranch,omitempty"`
	Title        string `json:"title"`
	Body         string `json:"body"`
	Draft        bool   `json:"draft,omitempty"`
}

// ReviewPushRecord persists the latest successful push and PR metadata for a review ID.
type ReviewPushRecord struct {
	ReviewID     string           `json:"reviewId"`
	RepoPath     string           `json:"repoPath"`
	Branch       string           `json:"branch"`
	Remote       string           `json:"remote"`
	RemoteURL    string           `json:"remoteUrl"`
	GitHubRepo   string           `json:"githubRepo,omitempty"`
	RemoteBranch string           `json:"remoteBranch"`
	HeadSHA      string           `json:"headSha"`
	PushedAt     string           `json:"pushedAt"`
	BranchURL    string           `json:"branchUrl,omitempty"`
	CompareURL   string           `json:"compareUrl,omitempty"`
	PullRequest  *PullRequestInfo `json:"pullRequest,omitempty"`
}

// PushStatusOptions tunes GET /v1/reviews/{id}/push-status.
type PushStatusOptions struct {
	Remote       string
	RemoteBranch string
	Refresh      bool // when true, query live remote refs via git ls-remote and GitHub PR state via gh
}

// GetPushStatus inspects remotes, push safety/plan, worktree cleanliness, and GitHub PR status for review id.
func (m *Manager) GetPushStatus(ctx context.Context, id string, opts PushStatusOptions) (*PushStatus, error) {
	reg, isReg, err := m.resolveReviewWithFlag(ctx, id)
	if err != nil {
		return nil, err
	}
	return m.buildPushStatus(ctx, reg, isReg, opts)
}

func (m *Manager) repoPushMutex(repoPath string) *sync.Mutex {
	key := filepath.Clean(repoPath)
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.pushMu == nil {
		m.pushMu = make(map[string]*sync.Mutex)
	}
	mu, ok := m.pushMu[key]
	if !ok {
		mu = &sync.Mutex{}
		m.pushMu[key] = mu
	}
	return mu
}

// PushWithOptions executes a safe git push (normal or --force-with-lease) to a user-selected or smart-default remote.
func (m *Manager) PushWithOptions(ctx context.Context, id string, opts PushOptions) (*PushResult, error) {
	reg, isReg, err := m.resolveReviewWithFlag(ctx, id)
	if err != nil {
		return nil, err
	}
	if m.isSensitive(reg.RepoPath) {
		return nil, ErrSensitiveRefused
	}

	repoMu := m.repoPushMutex(reg.RepoPath)
	repoMu.Lock()
	defer repoMu.Unlock()

	status, err := m.buildPushStatus(ctx, reg, isReg, PushStatusOptions{
		Remote:       strings.TrimSpace(opts.Remote),
		RemoteBranch: strings.TrimSpace(opts.RemoteBranch),
		Refresh:      true,
	})
	if err != nil {
		return nil, err
	}

	expectedHead := strings.TrimSpace(opts.ExpectedHeadSHA)
	if expectedHead == "" || status.HeadSHA != expectedHead {
		return nil, fmt.Errorf("%w: expected %s, current %s", ErrHeadMoved, expectedHead, status.HeadSHA)
	}

	if opts.RequireAllApproved && !opts.ApproveAll && !status.AllApproved {
		return nil, ErrNotAllApproved
	}
	if status.Rejected > 0 && !opts.AllowRejected {
		return nil, fmt.Errorf("%w (%d rejected)", ErrRejectedCommits, status.Rejected)
	}

	// Select target remote.
	targetRemoteName := strings.TrimSpace(opts.Remote)
	if targetRemoteName == "" {
		targetRemoteName = status.DefaultRemote
	}
	if targetRemoteName == "" {
		return nil, ErrRemoteNotFound
	}
	var target *PushRemoteTarget
	for i := range status.Remotes {
		if status.Remotes[i].Name == targetRemoteName {
			cp := status.Remotes[i]
			target = &cp
			break
		}
	}
	if target == nil {
		return nil, fmt.Errorf("%w: %q", ErrRemoteNotFound, targetRemoteName)
	}
	if !target.Allowed {
		return nil, fmt.Errorf("%w: %s", outbound.ErrPushHostDenied, target.Host)
	}

	remoteBranch := strings.TrimSpace(opts.RemoteBranch)
	if remoteBranch == "" {
		remoteBranch = target.RemoteBranch
	}
	if err := validateRemoteBranchName(ctx, reg.RepoPath, remoteBranch); err != nil {
		return nil, err
	}

	// Re-evaluate remote state if caller overrode remoteBranch vs target default.
	if remoteBranch != target.RemoteBranch {
		m.populateRemoteBranchState(ctx, reg.RepoPath, status.HeadSHA, target, remoteBranch, status.UpstreamRepo, status.UpstreamBaseBranch, true)
	}

	// Check push kind & force-with-lease safety BEFORE mutating any decisions or pushing.
	if target.PushKind == "force_with_lease" && !opts.ForceWithLease {
		return nil, fmt.Errorf("%w (%s/%s is at %s, local HEAD is %s)",
			ErrForcePushRequired, target.Name, remoteBranch, shortSHA(target.RemoteHeadSHA), status.ShortHead)
	}

	// Verify HEAD did not move right before executing push.
	liveHead, err := gitOut(ctx, reg.RepoPath, "rev-parse", "--verify", reg.Branch+"^{commit}")
	if err != nil {
		return nil, err
	}
	if liveHead != expectedHead {
		return nil, fmt.Errorf("%w: expected %s, current %s", ErrHeadMoved, expectedHead, liveHead)
	}

	// Decide whether to set branch upstream (-u).
	setUpstream := false
	if !status.IsDetachedHead {
		if opts.SetUpstream != nil {
			setUpstream = *opts.SetUpstream
		} else {
			// Default -u when branch currently has no feature-branch upstream (e.g. unset or tracks origin/main).
			setUpstream = shouldDefaultSetUpstream(ctx, reg.RepoPath, reg.Branch, target.Name, remoteBranch)
		}
	}

	now := time.Now().UTC().Format(time.RFC3339)
	pushStatusStr := "pushed"
	var gitOutput string
	usedForce := false

	if target.PushKind == "up_to_date" {
		pushStatusStr = "up_to_date"
		gitOutput = fmt.Sprintf("Already up to date on %s/%s (%s).", target.Name, remoteBranch, status.ShortHead)
		if setUpstream && !status.IsDetachedHead {
			// Update local tracking ref & upstream quietly if the ref exists locally.
			if _, err := gitOut(ctx, reg.RepoPath, "rev-parse", "--verify", "refs/remotes/"+target.Name+"/"+remoteBranch); err == nil {
				_, _ = gitOut(ctx, reg.RepoPath, "branch", "--set-upstream-to="+target.Name+"/"+remoteBranch, "--", reg.Branch)
			}
		}
	} else {
		args := []string{"push"}
		if setUpstream {
			args = append(args, "--set-upstream")
		}
		explicitLeaseSHA := strings.TrimSpace(opts.ExpectedRemoteSHA)
		if target.PushKind == "force_with_lease" || (opts.ForceWithLease && explicitLeaseSHA != "") {
			usedForce = true
			leaseExpect := explicitLeaseSHA
			if leaseExpect == "" {
				leaseExpect = target.RemoteHeadSHA
			}
			if leaseExpect != "" {
				args = append(args, fmt.Sprintf("--force-with-lease=refs/heads/%s:%s", remoteBranch, leaseExpect))
			} else {
				args = append(args, "--force-with-lease")
			}
		}
		var srcRef string
		if status.IsDetachedHead {
			srcRef = expectedHead
		} else {
			srcRef = "refs/heads/" + reg.Branch
		}
		refspec := srcRef + ":refs/heads/" + remoteBranch
		args = append(args, "--", target.Name, refspec)

		out, err := m.runGitNetwork(ctx, reg.RepoPath, args...)
		if err != nil {
			return nil, err
		}
		gitOutput = out
	}

	// Only mark pending commits approved AFTER the push itself succeeded (or was already up-to-date).
	if opts.ApproveAll {
		for _, c := range status.Commits {
			if c.Decision == "undecided" {
				_, _ = m.Decide(ctx, id, fmt.Sprintf("push_approve_%s_%d", shortSHA(c.SHA), time.Now().UnixNano()), c.SHA, "yes", 0, 0)
			}
		}
	}

	// Best-effort PR lookup after push if not already known.
	prInfo := status.PullRequest
	if prInfo == nil && target.GitHubRepo != "" && status.GHAvailable && !m.isSensitive(reg.RepoPath) {
		headOwner, _, ok := ParseGitHubRepo(target.URL)
		if ok {
			baseRepo := status.UpstreamRepo
			if baseRepo == "" {
				baseRepo = target.GitHubRepo
			}
			prInfo = m.lookupPullRequest(ctx, reg.RepoPath, baseRepo, headOwner, remoteBranch)
		}
	}

	rec := ReviewPushRecord{
		ReviewID:     id,
		RepoPath:     reg.RepoPath,
		Branch:       reg.Branch,
		Remote:       target.Name,
		RemoteURL:    target.URL,
		GitHubRepo:   target.GitHubRepo,
		RemoteBranch: remoteBranch,
		HeadSHA:      status.HeadSHA,
		PushedAt:     now,
		BranchURL:    target.BranchURL,
		CompareURL:   target.CompareURL,
		PullRequest:  prInfo,
	}

	m.mu.Lock()
	// Preserve previously recorded PR metadata for the same remote+branch if gh lookup was unavailable or timed out.
	if rec.PullRequest == nil {
		if prev, ok := m.getPushRecordLocked(id); ok && prev.PullRequest != nil && prev.Remote == rec.Remote && prev.RemoteBranch == rec.RemoteBranch {
			rec.PullRequest = prev.PullRequest
			prInfo = prev.PullRequest
		}
	}
	_ = m.savePushRecordLocked(rec)
	if pushStatusStr == "pushed" {
		_ = m.appendDecisionLocked(reg.RepoPath, DecisionRecord{
			OpID:      fmt.Sprintf("push_%d", time.Now().UnixNano()),
			At:        now,
			ReviewID:  id,
			RepoPath:  reg.RepoPath,
			Branch:    reg.Branch,
			CommitKey: status.HeadSHA,
			SHA:       status.HeadSHA,
			Decision:  "push",
		})
		_ = m.recordHeadLocked(reg.RepoPath, HeadHistoryRecord{
			At:       now,
			ReviewID: id,
			Branch:   reg.Branch,
			HeadSHA:  status.HeadSHA,
			BaseSHA:  status.BaseSHA,
			Event:    "push",
		})
	}
	m.mu.Unlock()

	return &PushResult{
		Status:            pushStatusStr,
		Remote:            target.Name,
		RemoteURL:         target.URL,
		GitHubRepo:        target.GitHubRepo,
		Branch:            reg.Branch,
		RemoteBranch:      remoteBranch,
		HeadSHA:           status.HeadSHA,
		ShortHead:         status.ShortHead,
		PreviousRemoteSHA: target.RemoteHeadSHA,
		ForceWithLease:    usedForce,
		SetUpstream:       setUpstream,
		Output:            gitOutput,
		BranchURL:         target.BranchURL,
		CompareURL:        target.CompareURL,
		PullRequest:       prInfo,
		PushedAt:          now,
	}, nil
}

// CreatePullRequest opens a GitHub pull request via `gh pr create` (or returns an existing open PR for the branch).
func (m *Manager) CreatePullRequest(ctx context.Context, id string, req CreatePRRequest) (*PullRequestInfo, error) {
	reg, isReg, err := m.resolveReviewWithFlag(ctx, id)
	if err != nil {
		return nil, err
	}
	if m.isSensitive(reg.RepoPath) {
		return nil, ErrSensitiveRefused
	}

	status, err := m.buildPushStatus(ctx, reg, isReg, PushStatusOptions{
		Remote:       strings.TrimSpace(req.Remote),
		RemoteBranch: strings.TrimSpace(req.RemoteBranch),
		Refresh:      true,
	})
	if err != nil {
		return nil, err
	}
	if !status.GHAvailable {
		return nil, ErrGHUnavailable
	}

	remoteName := strings.TrimSpace(req.Remote)
	if remoteName == "" {
		if status.LastPushedRemote != "" {
			remoteName = status.LastPushedRemote
		} else {
			remoteName = status.DefaultRemote
		}
	}
	var target *PushRemoteTarget
	for i := range status.Remotes {
		if status.Remotes[i].Name == remoteName {
			cp := status.Remotes[i]
			target = &cp
			break
		}
	}
	if target == nil {
		return nil, fmt.Errorf("%w: %q", ErrRemoteNotFound, remoteName)
	}
	if !target.Allowed || target.GitHubRepo == "" {
		return nil, fmt.Errorf("%w: remote %q is not an allowed GitHub repository", outbound.ErrPushHostDenied, target.Name)
	}

	remoteBranch := strings.TrimSpace(req.RemoteBranch)
	if remoteBranch == "" {
		if status.LastPushedBranch != "" && status.LastPushedRemote == target.Name {
			remoteBranch = status.LastPushedBranch
		} else {
			remoteBranch = target.RemoteBranch
		}
	}
	if err := validateRemoteBranchName(ctx, reg.RepoPath, remoteBranch); err != nil {
		return nil, err
	}
	if remoteBranch != target.RemoteBranch {
		m.populateRemoteBranchState(ctx, reg.RepoPath, status.HeadSHA, target, remoteBranch, status.UpstreamRepo, status.UpstreamBaseBranch, true)
	}
	if !target.BranchExists {
		return nil, fmt.Errorf("%w (%s/%s not found on remote)", ErrPRBranchNotPushed, target.Name, remoteBranch)
	}

	baseRepo := strings.TrimSpace(req.BaseRepo)
	if baseRepo == "" {
		baseRepo = status.UpstreamRepo
	}
	if baseRepo == "" {
		baseRepo = target.GitHubRepo
	}
	if !isValidGitHubSlug(baseRepo) {
		return nil, fmt.Errorf("%w: invalid base repo %q", ErrInvalidPRRequest, baseRepo)
	}
	baseBranch := strings.TrimSpace(req.BaseBranch)
	if baseBranch == "" {
		baseBranch = status.UpstreamBaseBranch
	}
	if baseBranch == "" {
		baseBranch = "main"
	}
	if err := validateRemoteBranchName(ctx, reg.RepoPath, baseBranch); err != nil {
		return nil, fmt.Errorf("%w: invalid base branch %q", ErrInvalidPRRequest, baseBranch)
	}

	headOwner, _, ok := ParseGitHubRepo(target.URL)
	if !ok {
		return nil, fmt.Errorf("%w: remote %q is not a GitHub URL", ErrInvalidPRRequest, target.Name)
	}
	baseOwner := strings.SplitN(baseRepo, "/", 2)[0]
	headSpec := remoteBranch
	if !strings.EqualFold(baseOwner, headOwner) {
		headSpec = headOwner + ":" + remoteBranch
	}

	// If an open PR already exists for this head, return it cleanly instead of failing.
	if existing := m.lookupPullRequest(ctx, reg.RepoPath, baseRepo, headOwner, remoteBranch); existing != nil && strings.EqualFold(existing.State, "OPEN") {
		m.recordPullRequest(id, reg, target, remoteBranch, status.HeadSHA, existing)
		return existing, nil
	}

	title := strings.TrimSpace(req.Title)
	if title == "" {
		title = status.SuggestedPRTitle
	}
	if title == "" {
		title = remoteBranch
	}
	body := strings.TrimSpace(req.Body)

	args := []string{
		"pr", "create",
		"--repo=" + baseRepo,
		"--base=" + baseBranch,
		"--head=" + headSpec,
		"--title=" + title,
		"--body=" + body,
	}
	if req.Draft {
		args = append(args, "--draft")
	}

	rawOut, err := m.runGH(ctx, reg.RepoPath, args...)
	if err != nil {
		return nil, fmt.Errorf("gh pr create: %w", err)
	}

	prURL := extractFirstURL(string(rawOut))
	var created *PullRequestInfo
	if prURL != "" {
		created = m.viewPullRequestByURL(ctx, reg.RepoPath, prURL, baseRepo, baseBranch, headSpec)
	}
	if created == nil {
		created = m.lookupPullRequest(ctx, reg.RepoPath, baseRepo, headOwner, remoteBranch)
	}
	if created == nil {
		num := 0
		if matches := prNumberRe.FindStringSubmatch(prURL); len(matches) == 2 {
			num, _ = strconv.Atoi(matches[1])
		}
		created = &PullRequestInfo{
			Number:     num,
			Title:      title,
			URL:        prURL,
			State:      "OPEN",
			IsDraft:    req.Draft,
			BaseRepo:   baseRepo,
			BaseBranch: baseBranch,
			HeadRef:    headSpec,
		}
	}

	m.recordPullRequest(id, reg, target, remoteBranch, status.HeadSHA, created)
	return created, nil
}

func (m *Manager) recordPullRequest(id string, reg RegisteredReview, target *PushRemoteTarget, remoteBranch, headSHA string, pr *PullRequestInfo) {
	m.mu.Lock()
	defer m.mu.Unlock()
	records, _ := m.loadPushRecordsLocked()
	rec, ok := records[id]
	if !ok {
		rec = ReviewPushRecord{
			ReviewID:     id,
			RepoPath:     reg.RepoPath,
			Branch:       reg.Branch,
			Remote:       target.Name,
			RemoteURL:    target.URL,
			GitHubRepo:   target.GitHubRepo,
			RemoteBranch: remoteBranch,
			HeadSHA:      headSHA,
			PushedAt:     time.Now().UTC().Format(time.RFC3339),
			BranchURL:    target.BranchURL,
			CompareURL:   target.CompareURL,
		}
	}
	rec.PullRequest = pr
	records[id] = rec
	_ = m.savePushRecordsLocked(records)
}

func (m *Manager) buildPushStatus(ctx context.Context, reg RegisteredReview, isReg bool, opts PushStatusOptions) (*PushStatus, error) {
	headSHA, err := gitOut(ctx, reg.RepoPath, "rev-parse", "--verify", reg.Branch+"^{commit}")
	if err != nil {
		return nil, err
	}
	baseSHA := ""
	if reg.BaseRef != "" {
		if b, err := gitOut(ctx, reg.RepoPath, "rev-parse", "--verify", reg.BaseRef+"^{commit}"); err == nil {
			baseSHA = b
		}
		if baseSHA != "" {
			if mb, err := gitOut(ctx, reg.RepoPath, "merge-base", baseSHA, headSHA); err == nil && mb != "" {
				baseSHA = mb
			}
		}
	}

	var commitSHAs []string
	if baseSHA != "" && baseSHA != headSHA {
		if revList, err := gitOut(ctx, reg.RepoPath, "rev-list", "--reverse", baseSHA+".."+headSHA); err == nil && revList != "" {
			commitSHAs = strings.Fields(revList)
		}
	}

	records, _ := m.loadDecisions(reg.RepoPath)
	eff := computeEffectiveDecisions(records)

	approved, rejected, pending := 0, 0, 0
	commits := make([]PushCommitSummary, 0, len(commitSHAs))
	for _, sha := range commitSHAs {
		key, err := ComputeCommitKey(ctx, reg.RepoPath, sha)
		if err != nil {
			key = sha
		}
		dec := eff.stateFor(key, sha)
		switch dec {
		case "yes":
			approved++
		case "no":
			rejected++
		default:
			pending++
		}
		subj, _ := gitOut(ctx, reg.RepoPath, "show", "-s", "--format=%s", sha)
		commits = append(commits, PushCommitSummary{
			SHA:      sha,
			ShortSHA: shortSHA(sha),
			Subject:  subj,
			Decision: dec,
		})
	}
	allApproved := len(commits) > 0 && approved == len(commits)

	// Check working tree cleanliness (informational warning only; git push pushes committed HEAD).
	var dirtyFiles []string
	if porcelain, err := gitRaw(ctx, reg.RepoPath, "status", "--porcelain=v1"); err == nil {
		for _, line := range strings.Split(strings.TrimRight(string(porcelain), "\r\n"), "\n") {
			if strings.TrimSpace(line) == "" {
				continue
			}
			if len(line) > 3 {
				dirtyFiles = append(dirtyFiles, strings.TrimSpace(line[3:]))
			} else {
				dirtyFiles = append(dirtyFiles, strings.TrimSpace(line))
			}
		}
	}

	isDetached := reg.Branch == "HEAD" || strings.TrimSpace(reg.Branch) == ""
	defaultTargetBranch := reg.Branch
	if isDetached {
		defaultTargetBranch = ""
	}
	requestedBranch := strings.TrimSpace(opts.RemoteBranch)
	if requestedBranch != "" {
		if err := validateRemoteBranchName(ctx, reg.RepoPath, requestedBranch); err != nil {
			return nil, err
		}
		defaultTargetBranch = requestedBranch
	}

	m.mu.Lock()
	savedPush, hasSavedPush := m.getPushRecordLocked(reg.ID)
	m.mu.Unlock()

	ghUser, ghAvail := m.detectGitHubUser(ctx, reg.RepoPath)
	if m.isSensitive(reg.RepoPath) {
		ghAvail = false
	}

	upstreamRepo, upstreamBaseBranch := m.detectUpstreamPRTarget(ctx, reg.RepoPath, reg.BaseRef)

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

		isForkMatch := false
		if ghUser != "" && isGH && strings.EqualFold(owner, ghUser) {
			if originRepoName == "" || strings.EqualFold(repoName, originRepoName) {
				isForkMatch = true
			}
		}

		t := PushRemoteTarget{
			Name:              name,
			URL:               u,
			Host:              host,
			GitHubRepo:        ghSlug,
			Allowed:           allowed,
			IsTrackedUpstream: isTrackedFeature,
			IsForkMatch:       isForkMatch,
			RemoteBranch:      defaultTargetBranch,
		}
		targets = append(targets, t)
	}

	defaultRemote := pickDefaultPushRemote(targets, savedPush, hasSavedPush, ghUser)
	for i := range targets {
		if targets[i].Name == defaultRemote {
			targets[i].IsDefault = true
		}
	}

	// Sort: default first -> fork matches -> same ghUser -> origin/upstream -> alphabetical.
	sort.SliceStable(targets, func(i, j int) bool {
		return remoteSortRank(targets[i], ghUser) < remoteSortRank(targets[j], ghUser)
	})

	// Determine which single remote should get a live `git ls-remote` check when Refresh=true.
	liveCheckRemote := strings.TrimSpace(opts.Remote)
	if liveCheckRemote == "" {
		liveCheckRemote = defaultRemote
	}

	for i := range targets {
		doLive := opts.Refresh && targets[i].Allowed && targets[i].Name == liveCheckRemote
		m.populateRemoteBranchState(ctx, reg.RepoPath, headSHA, &targets[i], defaultTargetBranch, upstreamRepo, upstreamBaseBranch, doLive)
	}

	// Lookup existing GitHub PR (best-effort) for the active/default remote.
	var prInfo *PullRequestInfo
	var activeTarget *PushRemoteTarget
	for i := range targets {
		if targets[i].Name == liveCheckRemote {
			activeTarget = &targets[i]
			break
		}
	}
	if activeTarget == nil && len(targets) > 0 {
		activeTarget = &targets[0]
	}

	if activeTarget != nil && activeTarget.Allowed && activeTarget.GitHubRepo != "" && defaultTargetBranch != "" {
		if opts.Refresh && ghAvail {
			headOwner, _, ok := ParseGitHubRepo(activeTarget.URL)
			if ok {
				baseRepo := upstreamRepo
				if baseRepo == "" {
					baseRepo = activeTarget.GitHubRepo
				}
				prInfo = m.lookupPullRequest(ctx, reg.RepoPath, baseRepo, headOwner, defaultTargetBranch)
				if prInfo != nil && hasSavedPush && savedPush.Remote == activeTarget.Name && savedPush.RemoteBranch == defaultTargetBranch {
					m.mu.Lock()
					if cur, ok := m.getPushRecordLocked(reg.ID); ok {
						cur.PullRequest = prInfo
						_ = m.savePushRecordLocked(cur)
					}
					m.mu.Unlock()
				}
			}
		} else if hasSavedPush && savedPush.PullRequest != nil && savedPush.Remote == activeTarget.Name && savedPush.RemoteBranch == defaultTargetBranch {
			prInfo = savedPush.PullRequest
		}
	}

	suggestedTitle, suggestedBody := buildSuggestedPR(ctx, reg.RepoPath, defaultTargetBranch, commits)

	var warnings []string
	if isDetached {
		warnings = append(warnings, "Detached HEAD: specify a target remote branch name before pushing.")
	}
	if isDefaultBranchName(defaultTargetBranch) {
		warnings = append(warnings, fmt.Sprintf("Target branch %q is a default branch.", defaultTargetBranch))
	}
	if len(dirtyFiles) > 0 {
		warnings = append(warnings, fmt.Sprintf("%d uncommitted working-tree change(s) will not be pushed.", len(dirtyFiles)))
	}
	if rejected > 0 {
		warnings = append(warnings, fmt.Sprintf("%d commit(s) are marked rejected.", rejected))
	}
	if activeTarget != nil && activeTarget.PushKind == "force_with_lease" {
		warnings = append(warnings, fmt.Sprintf("Pushing to %s/%s requires --force-with-lease (rewrites remote %s).", activeTarget.Name, defaultTargetBranch, activeTarget.RemoteShortSHA))
	}

	defaultSetUpstream := false
	if !isDetached && activeTarget != nil && defaultTargetBranch != "" {
		defaultSetUpstream = shouldDefaultSetUpstream(ctx, reg.RepoPath, reg.Branch, activeTarget.Name, defaultTargetBranch)
	}

	status := &PushStatus{
		ReviewID:           reg.ID,
		RepoName:           reg.RepoName,
		Branch:             reg.Branch,
		BaseRef:            reg.BaseRef,
		BaseSHA:            baseSHA,
		HeadSHA:            headSHA,
		ShortHead:          shortSHA(headSHA),
		Registered:         isReg,
		IsDetachedHead:     isDetached,
		IsDefaultBranch:    isDefaultBranchName(defaultTargetBranch),
		CommitCount:        len(commits),
		Approved:           approved,
		Rejected:           rejected,
		Pending:            pending,
		AllApproved:        allApproved,
		WorktreeDirty:      len(dirtyFiles) > 0,
		DirtyFiles:         dirtyFiles,
		Commits:            commits,
		GitHubUser:         ghUser,
		GHAvailable:        ghAvail,
		UpstreamRepo:       upstreamRepo,
		UpstreamBaseBranch: upstreamBaseBranch,
		DefaultRemote:      defaultRemote,
		DefaultSetUpstream: defaultSetUpstream,
		Remotes:            targets,
		PullRequest:        prInfo,
		SuggestedPRTitle:   suggestedTitle,
		SuggestedPRBody:    suggestedBody,
		Warnings:           warnings,
	}
	if hasSavedPush {
		status.LastPushedAt = savedPush.PushedAt
		status.LastPushedSHA = savedPush.HeadSHA
		status.LastPushedRemote = savedPush.Remote
		status.LastPushedBranch = savedPush.RemoteBranch
		status.LastPushedURL = savedPush.BranchURL
	}
	return status, nil
}

func (m *Manager) populateRemoteBranchState(
	ctx context.Context,
	repoPath string,
	headSHA string,
	target *PushRemoteTarget,
	remoteBranch string,
	upstreamRepo string,
	upstreamBaseBranch string,
	queryLiveRemote bool,
) {
	target.RemoteBranch = remoteBranch
	target.RemoteHeadSHA = ""
	target.RemoteShortSHA = ""
	target.BranchExists = false
	target.Ahead = 0
	target.Behind = 0
	target.PushKind = "new_branch"
	target.BranchURL = ""
	target.CompareURL = ""

	if target.GitHubRepo != "" && remoteBranch != "" {
		escapedBranch := escapePathSegments(remoteBranch)
		target.BranchURL = fmt.Sprintf("https://github.com/%s/tree/%s", target.GitHubRepo, escapedBranch)
		baseRepo := upstreamRepo
		if baseRepo == "" {
			baseRepo = target.GitHubRepo
		}
		baseBranch := upstreamBaseBranch
		if baseBranch == "" {
			baseBranch = "main"
		}
		owner, repoName, ok := ParseGitHubRepo(target.URL)
		if ok {
			if strings.EqualFold(baseRepo, target.GitHubRepo) {
				target.CompareURL = fmt.Sprintf("https://github.com/%s/compare/%s...%s?expand=1",
					baseRepo, escapePathSegments(baseBranch), escapedBranch)
			} else {
				target.CompareURL = fmt.Sprintf("https://github.com/%s/compare/%s...%s:%s:%s?expand=1",
					baseRepo, escapePathSegments(baseBranch), url.PathEscape(owner), url.PathEscape(repoName), escapedBranch)
			}
		}
	}

	if remoteBranch == "" {
		return
	}

	remoteSHA := ""
	queriedLive := false
	if queryLiveRemote {
		lsCtx, cancel := context.WithTimeout(ctx, 6*time.Second)
		out, err := m.runGitNetwork(lsCtx, repoPath, "ls-remote", "--heads", "--", target.Name, "refs/heads/"+remoteBranch)
		cancel()
		if err == nil {
			queriedLive = true
			for _, line := range strings.Split(out, "\n") {
				fields := strings.Fields(line)
				if len(fields) >= 2 && fields[1] == "refs/heads/"+remoteBranch {
					remoteSHA = fields[0]
					break
				}
			}
		}
	}
	if !queriedLive {
		if refSHA, err := gitOut(ctx, repoPath, "rev-parse", "--verify", "refs/remotes/"+target.Name+"/"+remoteBranch); err == nil && refSHA != "" {
			remoteSHA = refSHA
		}
	}

	if remoteSHA == "" {
		target.BranchExists = false
		target.PushKind = "new_branch"
		return
	}

	target.BranchExists = true
	target.RemoteHeadSHA = remoteSHA
	target.RemoteShortSHA = shortSHA(remoteSHA)

	if remoteSHA == headSHA {
		target.PushKind = "up_to_date"
		return
	}

	// Check ancestry if remoteSHA exists in local object database.
	if _, err := gitOut(ctx, repoPath, "cat-file", "-e", remoteSHA+"^{commit}"); err == nil {
		if counts, err := gitOut(ctx, repoPath, "rev-list", "--left-right", "--count", remoteSHA+"..."+headSHA); err == nil {
			fields := strings.Fields(counts)
			if len(fields) == 2 {
				target.Behind, _ = strconv.Atoi(fields[0])
				target.Ahead, _ = strconv.Atoi(fields[1])
			}
		}
		if _, err := gitOut(ctx, repoPath, "merge-base", "--is-ancestor", remoteSHA, headSHA); err == nil {
			target.PushKind = "fast_forward"
			return
		}
	}
	target.PushKind = "force_with_lease"
}

func (m *Manager) isRemoteURLAllowed(repoPath, remoteURL, host string) bool {
	if m.isSensitive(repoPath) {
		return false
	}
	if m.Guard != nil {
		return m.Guard.CheckPushRemote(repoPath, remoteURL) == nil
	}
	if strings.EqualFold(host, "github.com") {
		return true
	}
	if m.allowLocalRemotes && host == "" {
		return true
	}
	return false
}

func (m *Manager) detectUpstreamPRTarget(ctx context.Context, repoPath, baseRef string) (string, string) {
	baseBranch := ""
	baseRemote := ""

	// Try extracting <remote>/<branch> from baseRef (e.g. "origin/main" or "origin/master").
	if idx := strings.IndexByte(baseRef, '/'); idx > 0 {
		candRemote := baseRef[:idx]
		candBranch := baseRef[idx+1:]
		if !strings.HasPrefix(candRemote, "-") {
			if _, err := gitOut(ctx, repoPath, "remote", "get-url", "--", candRemote); err == nil {
				baseRemote = candRemote
				if candBranch != "" && candBranch != "HEAD" {
					baseBranch = candBranch
				}
			}
		}
	}

	if baseRemote == "" {
		for _, cand := range []string{"upstream", "origin"} {
			if _, err := gitOut(ctx, repoPath, "remote", "get-url", "--", cand); err == nil {
				baseRemote = cand
				break
			}
		}
	}

	if baseRemote != "" && baseBranch == "" {
		if sym, err := gitOut(ctx, repoPath, "symbolic-ref", "--quiet", "--short", "refs/remotes/"+baseRemote+"/HEAD"); err == nil && strings.HasPrefix(sym, baseRemote+"/") {
			baseBranch = strings.TrimPrefix(sym, baseRemote+"/")
		}
	}
	if baseRemote != "" && baseBranch == "" {
		for _, cand := range []string{"main", "master"} {
			if _, err := gitOut(ctx, repoPath, "rev-parse", "--verify", "refs/remotes/"+baseRemote+"/"+cand); err == nil {
				baseBranch = cand
				break
			}
		}
	}
	if baseBranch == "" {
		baseBranch = "main"
	}

	upstreamRepo := ""
	if baseRemote != "" {
		if u, err := gitOut(ctx, repoPath, "remote", "get-url", "--", baseRemote); err == nil {
			if owner, repo, ok := ParseGitHubRepo(u); ok {
				upstreamRepo = owner + "/" + repo
			}
		}
	}
	return upstreamRepo, baseBranch
}

func (m *Manager) detectGitHubUser(ctx context.Context, repoPath string) (string, bool) {
	m.mu.Lock()
	if m.ghUserCheckedAt.After(time.Now().Add(-5 * time.Minute)) {
		u, ok := m.ghUserCache, m.ghAvailCache
		m.mu.Unlock()
		return u, ok
	}
	m.mu.Unlock()

	if m.ghRunner == nil {
		if _, err := exec.LookPath("gh"); err != nil {
			m.mu.Lock()
			m.ghUserCache = ""
			m.ghAvailCache = false
			m.ghUserCheckedAt = time.Now()
			m.mu.Unlock()
			return "", false
		}
	}

	checkCtx, cancel := context.WithTimeout(ctx, 4*time.Second)
	defer cancel()
	out, err := m.runGH(checkCtx, repoPath, "auth", "status")
	user := ""
	avail := false
	if matches := ghUserLineRe.FindSubmatch(out); len(matches) == 2 {
		user = strings.TrimSpace(string(matches[1]))
		avail = user != ""
	}
	if !avail && err == nil {
		if apiOut, apiErr := m.runGH(checkCtx, repoPath, "api", "user", "--jq", ".login"); apiErr == nil {
			if u := strings.TrimSpace(string(apiOut)); u != "" && !strings.ContainsAny(u, " \t\r\n") {
				user = u
				avail = true
			}
		}
	}

	m.mu.Lock()
	m.ghUserCache = user
	m.ghAvailCache = avail
	m.ghUserCheckedAt = time.Now()
	m.mu.Unlock()
	return user, avail
}

func (m *Manager) lookupPullRequest(ctx context.Context, repoPath, baseRepo, headOwner, remoteBranch string) *PullRequestInfo {
	if baseRepo == "" || remoteBranch == "" || !isValidGitHubSlug(baseRepo) {
		return nil
	}
	baseOwner := strings.SplitN(baseRepo, "/", 2)[0]
	headSpec := remoteBranch
	if headOwner != "" && !strings.EqualFold(baseOwner, headOwner) {
		headSpec = headOwner + ":" + remoteBranch
	}

	prCtx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	out, err := m.runGH(prCtx, repoPath,
		"pr", "list",
		"--repo="+baseRepo,
		"--head="+headSpec,
		"--state=all",
		"--limit=5",
		"--json=number,title,url,state,isDraft,baseRefName,headRefName",
	)
	if err != nil {
		return nil
	}
	var items []struct {
		Number      int    `json:"number"`
		Title       string `json:"title"`
		URL         string `json:"url"`
		State       string `json:"state"`
		IsDraft     bool   `json:"isDraft"`
		BaseRefName string `json:"baseRefName"`
		HeadRefName string `json:"headRefName"`
	}
	if err := json.Unmarshal(out, &items); err != nil || len(items) == 0 {
		return nil
	}
	chosen := items[0]
	for _, it := range items {
		if strings.EqualFold(it.State, "OPEN") {
			chosen = it
			break
		}
	}
	return &PullRequestInfo{
		Number:     chosen.Number,
		Title:      chosen.Title,
		URL:        chosen.URL,
		State:      chosen.State,
		IsDraft:    chosen.IsDraft,
		BaseRepo:   baseRepo,
		BaseBranch: chosen.BaseRefName,
		HeadRef:    headSpec,
	}
}

func (m *Manager) viewPullRequestByURL(ctx context.Context, repoPath, prURL, baseRepo, baseBranch, headSpec string) *PullRequestInfo {
	prCtx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	out, err := m.runGH(prCtx, repoPath,
		"pr", "view", prURL,
		"--json", "number,title,url,state,isDraft,baseRefName,headRefName",
	)
	if err != nil {
		return nil
	}
	var item struct {
		Number      int    `json:"number"`
		Title       string `json:"title"`
		URL         string `json:"url"`
		State       string `json:"state"`
		IsDraft     bool   `json:"isDraft"`
		BaseRefName string `json:"baseRefName"`
		HeadRefName string `json:"headRefName"`
	}
	if err := json.Unmarshal(out, &item); err != nil || item.URL == "" {
		return nil
	}
	if item.BaseRefName != "" {
		baseBranch = item.BaseRefName
	}
	return &PullRequestInfo{
		Number:     item.Number,
		Title:      item.Title,
		URL:        item.URL,
		State:      item.State,
		IsDraft:    item.IsDraft,
		BaseRepo:   baseRepo,
		BaseBranch: baseBranch,
		HeadRef:    headSpec,
	}
}

func (m *Manager) runGH(ctx context.Context, repoDir string, args ...string) ([]byte, error) {
	if m.ghRunner != nil {
		return m.ghRunner(ctx, repoDir, args...)
	}
	cmd := exec.CommandContext(ctx, "gh", args...)
	cmd.Dir = repoDir
	cmd.Env = append(os.Environ(), "GH_PROMPT_DISABLED=1", "NO_COLOR=1", "CLICOLOR=0", "LC_ALL=C")
	var stdout, stderr bytes.Buffer
	cmd.Stdout = &stdout
	cmd.Stderr = &stderr
	err := cmd.Run()
	combined := stdout.Bytes()
	if len(combined) == 0 && stderr.Len() > 0 {
		combined = stderr.Bytes()
	}
	if err != nil {
		errText := strings.TrimSpace(stderr.String())
		if errText == "" {
			errText = strings.TrimSpace(stdout.String())
		}
		return combined, fmt.Errorf("gh %s: %w: %s", strings.Join(args, " "), err, errText)
	}
	return combined, nil
}

// ParseGitHubRepo extracts (owner, repo, true) from SSH or HTTPS GitHub URLs.
func ParseGitHubRepo(remoteURL string) (string, string, bool) {
	remoteURL = strings.TrimSpace(remoteURL)
	if remoteURL == "" {
		return "", "", false
	}
	host, err := outbound.ExtractRemoteHost(remoteURL)
	if err != nil || !strings.EqualFold(host, "github.com") {
		return "", "", false
	}

	var pathPart string
	if strings.Contains(remoteURL, "://") {
		u, err := url.Parse(remoteURL)
		if err != nil {
			return "", "", false
		}
		pathPart = u.Path
	} else {
		colon := strings.IndexByte(remoteURL, ':')
		if colon < 0 {
			return "", "", false
		}
		pathPart = remoteURL[colon+1:]
	}

	pathPart = strings.TrimPrefix(pathPart, "/")
	pathPart = strings.TrimSuffix(pathPart, "/")
	pathPart = strings.TrimSuffix(pathPart, ".git")
	parts := strings.Split(pathPart, "/")
	if len(parts) != 2 {
		return "", "", false
	}
	owner, repo := strings.TrimSpace(parts[0]), strings.TrimSpace(parts[1])
	if owner == "" || repo == "" || strings.ContainsAny(owner+repo, " \t\r\n") || owner == ".." || repo == ".." {
		return "", "", false
	}
	return owner, repo, true
}

func isValidGitHubSlug(slug string) bool {
	parts := strings.Split(slug, "/")
	if len(parts) != 2 {
		return false
	}
	for _, p := range parts {
		if p == "" || p == "." || p == ".." || strings.HasPrefix(p, "-") {
			return false
		}
		for i := 0; i < len(p); i++ {
			ch := p[i]
			ok := (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9') || ch == '-' || ch == '_' || ch == '.'
			if !ok {
				return false
			}
		}
	}
	return true
}

func listGitRemotes(ctx context.Context, repoPath string) []string {
	out, err := gitOut(ctx, repoPath, "remote")
	if err != nil || out == "" {
		return nil
	}
	var names []string
	seen := make(map[string]bool)
	for _, line := range strings.Split(out, "\n") {
		name := strings.TrimSpace(line)
		if name == "" || seen[name] {
			continue
		}
		seen[name] = true
		names = append(names, name)
	}
	return names
}

func pickDefaultPushRemote(targets []PushRemoteTarget, saved ReviewPushRecord, hasSaved bool, ghUser string) string {
	allowed := make([]PushRemoteTarget, 0, len(targets))
	for _, t := range targets {
		if t.Allowed {
			allowed = append(allowed, t)
		}
	}
	if len(allowed) == 0 {
		if len(targets) > 0 {
			return targets[0].Name
		}
		return ""
	}
	// 1. Explicit feature-branch tracking upstream (not origin/main or origin/master).
	for _, t := range allowed {
		if t.IsTrackedUpstream {
			return t.Name
		}
	}
	// 2. Last pushed remote for this review if still allowed.
	if hasSaved && saved.Remote != "" {
		for _, t := range allowed {
			if t.Name == saved.Remote {
				return t.Name
			}
		}
	}
	// 3. Fork remote owned by authenticated GitHub user matching origin's repo name.
	for _, t := range allowed {
		if t.IsForkMatch && t.Name != "origin" {
			return t.Name
		}
	}
	for _, t := range allowed {
		if t.IsForkMatch {
			return t.Name
		}
	}
	// 4. Any remote owned by authenticated GitHub user.
	if ghUser != "" {
		for _, t := range allowed {
			if owner, _, ok := ParseGitHubRepo(t.URL); ok && strings.EqualFold(owner, ghUser) {
				return t.Name
			}
		}
	}
	// 5. origin fallback, else first allowed remote.
	for _, t := range allowed {
		if t.Name == "origin" {
			return t.Name
		}
	}
	return allowed[0].Name
}

func remoteSortRank(t PushRemoteTarget, ghUser string) string {
	prefix := "5"
	switch {
	case t.IsDefault:
		prefix = "0"
	case t.Allowed && t.IsForkMatch:
		prefix = "1"
	case t.Allowed && ghUser != "" && strings.HasPrefix(strings.ToLower(t.GitHubRepo), strings.ToLower(ghUser)+"/"):
		prefix = "2"
	case t.Allowed && (t.Name == "origin" || t.Name == "upstream"):
		prefix = "3"
	case t.Allowed:
		prefix = "4"
	}
	return prefix + ":" + strings.ToLower(t.Name)
}

func shouldDefaultSetUpstream(ctx context.Context, repoPath, localBranch, remoteName, remoteBranch string) bool {
	if localBranch == "" || localBranch == "HEAD" || isDefaultBranchName(localBranch) {
		return false
	}
	curRemote, _ := gitOut(ctx, repoPath, "config", "--get", "branch."+localBranch+".remote")
	curMerge, _ := gitOut(ctx, repoPath, "config", "--get", "branch."+localBranch+".merge")
	curMerge = strings.TrimPrefix(curMerge, "refs/heads/")
	if curRemote == "" || curMerge == "" {
		return true
	}
	// If currently tracking base branch (e.g. origin/main or origin/master), point upstream at the pushed feature branch.
	if isDefaultBranchName(curMerge) {
		return true
	}
	return curRemote == remoteName && curMerge == remoteBranch
}

func isDefaultBranchName(name string) bool {
	n := strings.ToLower(strings.TrimSpace(name))
	return n == "main" || n == "master"
}

func validateRemoteBranchName(ctx context.Context, repoPath, branch string) error {
	branch = strings.TrimSpace(branch)
	if branch == "" || branch == "HEAD" || strings.HasPrefix(branch, "-") || strings.ContainsAny(branch, " \t\r\n:") {
		return fmt.Errorf("%w: %q", ErrInvalidBranchName, branch)
	}
	if err := diff.ValidateRefName(branch); err != nil {
		return fmt.Errorf("%w: %v", ErrInvalidBranchName, err)
	}
	if _, err := gitOut(ctx, repoPath, "check-ref-format", "--branch", branch); err != nil {
		return fmt.Errorf("%w: %q", ErrInvalidBranchName, branch)
	}
	return nil
}

func buildSuggestedPR(ctx context.Context, repoPath, branch string, commits []PushCommitSummary) (string, string) {
	if len(commits) == 1 {
		body, _ := gitOut(ctx, repoPath, "show", "-s", "--format=%b", commits[0].SHA)
		return strings.TrimSpace(commits[0].Subject), strings.TrimSpace(body)
	}

	title := ""
	if branch != "" && branch != "HEAD" {
		cleaned := datePrefixRe.ReplaceAllString(branch, "")
		cleaned = strings.NewReplacer("-", " ", "_", " ", "/", ": ").Replace(cleaned)
		cleaned = strings.TrimSpace(cleaned)
		if cleaned != "" {
			title = strings.ToUpper(cleaned[:1]) + cleaned[1:]
		}
	}
	if title == "" && len(commits) > 0 {
		title = commits[len(commits)-1].Subject
	}

	var b strings.Builder
	if len(commits) > 0 {
		b.WriteString("## Summary\n\n")
		for _, c := range commits {
			fmt.Fprintf(&b, "- %s (`%s`)\n", c.Subject, c.ShortSHA)
		}
	}
	return title, strings.TrimSpace(b.String())
}

func escapePathSegments(s string) string {
	parts := strings.Split(s, "/")
	for i := range parts {
		parts[i] = url.PathEscape(parts[i])
	}
	return strings.Join(parts, "/")
}

func extractFirstURL(text string) string {
	for _, field := range strings.Fields(text) {
		if strings.HasPrefix(field, "https://") || strings.HasPrefix(field, "http://") {
			return strings.TrimRight(field, ".,;)")
		}
	}
	return ""
}

func shortSHA(sha string) string {
	if len(sha) > 10 {
		return sha[:10]
	}
	return sha
}

func (m *Manager) pushStatePath() string {
	return filepath.Join(m.StateDir, "push_state.json")
}

func (m *Manager) loadPushRecordsLocked() (map[string]ReviewPushRecord, error) {
	b, err := os.ReadFile(m.pushStatePath())
	if err != nil {
		if os.IsNotExist(err) {
			return map[string]ReviewPushRecord{}, nil
		}
		return nil, err
	}
	var out map[string]ReviewPushRecord
	if err := json.Unmarshal(b, &out); err != nil {
		return map[string]ReviewPushRecord{}, err
	}
	if out == nil {
		out = map[string]ReviewPushRecord{}
	}
	return out, nil
}

func (m *Manager) getPushRecordLocked(reviewID string) (ReviewPushRecord, bool) {
	records, err := m.loadPushRecordsLocked()
	if err != nil {
		return ReviewPushRecord{}, false
	}
	rec, ok := records[reviewID]
	return rec, ok
}

func (m *Manager) savePushRecordLocked(rec ReviewPushRecord) error {
	records, _ := m.loadPushRecordsLocked()
	if records == nil {
		records = map[string]ReviewPushRecord{}
	}
	records[rec.ReviewID] = rec
	return m.savePushRecordsLocked(records)
}

func (m *Manager) savePushRecordsLocked(records map[string]ReviewPushRecord) error {
	if err := os.MkdirAll(m.StateDir, 0700); err != nil {
		return err
	}
	b, err := json.MarshalIndent(records, "", "  ")
	if err != nil {
		return err
	}
	tmp := m.pushStatePath() + ".tmp"
	if err := os.WriteFile(tmp, b, 0600); err != nil {
		return err
	}
	return os.Rename(tmp, m.pushStatePath())
}

// resolveSSHAuthSock returns an active SSH agent socket path if one is available in the environment
// or standard systemd/XDG user runtime directory.
func resolveSSHAuthSock() string {
	if sock := strings.TrimSpace(os.Getenv("SSH_AUTH_SOCK")); sock != "" {
		if isUnixSocket(sock) {
			return sock
		}
	}
	runtimeDir := strings.TrimSpace(os.Getenv("XDG_RUNTIME_DIR"))
	if runtimeDir == "" {
		runtimeDir = fmt.Sprintf("/run/user/%d", os.Getuid())
	}
	candidates := []string{
		filepath.Join(runtimeDir, "ssh-agent"),
		filepath.Join(runtimeDir, "ssh-agent.socket"),
		filepath.Join(runtimeDir, "gnupg", "S.gpg-agent.ssh"),
	}
	for _, cand := range candidates {
		if isUnixSocket(cand) {
			return cand
		}
	}
	return ""
}

func isUnixSocket(path string) bool {
	fi, err := os.Stat(path)
	if err != nil {
		return false
	}
	return fi.Mode()&os.ModeSocket != 0
}

func (m *Manager) runGitNetwork(ctx context.Context, repoDir string, args ...string) (string, error) {
	if m.gitNetworkRunner != nil {
		return m.gitNetworkRunner(ctx, repoDir, args...)
	}
	return gitNetworkOut(ctx, repoDir, args...)
}

// gitNetworkOut runs git commands that talk to remotes (push, ls-remote) with non-interactive SSH/credential handling
// while preserving user credential helpers and detecting the user's systemd ssh-agent socket.
func gitNetworkOut(ctx context.Context, repoDir string, args ...string) (string, error) {
	fullArgs := append([]string{"-C", repoDir, "-c", "color.ui=never"}, args...)
	cmd := exec.CommandContext(ctx, "git", fullArgs...)
	env := os.Environ()
	env = setEnvVar(env, "GIT_TERMINAL_PROMPT", "0")
	env = setEnvVar(env, "LC_ALL", "C")
	if sock := resolveSSHAuthSock(); sock != "" {
		env = setEnvVar(env, "SSH_AUTH_SOCK", sock)
	}
	if strings.TrimSpace(os.Getenv("GIT_SSH_COMMAND")) == "" {
		env = setEnvVar(env, "GIT_SSH_COMMAND", "ssh -o BatchMode=yes -o ConnectTimeout=15")
	}
	cmd.Env = env
	var stdout, stderr bytes.Buffer
	cmd.Stdout = &stdout
	cmd.Stderr = &stderr
	if err := cmd.Run(); err != nil {
		errDetail := strings.TrimSpace(stderr.String())
		if errDetail == "" {
			errDetail = strings.TrimSpace(stdout.String())
		}
		return "", fmt.Errorf("git %s: %w: %s", strings.Join(args, " "), err, errDetail)
	}
	out := strings.TrimSpace(stdout.String())
	if out == "" {
		out = strings.TrimSpace(stderr.String())
	}
	return out, nil
}

func setEnvVar(env []string, key, value string) []string {
	prefix := key + "="
	out := make([]string, 0, len(env)+1)
	replaced := false
	for _, kv := range env {
		if strings.HasPrefix(kv, prefix) {
			if !replaced {
				out = append(out, prefix+value)
				replaced = true
			}
			continue
		}
		out = append(out, kv)
	}
	if !replaced {
		out = append(out, prefix+value)
	}
	return out
}
