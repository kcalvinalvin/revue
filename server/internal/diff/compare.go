package diff

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"os/exec"
	"regexp"
	"strconv"
	"strings"
)

const (
	// gitEmptyTreeSHA1 is Git's well-known empty tree object ID for SHA-1 repositories.
	gitEmptyTreeSHA1 = "4b825dc642cb6eb9a060e54bf8d69288fbee4904"

	// maxRangeDiffCommits bounds per-commit range-diff extraction for huge historical comparisons.
	maxRangeDiffCommits = 100

	// maxRangeDiffTextBytes bounds raw git range-diff text returned in API payloads.
	maxRangeDiffTextBytes = 512 * 1024
)

// CompareRequest specifies how to diff a branch range against an existing commit.
type CompareRequest struct {
	RepoDir    string
	RepoName   string
	BaseRef    string // Current branch's upstream base (e.g., origin/main or base SHA)
	HeadRef    string // Current branch head (e.g., branch name or HEAD)
	AgainstRef string // Existing commit/ref to compare against (e.g., origin/<branch>, old SHA, HEAD~2)
	OldBaseRef string // Optional explicit base for AgainstRef (auto-detected if empty)
	DirectOnly bool   // If true, skip merge-tree rebasing for NetDiff and compute raw git diff old..head
}

// CompareSummary aggregates commit and line statistics for a comparison.
type CompareSummary struct {
	Unchanged   int `json:"unchanged"`
	MessageOnly int `json:"messageOnly"`
	Reworked    int `json:"reworked"`
	New         int `json:"new"`
	Dropped     int `json:"dropped"`
	NetFiles    int `json:"netFiles"`
	NetAdded    int `json:"netAdded"`
	NetDeleted  int `json:"netDeleted"`
}

// CompareEntry represents one commit-level comparison item in per-commit interdiff view.
type CompareEntry struct {
	Status        string `json:"status"` // unchanged, message_only, reworked, new, dropped
	OldIndex      int    `json:"oldIndex,omitempty"`
	NewIndex      int    `json:"newIndex,omitempty"`
	OldSHA        string `json:"oldSha,omitempty"`
	OldShortSHA   string `json:"oldShortSha,omitempty"`
	OldSubject    string `json:"oldSubject,omitempty"`
	InterdiffMode string `json:"interdiffMode,omitempty"` // direct, merge_tree, full_commit, conflict_fallback, dropped_diff, message_only, none
	InterdiffNote string `json:"interdiffNote,omitempty"`
	MessageDiff   string `json:"messageDiff,omitempty"`
	Decidable     bool   `json:"decidable"`
	CommitKey     string `json:"commitKey,omitempty"`
	Decision      string `json:"decision,omitempty"` // undecided, yes, no
	Commit        Commit `json:"commit"`
}

// CompareResult holds the cumulative net diff, per-commit interdiffs, and raw range-diff against AgainstRef.
type CompareResult struct {
	RepoName         string         `json:"repoName"`
	AgainstRef       string         `json:"againstRef"`
	AgainstSHA       string         `json:"againstSha"`
	AgainstShortSHA  string         `json:"againstShortSha"`
	AgainstSubject   string         `json:"againstSubject"`
	HeadSHA          string         `json:"headSha"`
	HeadShortSHA     string         `json:"headShortSha"`
	OldBaseSHA       string         `json:"oldBaseSha"`
	NewBaseSHA       string         `json:"newBaseSha"`
	Relation         string         `json:"relation"` // identical, ancestor, descendant, same_base_rework, rebased_rework
	BaseMovedCommits int            `json:"baseMovedCommits"`
	NetDiffMethod    string         `json:"netDiffMethod"` // identical, direct, merge_tree, conflict_fallback
	NetDiffNote      string         `json:"netDiffNote,omitempty"`
	ConflictFiles    []string       `json:"conflictFiles,omitempty"`
	NetDiff          Commit         `json:"netDiff"`
	Entries          []CompareEntry `json:"entries"`
	RangeDiffText    string         `json:"rangeDiffText,omitempty"`
	Summary          CompareSummary `json:"summary"`
}

// ValidateRefName rejects empty refs, leading dashes (git option injection), whitespace, and NUL bytes.
func ValidateRefName(ref string) error {
	trimmed := strings.TrimSpace(ref)
	if trimmed == "" {
		return errors.New("empty git ref")
	}
	if strings.HasPrefix(trimmed, "-") {
		return fmt.Errorf("invalid git ref %q: cannot start with '-'", ref)
	}
	if strings.ContainsAny(trimmed, " \t\r\n\x00") {
		return fmt.Errorf("invalid git ref %q: contains whitespace or control characters", ref)
	}
	return nil
}

// CompareAgainst computes both the net diff and per-commit interdiff between AgainstRef and HeadRef.
func CompareAgainst(ctx context.Context, req CompareRequest) (*CompareResult, error) {
	if err := ValidateRefName(req.HeadRef); err != nil {
		return nil, fmt.Errorf("head ref: %w", err)
	}
	if err := ValidateRefName(req.AgainstRef); err != nil {
		return nil, fmt.Errorf("against ref: %w", err)
	}
	if req.BaseRef != "" {
		if err := ValidateRefName(req.BaseRef); err != nil {
			return nil, fmt.Errorf("base ref: %w", err)
		}
	}
	if req.OldBaseRef != "" {
		if err := ValidateRefName(req.OldBaseRef); err != nil {
			return nil, fmt.Errorf("old base ref: %w", err)
		}
	}

	headSHA, err := resolveCommitSHA(ctx, req.RepoDir, req.HeadRef)
	if err != nil {
		return nil, fmt.Errorf("resolve head %q: %w", req.HeadRef, err)
	}
	againstSHA, err := resolveCommitSHA(ctx, req.RepoDir, req.AgainstRef)
	if err != nil {
		return nil, fmt.Errorf("resolve against %q: %w", req.AgainstRef, err)
	}

	headMeta, err := readCommitMeta(ctx, req.RepoDir, headSHA)
	if err != nil {
		return nil, fmt.Errorf("read head metadata: %w", err)
	}
	againstMeta, err := readCommitMeta(ctx, req.RepoDir, againstSHA)
	if err != nil {
		return nil, fmt.Errorf("read against metadata: %w", err)
	}

	newBaseSHA := ResolveBranchBase(ctx, req.RepoDir, req.BaseRef, req.HeadRef, headSHA)

	res := &CompareResult{
		RepoName:        req.RepoName,
		AgainstRef:      strings.TrimSpace(req.AgainstRef),
		AgainstSHA:      againstSHA,
		AgainstShortSHA: againstMeta.ShortSHA,
		AgainstSubject:  againstMeta.Subject,
		HeadSHA:         headSHA,
		HeadShortSHA:    headMeta.ShortSHA,
		NewBaseSHA:      newBaseSHA,
		Entries:         []CompareEntry{},
	}

	switch {
	case againstSHA == headSHA:
		res.Relation = "identical"
		res.OldBaseSHA = newBaseSHA
		res.NetDiffMethod = "identical"
		res.NetDiffNote = fmt.Sprintf("Current head %s is identical to %s.", headMeta.ShortSHA, req.AgainstRef)
		if newBaseSHA != "" && newBaseSHA != headSHA {
			shas, _ := listCommitsReverse(ctx, req.RepoDir, newBaseSHA, headSHA)
			for i, sha := range shas {
				m, err := readCommitMeta(ctx, req.RepoDir, sha)
				if err != nil {
					continue
				}
				res.Entries = append(res.Entries, CompareEntry{
					Status:        "unchanged",
					OldIndex:      i + 1,
					NewIndex:      i + 1,
					OldSHA:        sha,
					OldShortSHA:   m.ShortSHA,
					OldSubject:    m.Subject,
					InterdiffMode: "none",
					InterdiffNote: "Identical commit.",
					Decidable:     true,
					Commit:        stubCommit(m, "Identical commit (no changes vs target)."),
				})
			}
		}
		res.Summary = computeCompareSummary(res.Entries, nil)
		res.NetDiff = buildNetDiffCommit(res, headMeta, againstMeta, nil)
		return res, nil

	case isAncestor(ctx, req.RepoDir, againstSHA, headSHA):
		res.Relation = "ancestor"
		res.OldBaseSHA = newBaseSHA
		if newBaseSHA == "" || !isAncestor(ctx, req.RepoDir, newBaseSHA, againstSHA) {
			res.OldBaseSHA = againstSHA
		}
		res.NetDiffMethod = "direct"
		res.NetDiffNote = fmt.Sprintf("Direct diff of commits added after %s (%s).", req.AgainstRef, againstMeta.ShortSHA)

		netFiles, err := diffTreesHighlighted(ctx, req.RepoDir, againstSHA, headSHA)
		if err != nil {
			return nil, fmt.Errorf("compute net diff: %w", err)
		}

		var oldCount int
		if newBaseSHA != "" && newBaseSHA != againstSHA && isAncestor(ctx, req.RepoDir, newBaseSHA, againstSHA) {
			if prevSHAs, err := listCommitsReverse(ctx, req.RepoDir, newBaseSHA, againstSHA); err == nil {
				oldCount = len(prevSHAs)
				for i, sha := range prevSHAs {
					m, err := readCommitMeta(ctx, req.RepoDir, sha)
					if err != nil {
						continue
					}
					res.Entries = append(res.Entries, CompareEntry{
						Status:        "unchanged",
						OldIndex:      i + 1,
						NewIndex:      i + 1,
						OldSHA:        sha,
						OldShortSHA:   m.ShortSHA,
						OldSubject:    m.Subject,
						InterdiffMode: "none",
						InterdiffNote: "Present in target commit (unchanged).",
						Decidable:     true,
						Commit:        stubCommit(m, "Unchanged commit already included in target "+againstMeta.ShortSHA+"."),
					})
				}
			}
		}

		newSHAs, err := listCommitsReverse(ctx, req.RepoDir, againstSHA, headSHA)
		if err != nil {
			return nil, fmt.Errorf("list new commits: %w", err)
		}
		if len(newSHAs) <= maxRangeDiffCommits {
			for i, sha := range newSHAs {
				c, err := extractCommit(ctx, req.RepoDir, sha)
				if err != nil {
					return nil, fmt.Errorf("extract new commit %s: %w", sha, err)
				}
				c.Files = nonNilFiles(c.Files)
				decidable := true
				if newBaseSHA != "" && isAncestor(ctx, req.RepoDir, sha, newBaseSHA) {
					decidable = false
				}
				res.Entries = append(res.Entries, CompareEntry{
					Status:        "new",
					NewIndex:      oldCount + i + 1,
					InterdiffMode: "full_commit",
					InterdiffNote: "Added after " + againstMeta.ShortSHA,
					Decidable:     decidable,
					Commit:        c,
				})
			}
		} else {
			res.NetDiffNote += fmt.Sprintf(" (%d commits added; per-commit view capped at %d)", len(newSHAs), maxRangeDiffCommits)
		}

		if newBaseSHA != "" && isAncestor(ctx, req.RepoDir, newBaseSHA, againstSHA) && oldCount+len(newSHAs) <= maxRangeDiffCommits {
			res.RangeDiffText = runRangeDiffText(ctx, req.RepoDir, newBaseSHA+".."+againstSHA, newBaseSHA+".."+headSHA)
		}

		res.Summary = computeCompareSummary(res.Entries, netFiles)
		res.NetDiff = buildNetDiffCommit(res, headMeta, againstMeta, netFiles)
		return res, nil

	case isAncestor(ctx, req.RepoDir, headSHA, againstSHA):
		res.Relation = "descendant"
		res.OldBaseSHA = newBaseSHA
		if newBaseSHA == "" || !isAncestor(ctx, req.RepoDir, newBaseSHA, headSHA) {
			res.OldBaseSHA = headSHA
		}
		res.NetDiffMethod = "direct"
		res.NetDiffNote = fmt.Sprintf("Current head %s is behind %s (%s); showing reverted/dropped changes.", headMeta.ShortSHA, req.AgainstRef, againstMeta.ShortSHA)

		netFiles, err := diffTreesHighlighted(ctx, req.RepoDir, againstSHA, headSHA)
		if err != nil {
			return nil, fmt.Errorf("compute descendant diff: %w", err)
		}

		var keptCount int
		if newBaseSHA != "" && newBaseSHA != headSHA && isAncestor(ctx, req.RepoDir, newBaseSHA, headSHA) {
			if keptSHAs, err := listCommitsReverse(ctx, req.RepoDir, newBaseSHA, headSHA); err == nil {
				keptCount = len(keptSHAs)
				for i, sha := range keptSHAs {
					m, err := readCommitMeta(ctx, req.RepoDir, sha)
					if err != nil {
						continue
					}
					res.Entries = append(res.Entries, CompareEntry{
						Status:        "unchanged",
						OldIndex:      i + 1,
						NewIndex:      i + 1,
						OldSHA:        sha,
						OldShortSHA:   m.ShortSHA,
						OldSubject:    m.Subject,
						InterdiffMode: "none",
						InterdiffNote: "Kept unchanged.",
						Decidable:     true,
						Commit:        stubCommit(m, "Unchanged commit still present on branch."),
					})
				}
			}
		}

		droppedSHAs, err := listCommitsReverse(ctx, req.RepoDir, headSHA, againstSHA)
		if err == nil && len(droppedSHAs) <= maxRangeDiffCommits {
			for i, sha := range droppedSHAs {
				c, err := extractCommit(ctx, req.RepoDir, sha)
				if err != nil {
					continue
				}
				c.Files = nonNilFiles(c.Files)
				markAllLinesNonAnswerable(c.Files)
				res.Entries = append(res.Entries, CompareEntry{
					Status:        "dropped",
					OldIndex:      keptCount + i + 1,
					OldSHA:        sha,
					OldShortSHA:   c.ShortSHA,
					OldSubject:    c.Subject,
					InterdiffMode: "dropped_diff",
					InterdiffNote: "Present in " + againstMeta.ShortSHA + " but dropped from current branch.",
					Decidable:     false,
					Commit:        c,
				})
			}
		}

		res.Summary = computeCompareSummary(res.Entries, netFiles)
		res.NetDiff = buildNetDiffCommit(res, headMeta, againstMeta, netFiles)
		return res, nil

	default:
		// Diverged histories: classic amend / interactive rebase / force-push rework.
		oldBaseSHA := resolveOldBase(ctx, req.RepoDir, req.BaseRef, req.OldBaseRef, newBaseSHA, againstSHA, headSHA)
		res.OldBaseSHA = oldBaseSHA

		if oldBaseSHA == "" || newBaseSHA == "" {
			res.Relation = "unrelated"
			res.NetDiffMethod = "direct"
			res.NetDiffNote = fmt.Sprintf("Direct diff against %s (%s) (no common base detected).", req.AgainstRef, againstMeta.ShortSHA)

			netFiles, err := diffTreesHighlighted(ctx, req.RepoDir, againstSHA, headSHA)
			if err != nil {
				return nil, fmt.Errorf("compute unrelated diff: %w", err)
			}
			res.Summary = computeCompareSummary(res.Entries, netFiles)
			res.NetDiff = buildNetDiffCommit(res, headMeta, againstMeta, netFiles)
			return res, nil
		}

		if oldBaseSHA == newBaseSHA {
			res.Relation = "same_base_rework"
			res.NetDiffMethod = "direct"
			res.NetDiffNote = fmt.Sprintf("Direct interdiff against %s (%s) on the same base.", req.AgainstRef, againstMeta.ShortSHA)

			netFiles, err := diffTreesHighlighted(ctx, req.RepoDir, againstSHA, headSHA)
			if err != nil {
				return nil, fmt.Errorf("compute same-base interdiff: %w", err)
			}
			res.Entries, res.RangeDiffText = computeRangeDiffEntries(ctx, req.RepoDir, oldBaseSHA, againstSHA, newBaseSHA, headSHA)
			res.Summary = computeCompareSummary(res.Entries, netFiles)
			res.NetDiff = buildNetDiffCommit(res, headMeta, againstMeta, netFiles)
			return res, nil
		}

		// Rebased onto a moved base!
		res.Relation = "rebased_rework"
		res.BaseMovedCommits = countCommitsBetween(ctx, req.RepoDir, oldBaseSHA, newBaseSHA)
		if res.BaseMovedCommits == 0 {
			res.BaseMovedCommits = countCommitsBetween(ctx, req.RepoDir, newBaseSHA, oldBaseSHA)
		}

		var netFiles []File
		if req.DirectOnly {
			var err error
			netFiles, err = diffTreesHighlighted(ctx, req.RepoDir, againstSHA, headSHA)
			if err != nil {
				return nil, fmt.Errorf("compute direct diff: %w", err)
			}
			res.NetDiffMethod = "direct"
			res.NetDiffNote = fmt.Sprintf("Direct two-dot diff against %s (%s); includes %d upstream base commit(s).", req.AgainstRef, againstMeta.ShortSHA, res.BaseMovedCommits)
		} else {
			mergedTree, conflicts, err := runMergeTree(ctx, req.RepoDir, oldBaseSHA, newBaseSHA, againstSHA)
			if err == nil && mergedTree != "" {
				netFiles, err = diffTreesHighlighted(ctx, req.RepoDir, mergedTree, headSHA)
				if err != nil {
					return nil, fmt.Errorf("diff merge-tree result: %w", err)
				}
				res.NetDiffMethod = "merge_tree"
				res.NetDiffNote = fmt.Sprintf("Rebased %s onto new base %s (%d upstream commit(s) stripped via git merge-tree).", againstMeta.ShortSHA, shortSHA(newBaseSHA), res.BaseMovedCommits)
			} else {
				// Merge-tree conflicted with upstream changes; fall back cleanly to direct diff.
				netFiles, err = diffTreesHighlighted(ctx, req.RepoDir, againstSHA, headSHA)
				if err != nil {
					return nil, fmt.Errorf("compute fallback direct diff: %w", err)
				}
				res.NetDiffMethod = "conflict_fallback"
				res.ConflictFiles = conflicts
				if len(conflicts) > 0 {
					res.NetDiffNote = fmt.Sprintf("Base moved (%d commits) and merge-tree conflicted in %s; showing direct diff. See Per-Commit or Range-Diff for isolated changes.", res.BaseMovedCommits, strings.Join(conflicts, ", "))
				} else {
					res.NetDiffNote = fmt.Sprintf("Base moved (%d commits) and merge-tree could not cleanly replay %s; showing direct diff.", res.BaseMovedCommits, againstMeta.ShortSHA)
				}
			}
		}

		res.Entries, res.RangeDiffText = computeRangeDiffEntries(ctx, req.RepoDir, oldBaseSHA, againstSHA, newBaseSHA, headSHA)
		res.Summary = computeCompareSummary(res.Entries, netFiles)
		res.NetDiff = buildNetDiffCommit(res, headMeta, againstMeta, netFiles)
		return res, nil
	}
}

type commitMeta struct {
	SHA        string
	ShortSHA   string
	Author     string
	AuthoredAt string
	Subject    string
	Body       string
	FullMsg    string
}

func resolveCommitSHA(ctx context.Context, repoDir, ref string) (string, error) {
	out, err := runGit(ctx, repoDir, "rev-parse", "--verify", strings.TrimSpace(ref)+"^{commit}")
	if err != nil {
		return "", err
	}
	sha := strings.TrimSpace(string(out))
	if !isHexSHA(sha) {
		return "", fmt.Errorf("unexpected commit hash %q", sha)
	}
	return sha, nil
}

func isHexSHA(s string) bool {
	if len(s) < 40 || len(s) > 64 {
		return false
	}
	for i := 0; i < len(s); i++ {
		c := s[i]
		if !((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f')) {
			return false
		}
	}
	return true
}

func shortSHA(sha string) string {
	if len(sha) > 10 {
		return sha[:10]
	}
	return sha
}

func readCommitMeta(ctx context.Context, repoDir, sha string) (commitMeta, error) {
	out, err := runGit(ctx, repoDir, "show", "-s", "--format=%H%x00%h%x00%an%x00%aI%x00%s%x00%b%x00%B", sha)
	if err != nil {
		return commitMeta{}, err
	}
	parts := strings.SplitN(string(out), "\x00", 7)
	if len(parts) != 7 {
		return commitMeta{}, fmt.Errorf("unexpected commit metadata for %s", sha)
	}
	return commitMeta{
		SHA:        parts[0],
		ShortSHA:   parts[1],
		Author:     parts[2],
		AuthoredAt: parts[3],
		Subject:    strings.TrimRight(parts[4], "\r\n"),
		Body:       strings.TrimSpace(parts[5]),
		FullMsg:    strings.TrimRight(parts[6], "\r\n"),
	}, nil
}

func isAncestor(ctx context.Context, repoDir, ancestorSHA, descendantSHA string) bool {
	_, err := runGit(ctx, repoDir, "merge-base", "--is-ancestor", ancestorSHA, descendantSHA)
	return err == nil
}

func mergeBase(ctx context.Context, repoDir, a, b string) string {
	out, err := runGit(ctx, repoDir, "merge-base", a, b)
	if err != nil {
		return ""
	}
	sha := strings.TrimSpace(string(out))
	if !isHexSHA(sha) {
		return ""
	}
	return sha
}

func listCommitsReverse(ctx context.Context, repoDir, fromSHA, toSHA string) ([]string, error) {
	out, err := runGit(ctx, repoDir, "rev-list", "--reverse", fromSHA+".."+toSHA)
	if err != nil {
		return nil, err
	}
	return strings.Fields(string(out)), nil
}

func countCommitsBetween(ctx context.Context, repoDir, fromSHA, toSHA string) int {
	out, err := runGit(ctx, repoDir, "rev-list", "--count", fromSHA+".."+toSHA)
	if err != nil {
		return 0
	}
	n, _ := strconv.Atoi(strings.TrimSpace(string(out)))
	return n
}

// ResolveBranchBase resolves the current branch's true fork point. If baseRef is a raw SHA
// recorded before a rebase onto a newer upstream commit (e.g. origin/main advanced from M1 to M2
// and the branch rebased onto M2), this advances to M2 so upstream commits are never misattributed
// to the branch.
func ResolveBranchBase(ctx context.Context, repoDir, baseRef, headRef, headSHA string) string {
	var resolved string
	if baseRef != "" {
		if mb := mergeBase(ctx, repoDir, baseRef, headSHA); mb != "" {
			resolved = mb
		} else if sha, err := resolveCommitSHA(ctx, repoDir, baseRef); err == nil {
			resolved = sha
		}
	}

	upstreamCandidates := []string{"origin/HEAD", "origin/main", "origin/master", "upstream/main", "upstream/master", "main", "master"}
	if resolved != "" {
		// If baseRef was stored as a raw SHA (as `revue send` auto-detection does), check if the branch
		// has since been rebased onto a strictly newer upstream commit that descends from resolved.
		if isHexSHA(strings.TrimSpace(baseRef)) {
			best := resolved
			for _, cand := range upstreamCandidates {
				if cand == headRef {
					continue
				}
				mb := mergeBase(ctx, repoDir, cand, headSHA)
				if mb != "" && mb != best && mb != headSHA && isAncestor(ctx, repoDir, best, mb) {
					best = mb
				}
			}
			return best
		}
		return resolved
	}

	for _, cand := range upstreamCandidates {
		if cand == headRef {
			continue
		}
		if mb := mergeBase(ctx, repoDir, cand, headSHA); mb != "" && mb != headSHA {
			return mb
		}
	}
	return ""
}

func resolveOldBase(ctx context.Context, repoDir, baseRef, explicitOldBase, newBaseSHA, againstSHA, headSHA string) string {
	if explicitOldBase != "" {
		if sha, err := resolveCommitSHA(ctx, repoDir, explicitOldBase); err == nil && isAncestor(ctx, repoDir, sha, againstSHA) {
			return sha
		}
	}
	// If newBaseSHA is already an ancestor of againstSHA, check whether againstSHA was built on a newer upstream commit first.
	if newBaseSHA != "" && isAncestor(ctx, repoDir, newBaseSHA, againstSHA) {
		candidates := make([]string, 0, 8)
		if baseRef != "" {
			candidates = append(candidates, baseRef)
		}
		candidates = append(candidates, "origin/HEAD", "origin/main", "origin/master", "upstream/main", "upstream/master", "main", "master")
		for _, cand := range candidates {
			if mb := mergeBase(ctx, repoDir, cand, againstSHA); mb != "" && mb != newBaseSHA && isAncestor(ctx, repoDir, newBaseSHA, mb) {
				return mb
			}
		}
		return newBaseSHA
	}
	// Typical rebase onto newer upstream: merge-base(newBaseSHA, againstSHA) recovers the old fork point!
	if newBaseSHA != "" {
		if mb := mergeBase(ctx, repoDir, newBaseSHA, againstSHA); mb != "" {
			return mb
		}
	}
	// Fallback to common ancestor of againstSHA and headSHA.
	return mergeBase(ctx, repoDir, againstSHA, headSHA)
}

// runMergeTree executes `git merge-tree --write-tree --merge-base=<base> <branch1> <branch2>`
// without modifying the working tree or index. Returns (treeOID, nil, nil) on clean merge,
// or ("", conflictFiles, err) on conflict.
func runMergeTree(ctx context.Context, repoDir, baseObj, branch1, branch2 string) (string, []string, error) {
	args := []string{
		"-C", repoDir,
		"-c", "core.quotepath=false",
		"merge-tree", "--write-tree",
		"--merge-base=" + baseObj,
		branch1, branch2,
	}
	cmd := exec.CommandContext(ctx, "git", args...)
	cmd.Env = cleanGitEnv()
	var stdout, stderr bytes.Buffer
	cmd.Stdout = &stdout
	cmd.Stderr = &stderr
	err := cmd.Run()
	lines := strings.Split(strings.TrimSpace(stdout.String()), "\n")
	if err == nil && len(lines) > 0 {
		treeOID := strings.TrimSpace(lines[0])
		if isHexSHA(treeOID) {
			return treeOID, nil, nil
		}
		return "", nil, fmt.Errorf("unexpected merge-tree output: %q", treeOID)
	}
	conflicts := parseMergeTreeConflicts(lines)
	return "", conflicts, fmt.Errorf("merge-tree conflict: %w (%s)", err, strings.TrimSpace(stderr.String()))
}

func parseMergeTreeConflicts(lines []string) []string {
	seen := make(map[string]bool)
	var out []string
	for i, line := range lines {
		if i == 0 && isHexSHA(strings.TrimSpace(line)) {
			continue
		}
		// Stage lines look like: "100644 <oid> <stage>\t<path>"
		if tab := strings.IndexByte(line, '\t'); tab > 0 {
			p := strings.TrimSpace(line[tab+1:])
			if p != "" && !seen[p] {
				seen[p] = true
				out = append(out, p)
			}
		}
	}
	return out
}

func diffTreesHighlighted(ctx context.Context, repoDir, oldObj, newObj string) ([]File, error) {
	patchOut, err := runGit(ctx, repoDir,
		"diff", "--no-ext-diff", "--no-textconv",
		"--histogram", "-U3", "-M",
		"--src-prefix=a/", "--dst-prefix=b/",
		oldObj, newObj,
	)
	if err != nil {
		return nil, err
	}
	files, err := ParseUnifiedDiff(patchOut)
	if err != nil {
		return nil, err
	}
	if files == nil {
		files = []File{}
	}
	for i := range files {
		HighlightFile(&files[i])
	}
	// Deleted lines in an interdiff/comparison belong to the old target or a synthetic merge-tree,
	// not to the new commit served by LSP, so keep them text-only (precision rule).
	markDeletedLinesNonAnswerable(files)
	return files, nil
}

func markDeletedLinesNonAnswerable(files []File) {
	for fi := range files {
		for hi := range files[fi].Hunks {
			for li := range files[fi].Hunks[hi].Lines {
				ln := &files[fi].Hunks[hi].Lines[li]
				if ln.Kind == "del" {
					for si := range ln.Spans {
						ln.Spans[si].Answerable = false
					}
				}
			}
		}
	}
}

func markAllLinesNonAnswerable(files []File) {
	for fi := range files {
		for hi := range files[fi].Hunks {
			for li := range files[fi].Hunks[hi].Lines {
				ln := &files[fi].Hunks[hi].Lines[li]
				for si := range ln.Spans {
					ln.Spans[si].Answerable = false
				}
			}
		}
	}
}

var rangeDiffPairRe = regexp.MustCompile(`^\s*(\d+|-):\s+([0-9a-f]+|-+)\s+([=!<>])\s+(\d+|-):\s+([0-9a-f]+|-+)(?:\s+(.*))?$`)

type rangeDiffPair struct {
	oldIndex int
	oldSHA   string
	marker   string // "=", "!", "<", ">"
	newIndex int
	newSHA   string
	subject  string
}

// ParseRangeDiffSummary parses the output of `git range-diff --no-color -s --abbrev=40`.
func ParseRangeDiffSummary(raw string) []rangeDiffPair {
	var pairs []rangeDiffPair
	for _, line := range strings.Split(raw, "\n") {
		m := rangeDiffPairRe.FindStringSubmatch(line)
		if m == nil {
			continue
		}
		var p rangeDiffPair
		if m[1] != "-" {
			p.oldIndex, _ = strconv.Atoi(m[1])
		}
		if !strings.HasPrefix(m[2], "-") {
			p.oldSHA = m[2]
		}
		p.marker = m[3]
		if m[4] != "-" {
			p.newIndex, _ = strconv.Atoi(m[4])
		}
		if !strings.HasPrefix(m[5], "-") {
			p.newSHA = m[5]
		}
		p.subject = strings.TrimRight(m[6], "\r\n")
		pairs = append(pairs, p)
	}
	return pairs
}

func computeRangeDiffEntries(ctx context.Context, repoDir, oldBaseSHA, oldHeadSHA, newBaseSHA, newHeadSHA string) ([]CompareEntry, string) {
	if oldBaseSHA == "" || newBaseSHA == "" {
		return []CompareEntry{}, ""
	}
	oldCount := countCommitsBetween(ctx, repoDir, oldBaseSHA, oldHeadSHA)
	newCount := countCommitsBetween(ctx, repoDir, newBaseSHA, newHeadSHA)
	if oldCount > maxRangeDiffCommits || newCount > maxRangeDiffCommits {
		return []CompareEntry{}, fmt.Sprintf("range-diff omitted: range too large (%d old commits vs %d new commits; cap %d)", oldCount, newCount, maxRangeDiffCommits)
	}

	oldRange := oldBaseSHA + ".." + oldHeadSHA
	newRange := newBaseSHA + ".." + newHeadSHA

	summaryOut, err := runGit(ctx, repoDir, "range-diff", "--no-color", "-s", "--abbrev=40", oldRange, newRange)
	if err != nil {
		return []CompareEntry{}, ""
	}
	pairs := ParseRangeDiffSummary(string(summaryOut))
	rangeDiffText := runRangeDiffText(ctx, repoDir, oldRange, newRange)

	entries := make([]CompareEntry, 0, len(pairs))
	for _, p := range pairs {
		switch p.marker {
		case "=":
			newMeta, err := readCommitMeta(ctx, repoDir, p.newSHA)
			if err != nil {
				continue
			}
			oldMeta, _ := readCommitMeta(ctx, repoDir, p.oldSHA)
			entries = append(entries, CompareEntry{
				Status:        "unchanged",
				OldIndex:      p.oldIndex,
				NewIndex:      p.newIndex,
				OldSHA:        p.oldSHA,
				OldShortSHA:   shortSHA(p.oldSHA),
				OldSubject:    oldMeta.Subject,
				InterdiffMode: "none",
				InterdiffNote: fmt.Sprintf("Identical to %s", shortSHA(p.oldSHA)),
				Decidable:     true,
				Commit:        stubCommit(newMeta, fmt.Sprintf("Identical to previous commit %s (carried).", shortSHA(p.oldSHA))),
			})

		case "!":
			entry, err := buildReworkedEntry(ctx, repoDir, p)
			if err != nil {
				continue
			}
			entries = append(entries, entry)

		case ">":
			c, err := extractCommit(ctx, repoDir, p.newSHA)
			if err != nil {
				continue
			}
			c.Files = nonNilFiles(c.Files)
			entries = append(entries, CompareEntry{
				Status:        "new",
				NewIndex:      p.newIndex,
				InterdiffMode: "full_commit",
				InterdiffNote: "New commit (not present in target).",
				Decidable:     true,
				Commit:        c,
			})

		case "<":
			c, err := extractCommit(ctx, repoDir, p.oldSHA)
			if err != nil {
				continue
			}
			c.Files = nonNilFiles(c.Files)
			markAllLinesNonAnswerable(c.Files)
			entries = append(entries, CompareEntry{
				Status:        "dropped",
				OldIndex:      p.oldIndex,
				OldSHA:        p.oldSHA,
				OldShortSHA:   c.ShortSHA,
				OldSubject:    c.Subject,
				InterdiffMode: "dropped_diff",
				InterdiffNote: "Commit existed in target but was dropped from current branch.",
				Decidable:     false,
				Commit:        c,
			})
		}
	}
	return entries, rangeDiffText
}

func buildReworkedEntry(ctx context.Context, repoDir string, p rangeDiffPair) (CompareEntry, error) {
	oldMeta, err := readCommitMeta(ctx, repoDir, p.oldSHA)
	if err != nil {
		return CompareEntry{}, err
	}
	newMeta, err := readCommitMeta(ctx, repoDir, p.newSHA)
	if err != nil {
		return CompareEntry{}, err
	}

	msgDiff := diffCommitMessages(oldMeta.FullMsg, newMeta.FullMsg)

	oldParents := commitParents(ctx, repoDir, p.oldSHA)
	newParents := commitParents(ctx, repoDir, p.newSHA)

	var files []File
	var mode, note string

	switch {
	case len(oldParents) > 1 || len(newParents) > 1:
		c, err := extractCommit(ctx, repoDir, p.newSHA)
		if err != nil {
			return CompareEntry{}, err
		}
		files = c.Files
		mode = "full_commit"
		note = "Merge commit — showing full commit diff."

	default:
		oldParent := gitEmptyTreeSHA1
		if len(oldParents) == 1 {
			oldParent = oldParents[0]
		}
		newParent := gitEmptyTreeSHA1
		if len(newParents) == 1 {
			newParent = newParents[0]
		}

		if oldParent == newParent {
			files, err = diffTreesHighlighted(ctx, repoDir, p.oldSHA, p.newSHA)
			if err != nil {
				return CompareEntry{}, err
			}
			mode = "direct"
			note = fmt.Sprintf("Direct interdiff vs %s (same parent).", oldMeta.ShortSHA)
		} else {
			mergedTree, conflicts, mtErr := runMergeTree(ctx, repoDir, oldParent, newParent, p.oldSHA)
			if mtErr == nil && mergedTree != "" {
				files, err = diffTreesHighlighted(ctx, repoDir, mergedTree, p.newSHA)
				if err != nil {
					return CompareEntry{}, err
				}
				mode = "merge_tree"
				note = fmt.Sprintf("Interdiff vs %s rebased onto %s via git merge-tree.", oldMeta.ShortSHA, shortSHA(newParent))
			} else {
				c, err := extractCommit(ctx, repoDir, p.newSHA)
				if err != nil {
					return CompareEntry{}, err
				}
				files = c.Files
				mode = "conflict_fallback"
				if len(conflicts) > 0 {
					note = fmt.Sprintf("Interdiff vs %s conflicted in %s; showing full commit diff.", oldMeta.ShortSHA, strings.Join(conflicts, ", "))
				} else {
					note = fmt.Sprintf("Interdiff vs %s could not replay cleanly on new parent; showing full commit diff.", oldMeta.ShortSHA)
				}
			}
		}
	}

	status := "reworked"
	if len(files) == 0 {
		if msgDiff != "" {
			status = "message_only"
			mode = "message_only"
			note = fmt.Sprintf("Code diff identical to %s; only commit message changed.", oldMeta.ShortSHA)
		} else {
			status = "unchanged"
			mode = "none"
			note = fmt.Sprintf("Identical patch to %s (context shifted).", oldMeta.ShortSHA)
		}
	}

	var bodyLines []string
	bodyLines = append(bodyLines, fmt.Sprintf("[INTERDIFF vs %s] %s", oldMeta.ShortSHA, note))
	if msgDiff != "" {
		bodyLines = append(bodyLines, "", "Commit message changes:", msgDiff)
	} else if newMeta.Body != "" {
		bodyLines = append(bodyLines, "", newMeta.Body)
	}

	return CompareEntry{
		Status:        status,
		OldIndex:      p.oldIndex,
		NewIndex:      p.newIndex,
		OldSHA:        p.oldSHA,
		OldShortSHA:   oldMeta.ShortSHA,
		OldSubject:    oldMeta.Subject,
		InterdiffMode: mode,
		InterdiffNote: note,
		MessageDiff:   msgDiff,
		Decidable:     true,
		Commit: Commit{
			SHA:        newMeta.SHA,
			ShortSHA:   newMeta.ShortSHA,
			Subject:    newMeta.Subject,
			Body:       strings.Join(bodyLines, "\n"),
			Author:     newMeta.Author,
			AuthoredAt: newMeta.AuthoredAt,
			Files:      nonNilFiles(files),
		},
	}, nil
}

func commitParents(ctx context.Context, repoDir, sha string) []string {
	out, err := runGit(ctx, repoDir, "rev-list", "--parents", "-n", "1", sha)
	if err != nil {
		return nil
	}
	fields := strings.Fields(strings.TrimSpace(string(out)))
	if len(fields) <= 1 {
		return nil
	}
	return fields[1:]
}

func runRangeDiffText(ctx context.Context, repoDir, oldRange, newRange string) string {
	out, err := runGit(ctx, repoDir, "range-diff", "--no-color", oldRange, newRange)
	if err != nil {
		return ""
	}
	if len(out) > maxRangeDiffTextBytes {
		return string(out[:maxRangeDiffTextBytes]) + "\n... (range-diff truncated)\n"
	}
	return strings.TrimRight(string(out), "\n")
}

func diffCommitMessages(oldMsg, newMsg string) string {
	if strings.TrimSpace(oldMsg) == strings.TrimSpace(newMsg) {
		return ""
	}
	oldLines := strings.Split(strings.TrimRight(oldMsg, "\n"), "\n")
	newLines := strings.Split(strings.TrimRight(newMsg, "\n"), "\n")

	prefix := 0
	for prefix < len(oldLines) && prefix < len(newLines) && oldLines[prefix] == newLines[prefix] {
		prefix++
	}
	oldEnd := len(oldLines)
	newEnd := len(newLines)
	for oldEnd > prefix && newEnd > prefix && oldLines[oldEnd-1] == newLines[newEnd-1] {
		oldEnd--
		newEnd--
	}

	var b strings.Builder
	for i := 0; i < prefix; i++ {
		b.WriteString("  ")
		b.WriteString(oldLines[i])
		b.WriteByte('\n')
	}
	for i := prefix; i < oldEnd; i++ {
		b.WriteString("- ")
		b.WriteString(oldLines[i])
		b.WriteByte('\n')
	}
	for i := prefix; i < newEnd; i++ {
		b.WriteString("+ ")
		b.WriteString(newLines[i])
		b.WriteByte('\n')
	}
	for i := oldEnd; i < len(oldLines); i++ {
		b.WriteString("  ")
		b.WriteString(oldLines[i])
		b.WriteByte('\n')
	}
	return strings.TrimRight(b.String(), "\n")
}

func nonNilFiles(files []File) []File {
	if files == nil {
		return []File{}
	}
	return files
}

func stubCommit(m commitMeta, note string) Commit {
	body := note
	if m.Body != "" {
		body = note + "\n\n" + m.Body
	}
	return Commit{
		SHA:        m.SHA,
		ShortSHA:   m.ShortSHA,
		Subject:    m.Subject,
		Body:       body,
		Author:     m.Author,
		AuthoredAt: m.AuthoredAt,
		Files:      []File{},
	}
}

func formatTargetDisplay(againstRef, againstSHA, againstShort string) string {
	trimmed := strings.TrimSpace(againstRef)
	if trimmed == "" || strings.HasPrefix(againstSHA, trimmed) {
		return againstShort
	}
	return fmt.Sprintf("%s (%s)", trimmed, againstShort)
}

func buildNetDiffCommit(res *CompareResult, headMeta, againstMeta commitMeta, files []File) Commit {
	targetLabel := formatTargetDisplay(res.AgainstRef, res.AgainstSHA, againstMeta.ShortSHA)
	var body []string
	body = append(body, fmt.Sprintf("Against: %s — %s", targetLabel, againstMeta.Subject))
	body = append(body, fmt.Sprintf("Current: %s — %s", headMeta.ShortSHA, headMeta.Subject))
	if res.NetDiffNote != "" {
		body = append(body, res.NetDiffNote)
	}
	if len(res.Entries) > 0 {
		body = append(body, fmt.Sprintf("Commits: %d reworked, %d new, %d msg-only, %d dropped, %d unchanged",
			res.Summary.Reworked, res.Summary.New, res.Summary.MessageOnly, res.Summary.Dropped, res.Summary.Unchanged))
	}
	if len(files) == 0 {
		body = append(body, "", "No code differences between target and current head.")
	}
	return Commit{
		SHA:        headMeta.SHA,
		ShortSHA:   againstMeta.ShortSHA + ".." + headMeta.ShortSHA,
		Subject:    fmt.Sprintf("Diff vs %s", targetLabel),
		Body:       strings.Join(body, "\n"),
		Author:     headMeta.Author,
		AuthoredAt: headMeta.AuthoredAt,
		Files:      nonNilFiles(files),
	}
}

func computeCompareSummary(entries []CompareEntry, netFiles []File) CompareSummary {
	var s CompareSummary
	for _, e := range entries {
		switch e.Status {
		case "unchanged":
			s.Unchanged++
		case "message_only":
			s.MessageOnly++
		case "reworked":
			s.Reworked++
		case "new":
			s.New++
		case "dropped":
			s.Dropped++
		}
	}
	s.NetFiles = len(netFiles)
	for _, f := range netFiles {
		s.NetAdded += f.Added
		s.NetDeleted += f.Deleted
	}
	return s
}
