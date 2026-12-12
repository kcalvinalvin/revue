package review

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"sort"
	"strings"
	"sync"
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

// isGitRepoDir reports whether dir is the root of a real git repository or git worktree.
// Unlike a bare os.Stat(dir/.git), it rejects empty/stub .git directories (e.g. workspace container dirs)
// by checking for .git/HEAD on directories and a "gitdir:" pointer on .git files.
func isGitRepoDir(dir string) bool {
	dotGit := filepath.Join(dir, ".git")
	fi, err := os.Stat(dotGit)
	if err != nil {
		return false
	}
	if fi.IsDir() {
		_, err := os.Stat(filepath.Join(dotGit, "HEAD"))
		return err == nil
	}
	return readGitDirPointer(dotGit) != ""
}

// isGitWorktreeDir reports whether dir uses a .git file ("gitdir: ...") rather than a .git directory.
func isGitWorktreeDir(dir string) bool {
	dotGit := filepath.Join(dir, ".git")
	fi, err := os.Stat(dotGit)
	if err != nil || fi.IsDir() {
		return false
	}
	return readGitDirPointer(dotGit) != ""
}

func readGitDirPointer(dotGitFile string) string {
	f, err := os.Open(dotGitFile)
	if err != nil {
		return ""
	}
	defer f.Close()
	buf := make([]byte, 512)
	n, _ := f.Read(buf)
	line := strings.TrimSpace(string(buf[:n]))
	if idx := strings.IndexAny(line, "\r\n"); idx >= 0 {
		line = strings.TrimSpace(line[:idx])
	}
	if !strings.HasPrefix(line, "gitdir:") {
		return ""
	}
	target := strings.TrimSpace(strings.TrimPrefix(line, "gitdir:"))
	if target == "" {
		return ""
	}
	if !filepath.IsAbs(target) {
		target = filepath.Clean(filepath.Join(filepath.Dir(dotGitFile), target))
	}
	return filepath.Clean(target)
}

// readGitHeadBranch returns the checked-out branch name or "HEAD" when detached,
// matching `git rev-parse --abbrev-ref HEAD` without spawning a git subprocess.
// Returns "" if .git/HEAD cannot be parsed cleanly (caller should fall back to git).
func readGitHeadBranch(repoDir string) string {
	dotGit := filepath.Join(repoDir, ".git")
	fi, err := os.Stat(dotGit)
	if err != nil {
		return ""
	}
	var headPath string
	if fi.IsDir() {
		headPath = filepath.Join(dotGit, "HEAD")
	} else {
		gitDir := readGitDirPointer(dotGit)
		if gitDir == "" {
			return ""
		}
		headPath = filepath.Join(gitDir, "HEAD")
	}
	raw, err := os.ReadFile(headPath)
	if err != nil {
		return ""
	}
	line := strings.TrimSpace(string(raw))
	if strings.HasPrefix(line, "ref:") {
		ref := strings.TrimSpace(strings.TrimPrefix(line, "ref:"))
		if strings.HasPrefix(ref, "refs/heads/") {
			return strings.TrimPrefix(ref, "refs/heads/")
		}
		return ""
	}
	if isHexSHA(line) {
		return "HEAD"
	}
	return ""
}

func isHexSHA(s string) bool {
	if len(s) != 40 && len(s) != 64 {
		return false
	}
	for i := 0; i < len(s); i++ {
		c := s[i]
		if !((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F')) {
			return false
		}
	}
	return true
}

func repoWorkerCount(n int) int {
	if n <= 1 {
		return 1
	}
	w := runtime.GOMAXPROCS(0)
	if w < 4 {
		w = 4
	}
	if w > 8 {
		w = 8
	}
	if w > n {
		w = n
	}
	return w
}

type candidateRefInfo struct {
	refName    string
	symref     string
	objectName string
}

// inspectStandardRefs resolves the common default/upstream refs in a single git call
// instead of spawning up to 7-8 sequential git subprocesses per repository.
func inspectStandardRefs(ctx context.Context, repoPath string) map[string]candidateRefInfo {
	out, err := gitOut(ctx, repoPath,
		"for-each-ref",
		"--format=%(refname)\t%(symref:short)\t%(objectname)\t%(objecttype)",
		"refs/remotes/origin/HEAD",
		"refs/remotes/origin/master",
		"refs/remotes/origin/main",
		"refs/remotes/upstream/master",
		"refs/remotes/upstream/main",
		"refs/heads/master",
		"refs/heads/main",
	)
	if err != nil || out == "" {
		return nil
	}
	res := make(map[string]candidateRefInfo, 8)
	for _, line := range strings.Split(out, "\n") {
		if line == "" {
			continue
		}
		parts := strings.SplitN(line, "\t", 4)
		if len(parts) < 4 {
			continue
		}
		if strings.TrimSpace(parts[3]) != "commit" {
			continue
		}
		info := candidateRefInfo{
			refName:    parts[0],
			symref:     strings.TrimSpace(parts[1]),
			objectName: strings.TrimSpace(parts[2]),
		}
		res[info.refName] = info
	}
	return res
}

// readGitBranchFast reads the checked-out branch name (or short detached HEAD) directly from
// .git/HEAD (or the worktree's gitdir/HEAD) without spawning a git subprocess.
func readGitBranchFast(repoDir string) string {
	dotGit := filepath.Join(repoDir, ".git")
	fi, err := os.Stat(dotGit)
	if err != nil {
		return ""
	}
	var headPath string
	if fi.IsDir() {
		headPath = filepath.Join(dotGit, "HEAD")
	} else {
		gitDir := readGitDirPointer(dotGit)
		if gitDir == "" {
			return ""
		}
		headPath = filepath.Join(gitDir, "HEAD")
	}
	raw, err := os.ReadFile(headPath)
	if err != nil {
		return ""
	}
	line := strings.TrimSpace(string(raw))
	if strings.HasPrefix(line, "ref:") {
		ref := strings.TrimSpace(strings.TrimPrefix(line, "ref:"))
		if strings.HasPrefix(ref, "refs/heads/") {
			return strings.TrimPrefix(ref, "refs/heads/")
		}
		return ref
	}
	if len(line) >= 7 {
		if len(line) > 10 {
			return "HEAD (" + line[:10] + ")"
		}
		return "HEAD (" + line + ")"
	}
	return ""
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
			if isGitRepoDir(p1) {
				if !seen[p1] {
					seen[p1] = true
					candidates = append(candidates, p1)
				}
				continue
			}
			// Scan one level deeper (e.g. utreexod/utreexod, bitcoin-core/bitcoin, rustreexo/rustreexo, btcd3/*).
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
				if isGitRepoDir(p2) {
					if !seen[p2] {
						seen[p2] = true
						candidates = append(candidates, p2)
					}
				}
			}
		}
	}

	results := make([]*RepoInfo, len(candidates))
	workers := repoWorkerCount(len(candidates))
	if workers == 1 {
		for i, repoPath := range candidates {
			if info, err := m.inspectRepo(ctx, repoPath, regPaths[repoPath]); err == nil {
				cp := info
				results[i] = &cp
			}
		}
	} else {
		jobs := make(chan int, len(candidates))
		for i := range candidates {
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
					repoPath := candidates[i]
					if info, err := m.inspectRepo(ctx, repoPath, regPaths[repoPath]); err == nil {
						cp := info
						results[i] = &cp
					}
				}
			}()
		}
		wg.Wait()
	}
	if err := ctx.Err(); err != nil {
		return nil, err
	}

	out := make([]RepoInfo, 0, len(candidates))
	for _, info := range results {
		if info != nil {
			out = append(out, *info)
		}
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
	if !isGitRepoDir(clean) {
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
	branch := readGitHeadBranch(repoPath)
	refs := inspectStandardRefs(ctx, repoPath)

	var headSHA string
	if branch == "main" || branch == "master" {
		if info, ok := refs["refs/heads/"+branch]; ok && info.objectName != "" {
			headSHA = info.objectName
		}
	}
	if headSHA == "" {
		var err error
		headSHA, err = gitOut(ctx, repoPath, "rev-parse", "--verify", "HEAD^{commit}")
		if err != nil || headSHA == "" {
			return RepoInfo{}, fmt.Errorf("unborn or invalid repo %s", repoPath)
		}
	}
	if branch == "" {
		var err error
		branch, err = gitOut(ctx, repoPath, "rev-parse", "--abbrev-ref", "HEAD")
		if err != nil || branch == "" {
			branch = "HEAD"
		}
	}
	shortHead := headSHA
	if len(shortHead) > 10 {
		shortHead = shortHead[:10]
	}
	defaultBase := detectDefaultBaseRefFromRefs(refs, branch)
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
	return detectDefaultBaseRefFromRefs(inspectStandardRefs(ctx, repoPath), currentBranch)
}

func detectDefaultBaseRefFromRefs(refs map[string]candidateRefInfo, currentBranch string) string {
	if info, ok := refs["refs/remotes/origin/HEAD"]; ok && info.symref != "" && info.symref != "origin/HEAD" && info.objectName != "" {
		return info.symref
	}
	order := []struct {
		full  string
		short string
	}{
		{"refs/remotes/origin/main", "origin/main"},
		{"refs/remotes/origin/master", "origin/master"},
		{"refs/remotes/upstream/main", "upstream/main"},
		{"refs/remotes/upstream/master", "upstream/master"},
		{"refs/heads/main", "main"},
		{"refs/heads/master", "master"},
	}
	for _, cand := range order {
		if info, ok := refs[cand.full]; ok && info.objectName != "" {
			return cand.short
		}
	}
	if currentBranch != "" && currentBranch != "HEAD" {
		return currentBranch
	}
	return "HEAD"
}
