package review

import (
	"bufio"
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"strings"

	"github.com/kcalvinalvin/revue/server/internal/diff"
)

// HeadHistoryRecord records a branch head SHA observed by revued (on register, open, or push)
// so later reworks can compare directly against previously reviewed tips.
type HeadHistoryRecord struct {
	At       string `json:"at"`
	ReviewID string `json:"reviewId"`
	Branch   string `json:"branch"`
	HeadSHA  string `json:"headSha"`
	BaseSHA  string `json:"baseSha"`
	Event    string `json:"event"` // register, open, push
}

// CompareTarget is one suggested existing commit/ref to diff the review against.
type CompareTarget struct {
	Ref       string `json:"ref"`
	SHA       string `json:"sha"`
	ShortSHA  string `json:"shortSha"`
	Label     string `json:"label"`
	Category  string `json:"category"` // configured, remote, history, reflog, branch_commit, ref
	Subject   string `json:"subject"`
	Timestamp string `json:"timestamp,omitempty"`
}

// CompareTargetsResponse is returned by GET /v1/reviews/{id}/compare-targets.
type CompareTargetsResponse struct {
	ReviewID      string          `json:"reviewId"`
	Branch        string          `json:"branch"`
	HeadSHA       string          `json:"headSha"`
	BaseSHA       string          `json:"baseSha"`
	ConfiguredRef string          `json:"configuredRef,omitempty"`
	Targets       []CompareTarget `json:"targets"`
}

// ReviewCompareResponse is returned by GET /v1/reviews/{id}/compare.
type ReviewCompareResponse struct {
	diff.CompareResult
	ReviewID string    `json:"reviewId"`
	Branch   string    `json:"branch"`
	Push     *PushInfo `json:"push,omitempty"`
}

// ListCompareTargets discovers relevant existing commits to diff review id against:
// configured compareRef, remote tracking branch (GitHub), previously viewed/pushed heads,
// branch reflog tips (pre-amend/pre-rebase), earlier commits on this branch, and other local/remote refs.
func (m *Manager) ListCompareTargets(ctx context.Context, id string) (*CompareTargetsResponse, error) {
	reg, err := m.ResolveReview(ctx, id)
	if err != nil {
		return nil, err
	}

	headSHA, err := gitOut(ctx, reg.RepoPath, "rev-parse", "--verify", reg.Branch+"^{commit}")
	if err != nil {
		return nil, fmt.Errorf("resolve head: %w", err)
	}
	baseSHA := diff.ResolveBranchBase(ctx, reg.RepoPath, reg.BaseRef, reg.Branch, headSHA)

	targets := make([]CompareTarget, 0, 24)
	seenSHA := map[string]bool{headSHA: true}

	addTarget := func(ref, sha, label, category, ts string) {
		if sha == "" || seenSHA[sha] {
			return
		}
		meta, err := gitCommitBrief(ctx, reg.RepoPath, sha)
		if err != nil {
			return
		}
		seenSHA[sha] = true
		if ts == "" {
			ts = meta.timestamp
		}
		targets = append(targets, CompareTarget{
			Ref:       ref,
			SHA:       sha,
			ShortSHA:  meta.shortSHA,
			Label:     label,
			Category:  category,
			Subject:   meta.subject,
			Timestamp: ts,
		})
	}

	// 1. Configured compareRef from `revue send --against`.
	if reg.CompareRef != "" {
		if sha, err := gitOut(ctx, reg.RepoPath, "rev-parse", "--verify", reg.CompareRef+"^{commit}"); err == nil {
			// Allow even if identical to headSHA only when explicitly configured? Skip if identical to avoid no-op noise,
			// unless we want the user to see it — better: only skip headSHA, or include with "(same as HEAD)" if explicitly configured.
			if sha == headSHA {
				if meta, err := gitCommitBrief(ctx, reg.RepoPath, sha); err == nil {
					targets = append(targets, CompareTarget{
						Ref:       reg.CompareRef,
						SHA:       sha,
						ShortSHA:  meta.shortSHA,
						Label:     reg.CompareRef + " (configured • matches HEAD)",
						Category:  "configured",
						Subject:   meta.subject,
						Timestamp: meta.timestamp,
					})
				}
			} else {
				addTarget(reg.CompareRef, sha, reg.CompareRef+" (configured)", "configured", "")
			}
		}
	}

	// 2. Remote tracking branch & matching remote branches (what is currently pushed on GitHub).
	if trackRemote, err := gitOut(ctx, reg.RepoPath, "config", "--get", "branch."+reg.Branch+".remote"); err == nil && trackRemote != "" {
		ref := trackRemote + "/" + reg.Branch
		if sha, err := gitOut(ctx, reg.RepoPath, "rev-parse", "--verify", "refs/remotes/"+ref+"^{commit}"); err == nil {
			addTarget(ref, sha, ref+" (remote)", "remote", "")
		}
	}
	if remoteRefs, err := gitOut(ctx, reg.RepoPath, "for-each-ref", "--format=%(refname:short)%09%(objectname)", "refs/remotes"); err == nil && remoteRefs != "" {
		suffix := "/" + reg.Branch
		for _, line := range strings.Split(remoteRefs, "\n") {
			parts := strings.SplitN(line, "\t", 2)
			if len(parts) != 2 {
				continue
			}
			refName, sha := strings.TrimSpace(parts[0]), strings.TrimSpace(parts[1])
			if strings.HasSuffix(refName, suffix) {
				addTarget(refName, sha, refName+" (remote)", "remote", "")
			}
		}
	}

	// 3. Previously opened / registered / pushed heads recorded by revued.
	m.mu.Lock()
	history, _ := m.loadHeadHistoryLocked(reg.RepoPath)
	m.mu.Unlock()
	for i := len(history) - 1; i >= 0; i-- {
		h := history[i]
		if h.ReviewID != id && h.Branch != reg.Branch {
			continue
		}
		if h.HeadSHA == "" || seenSHA[h.HeadSHA] {
			continue
		}
		if _, err := gitOut(ctx, reg.RepoPath, "cat-file", "-e", h.HeadSHA+"^{commit}"); err != nil {
			continue
		}
		label := "Previous " + h.Event + " head"
		switch h.Event {
		case "push":
			label = "Last pushed head"
		case "open":
			label = "Previously reviewed head"
		case "register":
			label = "Previously sent head"
		}
		addTarget(h.HeadSHA, h.HeadSHA, label, "history", h.At)
	}

	// 4. Branch reflog entries (captures pre-amend / pre-rebase / pre-reset commits automatically!).
	reflogTarget := "refs/heads/" + reg.Branch
	if reg.Branch == "HEAD" {
		reflogTarget = "HEAD"
	}
	if reflogOut, err := gitOut(ctx, reg.RepoPath, "reflog", "-n", "20", "--format=%H%x00%gd%x00%gs%x00%cI", reflogTarget); err == nil && reflogOut != "" {
		for _, line := range strings.Split(reflogOut, "\n") {
			parts := strings.SplitN(line, "\x00", 4)
			if len(parts) != 4 {
				continue
			}
			sha, selector, action, ts := parts[0], parts[1], parts[2], parts[3]
			action = truncateRunes(action, 48)
			label := selector
			if action != "" {
				label = selector + " • " + action
			}
			addTarget(sha, sha, label, "reflog", ts)
		}
	}

	// 5. Earlier commits currently on this branch (for stacked review-fixup commits).
	if baseSHA != "" && baseSHA != headSHA {
		if revOut, err := gitOut(ctx, reg.RepoPath, "rev-list", "-n", "21", baseSHA+".."+headSHA); err == nil && revOut != "" {
			shas := strings.Fields(revOut)
			total := len(shas)
			if cntOut, err := gitOut(ctx, reg.RepoPath, "rev-list", "--count", baseSHA+".."+headSHA); err == nil {
				if n, err := strconv.Atoi(strings.TrimSpace(cntOut)); err == nil && n > 0 {
					total = n
				}
			}
			// shas[0] is headSHA (already in seenSHA); list older commits newest-first.
			for i, sha := range shas {
				if sha == headSHA {
					continue
				}
				commitNum := total - i
				label := fmt.Sprintf("Commit %d of %d on %s", commitNum, total, reg.Branch)
				addTarget(sha, sha, label, "branch_commit", "")
			}
		}
	}

	// 6. Other recent local branches and tags (e.g., backup branches like pr-v1, tags, main).
	if refsOut, err := gitOut(ctx, reg.RepoPath, "for-each-ref", "--sort=-committerdate", "--count=20",
		"--format=%(refname:short)%09%(objectname:short)%09%(objecttype)%09%(committerdate:iso-strict)",
		"refs/heads", "refs/tags"); err == nil && refsOut != "" {
		for _, line := range strings.Split(refsOut, "\n") {
			parts := strings.SplitN(line, "\t", 4)
			if len(parts) < 3 {
				continue
			}
			refName := strings.TrimSpace(parts[0])
			if refName == "" || refName == reg.Branch {
				continue
			}
			sha, err := gitOut(ctx, reg.RepoPath, "rev-parse", "--verify", refName+"^{commit}")
			if err != nil {
				continue
			}
			ts := ""
			if len(parts) >= 4 {
				ts = strings.TrimSpace(parts[3])
			}
			addTarget(refName, sha, refName, "ref", ts)
		}
	}

	return &CompareTargetsResponse{
		ReviewID:      reg.ID,
		Branch:        reg.Branch,
		HeadSHA:       headSHA,
		BaseSHA:       baseSHA,
		ConfiguredRef: reg.CompareRef,
		Targets:       targets,
	}, nil
}

// CompareReview diffs the review's current branch against an existing commit/ref, returning
// both the cumulative net diff (rebased via git merge-tree when upstream moved) and per-commit
// range-diff interdiffs enriched with existing review decisions.
func (m *Manager) CompareReview(ctx context.Context, id, againstRef string, directOnly bool) (*ReviewCompareResponse, error) {
	reg, err := m.ResolveReview(ctx, id)
	if err != nil {
		return nil, err
	}
	againstRef = strings.TrimSpace(againstRef)
	if againstRef == "" {
		againstRef = reg.CompareRef
	}
	if err := diff.ValidateRefName(againstRef); err != nil {
		return nil, err
	}

	// Look up recorded old base SHA if we observed againstSHA previously.
	var oldBaseRef string
	if againstSHA, err := gitOut(ctx, reg.RepoPath, "rev-parse", "--verify", againstRef+"^{commit}"); err == nil {
		m.mu.Lock()
		history, _ := m.loadHeadHistoryLocked(reg.RepoPath)
		m.mu.Unlock()
		for i := len(history) - 1; i >= 0; i-- {
			if history[i].HeadSHA == againstSHA && history[i].BaseSHA != "" {
				oldBaseRef = history[i].BaseSHA
				break
			}
		}
	}

	res, err := diff.CompareAgainst(ctx, diff.CompareRequest{
		RepoDir:    reg.RepoPath,
		RepoName:   reg.RepoName,
		BaseRef:    reg.BaseRef,
		HeadRef:    reg.Branch,
		AgainstRef: againstRef,
		OldBaseRef: oldBaseRef,
		DirectOnly: directOnly,
	})
	if err != nil {
		return nil, err
	}

	records, _ := m.loadDecisions(reg.RepoPath)
	decisions := computeEffectiveDecisions(records)

	// Enrich decidable entries with CommitKey and current approval state.
	for i := range res.Entries {
		if !res.Entries[i].Decidable || res.Entries[i].Commit.SHA == "" {
			continue
		}
		sha := res.Entries[i].Commit.SHA
		key, err := ComputeCommitKey(ctx, reg.RepoPath, sha)
		if err != nil {
			key = sha
		}
		res.Entries[i].CommitKey = key
		res.Entries[i].Decision = decisions.stateFor(key, sha)
	}

	// Compute branch-level PushInfo using all commits currently on the resolved base..branch range.
	baseForPush := res.NewBaseSHA
	if baseForPush == "" {
		baseForPush = reg.BaseRef
	}
	allApproved := false
	if baseForPush != "" {
		if revOut, err := gitOut(ctx, reg.RepoPath, "rev-list", "--reverse", baseForPush+".."+reg.Branch); err == nil {
			shas := strings.Fields(revOut)
			allApproved = len(shas) > 0
			for _, sha := range shas {
				key, err := ComputeCommitKey(ctx, reg.RepoPath, sha)
				if err != nil {
					key = sha
				}
				if decisions.stateFor(key, sha) != "yes" {
					allApproved = false
					break
				}
			}
		}
	}
	pushInfo := m.buildPushInfo(ctx, reg, res.HeadSHA, allApproved)

	return &ReviewCompareResponse{
		CompareResult: *res,
		ReviewID:      reg.ID,
		Branch:        reg.Branch,
		Push:          pushInfo,
	}, nil
}

func truncateRunes(s string, maxRunes int) string {
	r := []rune(s)
	if len(r) <= maxRunes {
		return s
	}
	if maxRunes <= 3 {
		return string(r[:maxRunes])
	}
	return string(r[:maxRunes-3]) + "..."
}

type commitBrief struct {
	shortSHA  string
	subject   string
	timestamp string
}

func gitCommitBrief(ctx context.Context, repoDir, sha string) (commitBrief, error) {
	out, err := gitOut(ctx, repoDir, "show", "-s", "--format=%h%x00%cI%x00%s", sha)
	if err != nil {
		return commitBrief{}, err
	}
	parts := strings.SplitN(out, "\x00", 3)
	if len(parts) != 3 {
		return commitBrief{}, fmt.Errorf("unexpected commit brief for %s", sha)
	}
	return commitBrief{
		shortSHA:  parts[0],
		timestamp: parts[1],
		subject:   strings.TrimRight(parts[2], "\r\n"),
	}, nil
}

func (m *Manager) headHistoryPath(repoPath string) string {
	h := sha256.Sum256([]byte(filepath.Clean(repoPath)))
	return filepath.Join(m.StateDir, "heads", hex.EncodeToString(h[:8])+".jsonl")
}

func (m *Manager) loadHeadHistoryLocked(repoPath string) ([]HeadHistoryRecord, error) {
	b, err := os.ReadFile(m.headHistoryPath(repoPath))
	if err != nil {
		return nil, err
	}
	var out []HeadHistoryRecord
	sc := bufio.NewScanner(bytes.NewReader(b))
	for sc.Scan() {
		line := strings.TrimSpace(sc.Text())
		if line == "" {
			continue
		}
		var rec HeadHistoryRecord
		if err := json.Unmarshal([]byte(line), &rec); err != nil {
			continue
		}
		out = append(out, rec)
	}
	return out, nil
}

func (m *Manager) recordHeadLocked(repoPath string, rec HeadHistoryRecord) error {
	if rec.HeadSHA == "" {
		return nil
	}
	existing, _ := m.loadHeadHistoryLocked(repoPath)
	for i := len(existing) - 1; i >= 0; i-- {
		if existing[i].ReviewID == rec.ReviewID {
			if existing[i].HeadSHA == rec.HeadSHA && existing[i].BaseSHA == rec.BaseSHA && existing[i].Event == rec.Event {
				return nil // deduplicate consecutive identical records
			}
			break
		}
	}
	p := m.headHistoryPath(repoPath)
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
