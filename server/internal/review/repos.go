package review

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
)

var (
	// ErrRepoNotAllowed is returned when a requested repo path is outside configured scan roots
	// and not registered in Revue's inbox.
	ErrRepoNotAllowed = errors.New("repository path is not inside configured scan roots")
)

// RepoInfo describes a local git repository available as a target for new worktree/feature sessions.
type RepoInfo struct {
	ID             string `json:"id"`
	Name           string `json:"name"`
	DisplayName    string `json:"displayName"`
	Path           string `json:"path"`
	CurrentBranch  string `json:"currentBranch"`
	DefaultBaseRef string `json:"defaultBaseRef"`
	ShortHead      string `json:"shortHead"`
	Registered     bool   `json:"registered"`
}

func stableRepoID(repoPath string) string {
	h := sha256.Sum256([]byte(filepath.Clean(repoPath)))
	return "repo_" + hex.EncodeToString(h[:8])
}

func isWithinDir(parent, child string) bool {
	if parent == "" || child == "" {
		return false
	}
	cleanParent := filepath.Clean(parent)
	cleanChild := filepath.Clean(child)
	rel, err := filepath.Rel(cleanParent, cleanChild)
	if err != nil {
		return false
	}
	return rel != "." && rel != ".." && !strings.HasPrefix(rel, ".."+string(filepath.Separator))
}

func resolvePathBestEffort(p string) string {
	clean := filepath.Clean(p)
	if resolved, err := filepath.EvalSymlinks(clean); err == nil && resolved != "" {
		return filepath.Clean(resolved)
	}
	return clean
}

func (m *Manager) isInsideStateDir(p string) bool {
	if m.StateDir == "" {
		return false
	}
	cleanState := filepath.Clean(m.StateDir)
	cleanP := filepath.Clean(p)
	if cleanP == cleanState || isWithinDir(cleanState, cleanP) {
		return true
	}
	evalState := resolvePathBestEffort(cleanState)
	evalP := resolvePathBestEffort(cleanP)
	return evalP == evalState || isWithinDir(evalState, evalP)
}

func (m *Manager) isSensitiveResolved(p string) bool {
	clean := filepath.Clean(p)
	if m.isSensitive(clean) {
		return true
	}
	evalP := resolvePathBestEffort(clean)
	if evalP != clean && m.isSensitive(evalP) {
		return true
	}
	for sp := range m.SensitivePaths {
		evalSP := resolvePathBestEffort(sp)
		if evalP == evalSP || isWithinDir(evalSP, evalP) {
			return true
		}
	}
	return false
}

func (m *Manager) relativeDisplayName(repoPath string) string {
	clean := filepath.Clean(repoPath)
	for _, root := range m.ScanRoots {
		if root == "" {
			continue
		}
		cleanRoot := filepath.Clean(root)
		if isWithinDir(cleanRoot, clean) {
			if rel, err := filepath.Rel(cleanRoot, clean); err == nil {
				return filepath.ToSlash(rel)
			}
		}
	}
	return filepath.Base(clean)
}

func (m *Manager) isAllowedRepoPath(repoPath string, registered []RegisteredReview) bool {
	clean := filepath.Clean(repoPath)
	if m.isSensitiveResolved(clean) || m.isInsideStateDir(clean) {
		return false
	}
	evalClean := resolvePathBestEffort(clean)
	if m.isSensitiveResolved(evalClean) || m.isInsideStateDir(evalClean) {
		return false
	}

	pathMatchesAllowed := func(target string, resolveRoots bool) bool {
		for _, r := range registered {
			rp := filepath.Clean(r.RepoPath)
			if resolveRoots {
				rp = resolvePathBestEffort(rp)
			}
			if rp == target {
				return true
			}
		}
		for _, root := range m.ScanRoots {
			if root == "" {
				continue
			}
			r := filepath.Clean(root)
			if resolveRoots {
				r = resolvePathBestEffort(r)
			}
			if isWithinDir(r, target) {
				return true
			}
		}
		return false
	}

	if !pathMatchesAllowed(clean, false) {
		return false
	}
	if evalClean != clean && !pathMatchesAllowed(evalClean, true) {
		return false
	}
	return true
}

// ListRepos returns all non-sensitive git repositories discovered up to depth 2 under ScanRoots
// plus any registered non-internal repos, suitable for launching new feature branches/worktrees.
func (m *Manager) ListRepos(ctx context.Context) ([]RepoInfo, error) {
	m.mu.Lock()
	registered, _ := m.loadInboxLocked()
	m.mu.Unlock()

	regPaths := make(map[string]bool, len(registered))
	seen := make(map[string]bool)
	var candidates []string

	for _, r := range registered {
		clean := filepath.Clean(r.RepoPath)
		if clean == "" || m.isSensitiveResolved(clean) || m.isInsideStateDir(clean) {
			continue
		}
		regPaths[clean] = true
		if !seen[clean] {
			seen[clean] = true
			candidates = append(candidates, clean)
		}
	}

	for _, root := range m.ScanRoots {
		if root == "" {
			continue
		}
		cleanRoot := filepath.Clean(root)
		dents, err := os.ReadDir(cleanRoot)
		if err != nil {
			continue
		}
		for _, de := range dents {
			if !de.IsDir() || strings.HasPrefix(de.Name(), ".") {
				continue
			}
			p1 := filepath.Clean(filepath.Join(cleanRoot, de.Name()))
			if m.isSensitiveResolved(p1) || m.isInsideStateDir(p1) {
				continue
			}
			if _, err := os.Stat(filepath.Join(p1, ".git")); err == nil {
				if !seen[p1] {
					seen[p1] = true
					candidates = append(candidates, p1)
				}
				continue
			}
			// Scan one level deeper (e.g. utreexod/utreexod, bitcoin-core/bitcoin, rustreexo/rustreexo).
			subDents, err := os.ReadDir(p1)
			if err != nil {
				continue
			}
			for _, sub := range subDents {
				if !sub.IsDir() || strings.HasPrefix(sub.Name(), ".") {
					continue
				}
				p2 := filepath.Clean(filepath.Join(p1, sub.Name()))
				if m.isSensitiveResolved(p2) || m.isInsideStateDir(p2) {
					continue
				}
				if _, err := os.Stat(filepath.Join(p2, ".git")); err == nil {
					if !seen[p2] {
						seen[p2] = true
						candidates = append(candidates, p2)
					}
				}
			}
		}
	}

	out := make([]RepoInfo, 0, len(candidates))
	for _, repoPath := range candidates {
		info, err := m.inspectRepo(ctx, repoPath, regPaths[repoPath])
		if err != nil {
			continue
		}
		out = append(out, info)
	}

	sort.Slice(out, func(i, j int) bool {
		if out[i].Registered != out[j].Registered {
			return out[i].Registered
		}
		li := strings.ToLower(out[i].DisplayName)
		lj := strings.ToLower(out[j].DisplayName)
		if li != lj {
			return li < lj
		}
		return out[i].Path < out[j].Path
	})
	return out, nil
}

// ResolveRepo validates repoPath against ScanRoots / inbox and returns its RepoInfo.
func (m *Manager) ResolveRepo(ctx context.Context, repoPath string) (RepoInfo, error) {
	trimmed := strings.TrimSpace(repoPath)
	if trimmed == "" {
		return RepoInfo{}, fmt.Errorf("repoPath is required")
	}
	absPath, err := filepath.Abs(trimmed)
	if err != nil {
		return RepoInfo{}, err
	}
	clean := filepath.Clean(absPath)
	if m.isSensitiveResolved(clean) {
		return RepoInfo{}, ErrSensitiveRefused
	}

	m.mu.Lock()
	registered, _ := m.loadInboxLocked()
	m.mu.Unlock()

	if !m.isAllowedRepoPath(clean, registered) {
		return RepoInfo{}, ErrRepoNotAllowed
	}
	if _, err := os.Stat(filepath.Join(clean, ".git")); err != nil {
		return RepoInfo{}, fmt.Errorf("not a git repository: %s", clean)
	}
	isReg := false
	for _, r := range registered {
		if filepath.Clean(r.RepoPath) == clean {
			isReg = true
			break
		}
	}
	return m.inspectRepo(ctx, clean, isReg)
}

// ListRepoBaseRefs returns the recommended default base ref plus candidate local/remote refs for repoPath.
func (m *Manager) ListRepoBaseRefs(ctx context.Context, repoPath string) (RepoInfo, []string, error) {
	info, err := m.ResolveRepo(ctx, repoPath)
	if err != nil {
		return RepoInfo{}, nil, err
	}
	seen := make(map[string]bool)
	var refs []string
	addRef := func(r string) {
		r = strings.TrimSpace(r)
		if r == "" || r == "HEAD" || strings.HasSuffix(r, "/HEAD") || seen[r] {
			return
		}
		seen[r] = true
		refs = append(refs, r)
	}

	addRef(info.DefaultBaseRef)
	if info.CurrentBranch != "" && info.CurrentBranch != "HEAD" {
		addRef(info.CurrentBranch)
	}

	if out, err := gitOut(ctx, info.Path, "for-each-ref", "--sort=-committerdate", "--format=%(refname:short)", "refs/remotes/origin", "refs/heads"); err == nil {
		for _, line := range strings.Split(out, "\n") {
			if len(refs) >= 60 {
				break
			}
			addRef(line)
		}
	}
	if len(refs) == 0 {
		refs = []string{"HEAD"}
	}
	return info, refs, nil
}

func (m *Manager) inspectRepo(ctx context.Context, repoPath string, registered bool) (RepoInfo, error) {
	headSHA, err := gitOut(ctx, repoPath, "rev-parse", "--verify", "HEAD^{commit}")
	if err != nil || headSHA == "" {
		return RepoInfo{}, fmt.Errorf("unborn or invalid repo %s", repoPath)
	}
	shortHead := headSHA
	if len(shortHead) > 10 {
		shortHead = shortHead[:10]
	}
	branch, err := gitOut(ctx, repoPath, "rev-parse", "--abbrev-ref", "HEAD")
	if err != nil || branch == "" {
		branch = "HEAD"
	}
	defaultBase := detectDefaultBaseRef(ctx, repoPath, branch)
	return RepoInfo{
		ID:             stableRepoID(repoPath),
		Name:           filepath.Base(repoPath),
		DisplayName:    m.relativeDisplayName(repoPath),
		Path:           repoPath,
		CurrentBranch:  branch,
		DefaultBaseRef: defaultBase,
		ShortHead:      shortHead,
		Registered:     registered,
	}, nil
}

// detectDefaultBaseRef picks the cleanest human-readable base ref for starting a new feature branch.
func detectDefaultBaseRef(ctx context.Context, repoPath, currentBranch string) string {
	if sym, err := gitOut(ctx, repoPath, "symbolic-ref", "--short", "refs/remotes/origin/HEAD"); err == nil {
		sym = strings.TrimSpace(sym)
		if sym != "" && sym != "origin/HEAD" {
			if _, vErr := gitOut(ctx, repoPath, "rev-parse", "--verify", sym+"^{commit}"); vErr == nil {
				return sym
			}
		}
	}
	candidates := []string{"origin/main", "origin/master", "upstream/main", "upstream/master", "main", "master"}
	for _, ref := range candidates {
		if _, err := gitOut(ctx, repoPath, "rev-parse", "--verify", ref+"^{commit}"); err == nil {
			return ref
		}
	}
	if currentBranch != "" && currentBranch != "HEAD" {
		return currentBranch
	}
	return "HEAD"
}
