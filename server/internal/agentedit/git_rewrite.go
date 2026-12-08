package agentedit

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"

	"github.com/kcalvinalvin/revue/server/internal/review"
)

var (
	ErrNoAgentChanges     = errors.New("agent finished without making any file changes or commit message updates")
	ErrNoMessageChanges   = errors.New("commit message is unchanged")
	ErrEmptyCommitMessage = errors.New("commit message cannot be empty")
	ErrWorktreeDirty      = errors.New("checked-out worktree has uncommitted changes; commit or stash them before editing")
	ErrMergeCommitTarget  = errors.New("cannot edit a merge commit directly")
	ErrMergeCommitInRange = errors.New("cannot rewrite an earlier commit because a descendant merge commit exists above it")
	ErrDetachedHead       = errors.New("cannot edit commits on a detached HEAD; check out a branch first")
	ErrRebaseConflict     = errors.New("rebasing descendant commits hit a merge conflict")
)

func normalizeCommitMessage(raw string) string {
	s := strings.ReplaceAll(raw, "\r\n", "\n")
	s = strings.TrimRight(s, "\n")
	if strings.TrimSpace(s) == "" {
		return ""
	}
	return s + "\n"
}

// chooseCommitMsgFile picks a worktree-relative filename for commit message edits that does not
// collide with any tracked or existing file in wtDir.
func chooseCommitMsgFile(ctx context.Context, wtDir, jobID string) string {
	candidates := []string{".revue-commit-msg", ".revue-commit-msg-" + jobID}
	for _, name := range candidates {
		tracked, err := gitRun(ctx, wtDir, nil, "ls-tree", "-r", "--name-only", "HEAD", "--", name)
		if err == nil && strings.TrimSpace(tracked) != "" {
			continue
		}
		if _, err := os.Stat(filepath.Join(wtDir, name)); err == nil {
			continue
		}
		return name
	}
	return ".revue-commit-msg-" + jobID + "-edit"
}

type commitMeta struct {
	SHA            string
	AuthorName     string
	AuthorEmail    string
	AuthorDate     string
	CommitterName  string
	CommitterEmail string
	Subject        string
	Body           string
	Parents        []string
}

func readCommitMeta(ctx context.Context, repoDir, sha string) (commitMeta, error) {
	out, err := gitRun(ctx, repoDir, nil,
		"show", "-s", "--format=%H%x00%an%x00%ae%x00%aI%x00%cn%x00%ce%x00%P%x00%s%x00%B", sha,
	)
	if err != nil {
		return commitMeta{}, err
	}
	parts := strings.SplitN(out, "\x00", 9)
	if len(parts) != 9 {
		return commitMeta{}, fmt.Errorf("unexpected commit metadata format for %s", sha)
	}
	var parents []string
	if p := strings.TrimSpace(parts[6]); p != "" {
		parents = strings.Fields(p)
	}
	return commitMeta{
		SHA:            strings.TrimSpace(parts[0]),
		AuthorName:     parts[1],
		AuthorEmail:    parts[2],
		AuthorDate:     parts[3],
		CommitterName:  parts[4],
		CommitterEmail: parts[5],
		Parents:        parents,
		Subject:        strings.TrimRight(parts[7], "\r\n"),
		Body:           parts[8],
	}, nil
}

func resolveCommitterIdentity(ctx context.Context, repoDir string, meta commitMeta) (name, email string) {
	cName, _ := gitRun(ctx, repoDir, nil, "config", "--get", "user.name")
	cEmail, _ := gitRun(ctx, repoDir, nil, "config", "--get", "user.email")
	cName = strings.TrimSpace(cName)
	cEmail = strings.TrimSpace(cEmail)
	if cName == "" {
		cName = meta.CommitterName
	}
	if cName == "" {
		cName = meta.AuthorName
	}
	if cName == "" {
		cName = "Revue Agent"
	}
	if cEmail == "" {
		cEmail = meta.CommitterEmail
	}
	if cEmail == "" {
		cEmail = meta.AuthorEmail
	}
	if cEmail == "" {
		cEmail = "revue@local"
	}
	return cName, cEmail
}

// amendCommitEnv preserves the target commit's original author identity/date while supplying committer identity.
func amendCommitEnv(ctx context.Context, repoDir string, meta commitMeta) []string {
	cName, cEmail := resolveCommitterIdentity(ctx, repoDir, meta)
	aName := meta.AuthorName
	if aName == "" {
		aName = cName
	}
	aEmail := meta.AuthorEmail
	if aEmail == "" {
		aEmail = cEmail
	}

	env := []string{
		"GIT_AUTHOR_NAME=" + aName,
		"GIT_AUTHOR_EMAIL=" + aEmail,
		"GIT_COMMITTER_NAME=" + cName,
		"GIT_COMMITTER_EMAIL=" + cEmail,
	}
	if meta.AuthorDate != "" {
		env = append(env, "GIT_AUTHOR_DATE="+meta.AuthorDate)
	}
	return env
}

// rebaseCommitterEnv supplies ONLY committer identity so git rebase preserves each descendant commit's own author and date.
func rebaseCommitterEnv(ctx context.Context, repoDir string, meta commitMeta) []string {
	cName, cEmail := resolveCommitterIdentity(ctx, repoDir, meta)
	return []string{
		"GIT_COMMITTER_NAME=" + cName,
		"GIT_COMMITTER_EMAIL=" + cEmail,
	}
}

// findBranchWorktree returns the path of the worktree that currently has refs/heads/<branch> checked out, if any.
func findBranchWorktree(ctx context.Context, repoDir, branch string) (string, bool, error) {
	out, err := gitRun(ctx, repoDir, nil, "worktree", "list", "--porcelain")
	if err != nil {
		return "", false, err
	}
	wantRef := "refs/heads/" + branch
	var curPath string
	for _, raw := range strings.Split(out, "\n") {
		line := strings.TrimSpace(raw)
		if line == "" {
			curPath = ""
			continue
		}
		if strings.HasPrefix(line, "worktree ") {
			curPath = strings.TrimSpace(strings.TrimPrefix(line, "worktree "))
		} else if strings.HasPrefix(line, "branch ") {
			ref := strings.TrimSpace(strings.TrimPrefix(line, "branch "))
			if ref == wantRef && curPath != "" {
				return filepath.Clean(curPath), true, nil
			}
		}
	}
	return "", false, nil
}

// ensureWorktreeClean verifies there are no staged/unstaged tracked changes or in-progress git operations.
func ensureWorktreeClean(ctx context.Context, wtPath string) error {
	for _, marker := range []string{"rebase-merge", "rebase-apply", "MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD"} {
		p, err := gitRun(ctx, wtPath, nil, "rev-parse", "--git-path", marker)
		if err != nil {
			continue
		}
		p = strings.TrimSpace(p)
		if p == "" {
			continue
		}
		if !filepath.IsAbs(p) {
			p = filepath.Join(wtPath, p)
		}
		if _, err := os.Stat(p); err == nil {
			return fmt.Errorf("%w: git operation in progress (%s)", ErrWorktreeDirty, marker)
		}
	}

	status, err := gitRun(ctx, wtPath, nil, "status", "--porcelain", "--untracked-files=no")
	if err != nil {
		return fmt.Errorf("check worktree status: %w", err)
	}
	if strings.TrimSpace(status) != "" {
		return fmt.Errorf("%w (%s)", ErrWorktreeDirty, wtPath)
	}
	return nil
}

// checkUntrackedCollisions refuses a hard reset if an untracked file in wtPath would be overwritten by newHeadSHA.
func checkUntrackedCollisions(ctx context.Context, wtPath, oldHeadSHA, newHeadSHA string) error {
	untrackedOut, err := gitRun(ctx, wtPath, nil, "ls-files", "--others", "--exclude-standard")
	if err != nil || strings.TrimSpace(untrackedOut) == "" {
		return nil
	}
	untracked := make(map[string]bool)
	for _, f := range strings.Split(untrackedOut, "\n") {
		if trimmed := strings.TrimSpace(f); trimmed != "" {
			untracked[trimmed] = true
		}
	}
	if len(untracked) == 0 {
		return nil
	}
	changedOut, err := gitRun(ctx, wtPath, nil, "diff", "--name-only", oldHeadSHA, newHeadSHA)
	if err != nil {
		return nil
	}
	var collisions []string
	for _, f := range strings.Split(changedOut, "\n") {
		if trimmed := strings.TrimSpace(f); trimmed != "" && untracked[trimmed] {
			collisions = append(collisions, trimmed)
		}
	}
	if len(collisions) > 0 {
		return fmt.Errorf("%w: untracked file collision (%s)", ErrWorktreeDirty, strings.Join(collisions, ", "))
	}
	return nil
}

// amendTargetCommit folds working-tree edits, commit-message edits (via msgFileName), or
// accidental agent commits cleanly into targetSHA while preserving original author/date.
func amendTargetCommit(ctx context.Context, wtDir string, meta commitMeta, env []string, msgFileName string) (string, error) {
	origMsgNorm := normalizeCommitMessage(meta.Body)
	var overrideMsg string
	if msgFileName != "" {
		msgPath := filepath.Join(wtDir, msgFileName)
		if raw, err := os.ReadFile(msgPath); err == nil {
			norm := normalizeCommitMessage(string(raw))
			_ = os.Remove(msgPath)
			if norm == "" {
				return "", ErrEmptyCommitMessage
			}
			if norm != origMsgNorm {
				overrideMsg = norm
			}
		} else if !os.IsNotExist(err) {
			return "", fmt.Errorf("read %s: %w", msgFileName, err)
		}
	}

	wtHead, err := gitRun(ctx, wtDir, nil, "rev-parse", "HEAD")
	if err != nil {
		return "", fmt.Errorf("read worktree HEAD: %w", err)
	}
	wtHead = strings.TrimSpace(wtHead)

	status, err := gitRun(ctx, wtDir, nil, "status", "--porcelain")
	if err != nil {
		return "", fmt.Errorf("check worktree status after agent: %w", err)
	}
	hasWorktreeEdits := strings.TrimSpace(status) != ""

	if wtHead == meta.SHA {
		if !hasWorktreeEdits && overrideMsg == "" {
			return "", ErrNoAgentChanges
		}
		hasStagedChanges := false
		if hasWorktreeEdits {
			if _, err := gitRun(ctx, wtDir, env, "add", "-A"); err != nil {
				return "", fmt.Errorf("stage agent edits: %w", err)
			}
			if _, err := gitRun(ctx, wtDir, env, "diff", "--cached", "--quiet"); err != nil {
				hasStagedChanges = true
			}
		}
		if !hasStagedChanges && overrideMsg == "" {
			return "", ErrNoAgentChanges
		}
		if overrideMsg != "" {
			if _, err := gitRunWithStdin(ctx, wtDir, env, overrideMsg, "-c", "commit.gpgsign=false", "commit", "--amend", "--allow-empty", "-F", "-"); err != nil {
				return "", fmt.Errorf("amend target commit message: %w", err)
			}
		} else {
			if _, err := gitRun(ctx, wtDir, env, "-c", "commit.gpgsign=false", "commit", "--amend", "--no-edit"); err != nil {
				return "", fmt.Errorf("amend target commit: %w", err)
			}
		}
		newSHA, err := gitRun(ctx, wtDir, nil, "rev-parse", "HEAD")
		if err != nil {
			return "", err
		}
		return strings.TrimSpace(newSHA), nil
	}

	// Agent ran git commit / amend on its own inside the detached worktree.
	// Ensure our temporary message channel file is never committed into the tree.
	if msgFileName != "" {
		if tracked, err := gitRun(ctx, wtDir, nil, "ls-tree", "-r", "--name-only", wtHead, "--", msgFileName); err == nil && strings.TrimSpace(tracked) != "" {
			_, _ = gitRun(ctx, wtDir, env, "rm", "-f", "--ignore-unmatch", "--", msgFileName)
		}
	}

	// Stage any remaining worktree edits, then ensure everything collapses cleanly into one amended commit.
	if hasWorktreeEdits {
		if _, err := gitRun(ctx, wtDir, env, "add", "-A"); err != nil {
			return "", fmt.Errorf("stage remaining edits: %w", err)
		}
	}

	wtMeta, err := readCommitMeta(ctx, wtDir, wtHead)
	if err != nil {
		return "", err
	}
	sameParent := len(wtMeta.Parents) == len(meta.Parents)
	if sameParent {
		for i := range meta.Parents {
			if wtMeta.Parents[i] != meta.Parents[i] {
				sameParent = false
				break
			}
		}
	}

	if sameParent {
		// Agent amended directly; fold remaining staged edits, message override, or author/date normalization.
		hasStaged := false
		if _, err := gitRun(ctx, wtDir, env, "diff", "--cached", "--quiet"); err != nil {
			hasStaged = true
		}
		authorDrifted := wtMeta.AuthorName != meta.AuthorName ||
			wtMeta.AuthorEmail != meta.AuthorEmail ||
			wtMeta.AuthorDate != meta.AuthorDate
		if hasStaged || overrideMsg != "" || authorDrifted {
			finalMsg := overrideMsg
			if finalMsg == "" {
				finalMsg = normalizeCommitMessage(wtMeta.Body)
			}
			if finalMsg == "" {
				return "", ErrEmptyCommitMessage
			}
			if _, err := gitRunWithStdin(ctx, wtDir, env, finalMsg, "-c", "commit.gpgsign=false", "commit", "--amend", "--allow-empty", "-F", "-"); err != nil {
				return "", fmt.Errorf("amend agent commit: %w", err)
			}
		}
	} else if len(meta.Parents) == 1 {
		// Ensure agent did not jump to an unrelated branch/commit before squashing back onto targetSHA's parent.
		if _, err := gitRun(ctx, wtDir, nil, "merge-base", "--is-ancestor", meta.Parents[0], wtHead); err != nil {
			return "", fmt.Errorf("agent moved worktree HEAD to unrelated commit %s", shortSHA(wtHead))
		}
		// Agent created additional commit(s) on top of targetSHA; squash them back into targetSHA.
		if _, err := gitRun(ctx, wtDir, env, "reset", "--soft", meta.Parents[0]); err != nil {
			return "", fmt.Errorf("squash agent commits: %w", err)
		}
		if msgFileName != "" {
			_, _ = gitRun(ctx, wtDir, env, "rm", "--cached", "--ignore-unmatch", "--", msgFileName)
		}
		if overrideMsg != "" {
			if _, err := gitRunWithStdin(ctx, wtDir, env, overrideMsg, "-c", "commit.gpgsign=false", "commit", "--allow-empty", "-F", "-"); err != nil {
				return "", fmt.Errorf("recreate target commit with updated message: %w", err)
			}
		} else {
			if _, err := gitRun(ctx, wtDir, env, "-c", "commit.gpgsign=false", "commit", "--allow-empty", "-C", meta.SHA); err != nil {
				return "", fmt.Errorf("recreate target commit: %w", err)
			}
		}
	} else {
		// Root commit with extra commits on top: create a single root tree commit.
		if msgFileName != "" {
			_, _ = gitRun(ctx, wtDir, env, "rm", "--cached", "--ignore-unmatch", "--", msgFileName)
		}
		treeSHA, err := gitRun(ctx, wtDir, env, "write-tree")
		if err != nil {
			return "", fmt.Errorf("write-tree for root commit: %w", err)
		}
		finalMsg := overrideMsg
		if finalMsg == "" {
			finalMsg = meta.Body
		}
		newRoot, err := gitRunWithStdin(ctx, wtDir, env, finalMsg, "commit-tree", strings.TrimSpace(treeSHA))
		if err != nil {
			return "", fmt.Errorf("commit-tree root: %w", err)
		}
		if _, err := gitRun(ctx, wtDir, env, "checkout", "--detach", strings.TrimSpace(newRoot)); err != nil {
			return "", err
		}
	}

	newSHA, err := gitRun(ctx, wtDir, nil, "rev-parse", "HEAD")
	if err != nil {
		return "", err
	}
	newSHA = strings.TrimSpace(newSHA)

	oldTree, _ := gitRun(ctx, wtDir, nil, "rev-parse", meta.SHA+"^{tree}")
	newTree, _ := gitRun(ctx, wtDir, nil, "rev-parse", newSHA+"^{tree}")
	newMsg, _ := gitRun(ctx, wtDir, nil, "show", "-s", "--format=%B", newSHA)
	if strings.TrimSpace(oldTree) == strings.TrimSpace(newTree) && normalizeCommitMessage(newMsg) == origMsgNorm {
		return "", ErrNoAgentChanges
	}
	return newSHA, nil
}

// replayDescendants rebases (targetSHA..oldHeadSHA] onto amendedSHA inside wtDir.
func replayDescendants(ctx context.Context, repoDir, wtDir, targetSHA, amendedSHA, oldHeadSHA string, env []string) (string, int, error) {
	revList, err := gitRun(ctx, repoDir, nil, "rev-list", "--reverse", targetSHA+".."+oldHeadSHA)
	if err != nil {
		return "", 0, fmt.Errorf("list descendant commits: %w", err)
	}
	descendants := strings.Fields(revList)
	if len(descendants) == 0 {
		return amendedSHA, 0, nil
	}

	if _, err := gitRun(ctx, wtDir, env, "checkout", "--detach", oldHeadSHA); err != nil {
		return "", 0, fmt.Errorf("checkout head for descendant rebase: %w", err)
	}
	if _, err := gitRun(ctx, wtDir, env, "-c", "commit.gpgsign=false", "rebase", "--onto", amendedSHA, targetSHA); err != nil {
		conflictOut, _ := gitRun(ctx, wtDir, nil, "diff", "--name-only", "--diff-filter=U")
		conflictFiles := strings.Fields(conflictOut)
		_, _ = gitRun(ctx, wtDir, env, "rebase", "--abort")
		if len(conflictFiles) > 0 {
			return "", 0, fmt.Errorf("%w in %s (original branch untouched)", ErrRebaseConflict, strings.Join(conflictFiles, ", "))
		}
		return "", 0, fmt.Errorf("%w: %v (original branch untouched)", ErrRebaseConflict, err)
	}

	newHeadSHA, err := gitRun(ctx, wtDir, nil, "rev-parse", "HEAD")
	if err != nil {
		return "", 0, fmt.Errorf("read rebased HEAD: %w", err)
	}
	return strings.TrimSpace(newHeadSHA), len(descendants), nil
}

// applyBranchHead safely updates refs/heads/<branch> from oldHeadSHA to newHeadSHA, syncing any checked-out worktree.
func applyBranchHead(ctx context.Context, repoDir, branch, oldHeadSHA, newHeadSHA, backupRef string) error {
	curHead, err := gitRun(ctx, repoDir, nil, "rev-parse", "--verify", "refs/heads/"+branch)
	if err != nil {
		return fmt.Errorf("resolve branch %q: %w", branch, err)
	}
	curHead = strings.TrimSpace(curHead)
	if curHead != oldHeadSHA {
		return fmt.Errorf("%w: expected %s, current %s", review.ErrHeadMoved, shortSHA(oldHeadSHA), shortSHA(curHead))
	}

	wtPath, checkedOut, err := findBranchWorktree(ctx, repoDir, branch)
	if err != nil {
		return fmt.Errorf("inspect worktrees: %w", err)
	}
	if checkedOut {
		if err := ensureWorktreeClean(ctx, wtPath); err != nil {
			return err
		}
		if err := checkUntrackedCollisions(ctx, wtPath, oldHeadSHA, newHeadSHA); err != nil {
			return err
		}
		wtHead, err := gitRun(ctx, wtPath, nil, "rev-parse", "HEAD")
		if err != nil {
			return err
		}
		if strings.TrimSpace(wtHead) != oldHeadSHA {
			return fmt.Errorf("%w: worktree HEAD moved", review.ErrHeadMoved)
		}
	}

	if backupRef != "" {
		if _, err := gitRun(ctx, repoDir, nil, "update-ref", backupRef, oldHeadSHA); err != nil {
			return fmt.Errorf("save backup ref %s: %w", backupRef, err)
		}
	}

	if checkedOut {
		if _, err := gitRun(ctx, wtPath, nil, "reset", "--hard", newHeadSHA); err != nil {
			return fmt.Errorf("sync checked-out worktree %s: %w", wtPath, err)
		}
		return nil
	}

	if _, err := gitRun(ctx, repoDir, nil, "update-ref", "refs/heads/"+branch, newHeadSHA, oldHeadSHA); err != nil {
		return fmt.Errorf("update branch ref %s: %w", branch, err)
	}
	return nil
}

func gitRun(ctx context.Context, repoDir string, extraEnv []string, args ...string) (string, error) {
	return gitRunWithStdin(ctx, repoDir, extraEnv, "", args...)
}

func gitRunWithStdin(ctx context.Context, repoDir string, extraEnv []string, stdinText string, args ...string) (string, error) {
	cmd := exec.CommandContext(ctx, "git", append([]string{"-C", repoDir}, args...)...)
	env := append(os.Environ(), "GIT_CONFIG_NOSYSTEM=1", "GIT_CONFIG_GLOBAL=/dev/null", "GIT_TERMINAL_PROMPT=0", "LC_ALL=C")
	if len(extraEnv) > 0 {
		env = append(env, extraEnv...)
	}
	cmd.Env = env
	if stdinText != "" {
		cmd.Stdin = strings.NewReader(stdinText)
	}
	var stdout, stderr bytes.Buffer
	cmd.Stdout = &stdout
	cmd.Stderr = &stderr
	if err := cmd.Run(); err != nil {
		return "", fmt.Errorf("git %s: %w: %s", strings.Join(args, " "), err, strings.TrimSpace(stderr.String()))
	}
	return stdout.String(), nil
}

func shortSHA(sha string) string {
	sha = strings.TrimSpace(sha)
	if len(sha) > 10 {
		return sha[:10]
	}
	return sha
}
