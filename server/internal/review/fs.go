package review

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"mime"
	"net/http"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/kcalvinalvin/revue/server/internal/diff"
)

var (
	// ErrFSPathNotAllowed is returned when a filesystem browse/read target falls outside configured ScanRoots,
	// enters revued's internal state directory, or attempts to access .git internals.
	ErrFSPathNotAllowed = errors.New("path is not inside allowed workspace roots")
	// ErrFSNotFound is returned when a requested file or directory does not exist.
	ErrFSNotFound = errors.New("path not found")
	// ErrFSNotDirectory is returned when a directory listing is requested on a non-directory path.
	ErrFSNotDirectory = errors.New("path is not a directory")
	// ErrFSNotRegularFile is returned when a file read is requested on a directory or non-regular file.
	ErrFSNotRegularFile = errors.New("path is not a regular file")
	// ErrFSFileTooLarge is returned when a raw file download exceeds the safety limit.
	ErrFSFileTooLarge = errors.New("file exceeds raw download limit")
)

const (
	maxDirEntries       = 2000
	defaultMaxFileLines = 4000
	maxFSReadBytes      = 2 << 20  // 2 MiB for default text view
	maxFSSliceScanBytes = 8 << 20  // 8 MiB when slicing explicit line ranges
	maxFSRawBytes       = 25 << 20 // 25 MiB for raw image/asset serving
	maxMarkdownRawBytes = 512 << 10
	maxSearchDepth      = 5
	defaultSearchLimit  = 80
	maxSearchLimit      = 200
)

// BrowseRoot describes one configured workspace root directory exposed in the Files tab.
type BrowseRoot struct {
	Name string `json:"name"`
	Path string `json:"path"`
}

// GitProjectInfo summarizes the git repository enclosing or matching a browsed path.
type GitProjectInfo struct {
	RepoPath       string `json:"repoPath"`
	RepoName       string `json:"repoName"`
	DisplayName    string `json:"displayName"`
	Branch         string `json:"branch"`
	HeadSHA        string `json:"headSha"`
	ShortHead      string `json:"shortHead"`
	DefaultBaseRef string `json:"defaultBaseRef"`
	CommitCount    int    `json:"commitCount"`
	DirtyCount     int    `json:"dirtyCount"`
	IsWorktree     bool   `json:"isWorktree,omitempty"`
	Unborn         bool   `json:"unborn,omitempty"`
	ReviewID       string `json:"reviewId,omitempty"`
	Registered     bool   `json:"registered,omitempty"`
	HasReadme      string `json:"hasReadme,omitempty"`
}

// FSEntry is one row in a directory listing or filesystem search result.
type FSEntry struct {
	Name         string `json:"name"`
	Path         string `json:"path"`
	RelativePath string `json:"relativePath,omitempty"`
	Kind         string `json:"kind"` // "dir" or "file"
	IsSymlink    bool   `json:"isSymlink,omitempty"`
	SizeBytes    int64  `json:"sizeBytes,omitempty"`
	ModifiedAt   string `json:"modifiedAt,omitempty"`
	Hidden       bool   `json:"hidden,omitempty"`
	Language     string `json:"language,omitempty"`
	IsImage      bool   `json:"isImage,omitempty"`
	IsMarkdown   bool   `json:"isMarkdown,omitempty"`
	IsGitRepo    bool   `json:"isGitRepo,omitempty"`
	GitBranch    string `json:"gitBranch,omitempty"`
	GitWorktree  bool   `json:"gitWorktree,omitempty"`
	ReviewID     string `json:"reviewId,omitempty"`
	Registered   bool   `json:"registered,omitempty"`
}

// DirectoryListing is returned by GET /v1/fs/list.
type DirectoryListing struct {
	Roots            []BrowseRoot    `json:"roots"`
	RootPath         string          `json:"rootPath"`
	Path             string          `json:"path"`
	ParentPath       string          `json:"parentPath,omitempty"`
	RelativePath     string          `json:"relativePath"`
	GitProject       *GitProjectInfo `json:"gitProject,omitempty"`
	IsGitProjectRoot bool            `json:"isGitProjectRoot,omitempty"`
	Entries          []FSEntry       `json:"entries"`
	TotalEntries     int             `json:"totalEntries"`
	Truncated        bool            `json:"truncated,omitempty"`
}

// FSFileContent is returned by GET /v1/fs/file.
type FSFileContent struct {
	Path         string          `json:"path"`
	Name         string          `json:"name"`
	RelativePath string          `json:"relativePath"`
	Language     string          `json:"language"`
	MimeType     string          `json:"mimeType"`
	SizeBytes    int64           `json:"sizeBytes"`
	ModifiedAt   string          `json:"modifiedAt"`
	IsBinary     bool            `json:"isBinary,omitempty"`
	IsImage      bool            `json:"isImage,omitempty"`
	IsMarkdown   bool            `json:"isMarkdown,omitempty"`
	Truncated    bool            `json:"truncated,omitempty"`
	TotalLines   int             `json:"totalLines"`
	StartLine    int             `json:"startLine,omitempty"`
	EndLine      int             `json:"endLine,omitempty"`
	Lines        []diff.Line     `json:"lines"`
	RawText      string          `json:"rawText,omitempty"`
	GitProject   *GitProjectInfo `json:"gitProject,omitempty"`
	RepoRelPath  string          `json:"repoRelPath,omitempty"`
}

// FSSearchResponse is returned by GET /v1/fs/search.
type FSSearchResponse struct {
	RootPath  string    `json:"rootPath"`
	Query     string    `json:"query"`
	Results   []FSEntry `json:"results"`
	Truncated bool      `json:"truncated,omitempty"`
}

func (m *Manager) effectiveBrowseRoots() []BrowseRoot {
	seen := make(map[string]bool)
	out := make([]BrowseRoot, 0, len(m.ScanRoots))
	for _, raw := range m.ScanRoots {
		trimmed := strings.TrimSpace(raw)
		if trimmed == "" {
			continue
		}
		abs, err := filepath.Abs(trimmed)
		if err != nil {
			continue
		}
		clean := filepath.Clean(abs)
		if seen[clean] || m.isSensitiveResolved(clean) || m.isInsideStateDir(clean) {
			continue
		}
		fi, err := os.Stat(clean)
		if err != nil || !fi.IsDir() {
			continue
		}
		seen[clean] = true
		name := filepath.Base(clean)
		if name == "" || name == string(filepath.Separator) {
			name = clean
		}
		out = append(out, BrowseRoot{
			Name: name,
			Path: clean,
		})
	}
	return out
}

func hasDotGitComponent(p string) bool {
	cleaned := filepath.ToSlash(filepath.Clean(p))
	for _, seg := range strings.Split(cleaned, "/") {
		if seg == ".git" {
			return true
		}
	}
	return false
}

func isSameOrWithinDir(parent, child string) bool {
	if parent == "" || child == "" {
		return false
	}
	cp := filepath.Clean(parent)
	cc := filepath.Clean(child)
	return cp == cc || isWithinDir(cp, cc)
}

func (m *Manager) matchScanRoot(target string, resolveRoots bool, roots []BrowseRoot) string {
	for _, r := range roots {
		rp := r.Path
		if resolveRoots {
			rp = resolvePathBestEffort(rp)
		}
		if isSameOrWithinDir(rp, target) {
			return r.Path
		}
	}
	return ""
}

// resolveAllowedFSPath validates that rawPath exists and stays strictly within configured ScanRoots
// both lexically and after symlink resolution, and is neither sensitive, inside StateDir, nor inside .git.
func (m *Manager) resolveAllowedFSPath(rawPath string) (cleanPath string, rootPath string, roots []BrowseRoot, err error) {
	roots = m.effectiveBrowseRoots()
	if len(roots) == 0 {
		return "", "", nil, ErrFSPathNotAllowed
	}

	trimmed := strings.TrimSpace(rawPath)
	if trimmed == "" {
		return roots[0].Path, roots[0].Path, roots, nil
	}

	abs, err := filepath.Abs(trimmed)
	if err != nil {
		return "", "", roots, ErrFSPathNotAllowed
	}
	clean := filepath.Clean(abs)

	if hasDotGitComponent(clean) {
		return "", "", roots, ErrFSPathNotAllowed
	}
	if m.isSensitiveResolved(clean) {
		return "", "", roots, ErrSensitiveRefused
	}
	if m.isInsideStateDir(clean) {
		return "", "", roots, ErrFSPathNotAllowed
	}

	matchedRoot := m.matchScanRoot(clean, false, roots)
	if matchedRoot == "" {
		return "", "", roots, ErrFSPathNotAllowed
	}

	if _, statErr := os.Stat(clean); statErr != nil {
		if os.IsNotExist(statErr) {
			return "", "", roots, ErrFSNotFound
		}
		return "", "", roots, statErr
	}

	resolved, evalErr := filepath.EvalSymlinks(clean)
	if evalErr != nil {
		if os.IsNotExist(evalErr) {
			return "", "", roots, ErrFSNotFound
		}
		return "", "", roots, evalErr
	}
	resolved = filepath.Clean(resolved)
	if hasDotGitComponent(resolved) {
		return "", "", roots, ErrFSPathNotAllowed
	}
	if m.isSensitiveResolved(resolved) {
		return "", "", roots, ErrSensitiveRefused
	}
	if m.isInsideStateDir(resolved) {
		return "", "", roots, ErrFSPathNotAllowed
	}
	if m.matchScanRoot(resolved, true, roots) == "" {
		return "", "", roots, ErrFSPathNotAllowed
	}

	return clean, matchedRoot, roots, nil
}

func (m *Manager) registeredReviewsByID() map[string]RegisteredReview {
	m.mu.Lock()
	registered, _ := m.loadInboxLocked()
	m.mu.Unlock()

	out := make(map[string]RegisteredReview, len(registered))
	for _, r := range registered {
		out[r.ID] = r
	}
	return out
}

func (m *Manager) findEnclosingGitRepo(path, rootPath string) string {
	cur := filepath.Clean(path)
	root := filepath.Clean(rootPath)
	for {
		if isGitRepoDir(cur) {
			return cur
		}
		if cur == root {
			return ""
		}
		parent := filepath.Dir(cur)
		if parent == cur || !isSameOrWithinDir(root, parent) {
			return ""
		}
		cur = parent
	}
}

// detectUpstreamMergeBase finds a merge-base against standard remote/default branches without
// falling back to synthetic ~5/~1 offsets, so local-only repos on their default branch report 0 ahead.
func detectUpstreamMergeBase(ctx context.Context, repoPath, branch string) string {
	return detectUpstreamMergeBaseFromRefs(ctx, repoPath, branch, "", inspectStandardRefs(ctx, repoPath))
}

func (m *Manager) inspectGitProject(ctx context.Context, repoRoot string, regByID map[string]RegisteredReview) *GitProjectInfo {
	clean := filepath.Clean(repoRoot)
	isWorktree := isGitWorktreeDir(clean)
	displayName := m.relativeDisplayName(clean)
	readme := detectReadmeRelPath(clean)

	gitCtx, cancel := context.WithTimeout(ctx, 2*time.Second)
	defer cancel()

	branch := readGitHeadBranch(clean)
	refs := inspectStandardRefs(gitCtx, clean)

	var headSHA string
	if branch == "main" || branch == "master" {
		if info, ok := refs["refs/heads/"+branch]; ok && info.objectName != "" {
			headSHA = info.objectName
		}
	}
	if headSHA == "" {
		var err error
		headSHA, err = gitOut(gitCtx, clean, "rev-parse", "--verify", "HEAD^{commit}")
		if err != nil || headSHA == "" {
			fastBranch := readGitBranchFast(clean)
			if fastBranch == "" {
				fastBranch = "main"
			}
			return &GitProjectInfo{
				RepoPath:       clean,
				RepoName:       filepath.Base(clean),
				DisplayName:    displayName,
				Branch:         fastBranch,
				DefaultBaseRef: fastBranch,
				IsWorktree:     isWorktree,
				Unborn:         true,
				HasReadme:      readme,
			}
		}
	}

	shortHead := headSHA
	if len(shortHead) > 10 {
		shortHead = shortHead[:10]
	}
	if branch == "" {
		var err error
		branch, err = gitOut(gitCtx, clean, "rev-parse", "--abbrev-ref", "HEAD")
		if err != nil || branch == "" {
			branch = "HEAD"
		}
	}
	defaultBase := detectDefaultBaseRefFromRefs(refs, branch)
	reviewID := StableReviewID(clean, branch)
	regEntry, isReg := regByID[reviewID]

	compareBase := ""
	if isReg && strings.TrimSpace(regEntry.BaseRef) != "" {
		compareBase = strings.TrimSpace(regEntry.BaseRef)
	} else {
		compareBase = detectUpstreamMergeBaseFromRefs(gitCtx, clean, branch, headSHA, refs)
	}

	commitCount := 0
	if compareBase != "" && compareBase != headSHA {
		if rawCount, err := gitOut(gitCtx, clean, "rev-list", "--count", compareBase+".."+branch); err == nil {
			if n, convErr := strconv.Atoi(strings.TrimSpace(rawCount)); convErr == nil {
				commitCount = n
			}
		}
	}

	// Best-effort quick dirty count (tracked changes only, strict 350ms timeout so huge repos stay instant).
	dirtyCount := 0
	dirtyCtx, dirtyCancel := context.WithTimeout(ctx, 350*time.Millisecond)
	if out, err := gitOut(dirtyCtx, clean, "status", "--porcelain=v1", "-uno"); err == nil && out != "" {
		for _, line := range strings.Split(out, "\n") {
			if strings.TrimSpace(line) != "" {
				dirtyCount++
			}
		}
	}
	dirtyCancel()

	return &GitProjectInfo{
		RepoPath:       clean,
		RepoName:       filepath.Base(clean),
		DisplayName:    displayName,
		Branch:         branch,
		HeadSHA:        headSHA,
		ShortHead:      shortHead,
		DefaultBaseRef: defaultBase,
		CommitCount:    commitCount,
		DirtyCount:     dirtyCount,
		IsWorktree:     isWorktree,
		ReviewID:       reviewID,
		Registered:     isReg,
		HasReadme:      readme,
	}
}

func detectReadmeRelPath(dir string) string {
	candidates := []string{"README.md", "readme.md", "README.MD", "README", "README.txt", "README.rst"}
	for _, name := range candidates {
		if fi, err := os.Stat(filepath.Join(dir, name)); err == nil && !fi.IsDir() {
			return name
		}
	}
	return ""
}

// ListDirectory lists entries in rawPath (defaulting to the first configured ScanRoot when empty).
func (m *Manager) ListDirectory(ctx context.Context, rawPath string, showHidden bool) (*DirectoryListing, error) {
	clean, rootPath, roots, err := m.resolveAllowedFSPath(rawPath)
	if err != nil {
		return nil, err
	}
	fi, err := os.Stat(clean)
	if err != nil {
		if os.IsNotExist(err) {
			return nil, ErrFSNotFound
		}
		return nil, err
	}
	if !fi.IsDir() {
		return nil, ErrFSNotDirectory
	}

	dents, err := os.ReadDir(clean)
	if err != nil {
		return nil, err
	}

	regByID := m.registeredReviewsByID()
	entries := make([]FSEntry, 0, len(dents))

	for _, de := range dents {
		name := de.Name()
		if name == ".git" {
			continue
		}
		hidden := strings.HasPrefix(name, ".")
		if hidden && !showHidden {
			continue
		}

		entryPath := filepath.Clean(filepath.Join(clean, name))
		if m.isSensitiveResolved(entryPath) || m.isInsideStateDir(entryPath) {
			continue
		}

		isSymlink := de.Type()&os.ModeSymlink != 0
		var info os.FileInfo
		if !isSymlink {
			st, stErr := de.Info()
			if stErr != nil {
				continue
			}
			if st.Mode()&os.ModeSymlink != 0 {
				isSymlink = true
			} else {
				info = st
			}
		}
		if isSymlink {
			resolved, evalErr := filepath.EvalSymlinks(entryPath)
			if evalErr != nil {
				continue
			}
			resolved = filepath.Clean(resolved)
			if hasDotGitComponent(resolved) || m.isSensitiveResolved(resolved) || m.isInsideStateDir(resolved) {
				continue
			}
			if m.matchScanRoot(resolved, true, roots) == "" {
				continue
			}
			st, stErr := os.Stat(entryPath)
			if stErr != nil {
				continue
			}
			info = st
		}

		relPath := relativeSlash(rootPath, entryPath)
		modAt := info.ModTime().UTC().Format(time.RFC3339)

		if info.IsDir() {
			isGit := isGitRepoDir(entryPath)
			var gitBranch, reviewID string
			var gitWorktree, isReg bool
			if isGit {
				gitBranch = readGitBranchFast(entryPath)
				gitWorktree = isGitWorktreeDir(entryPath)
				if gitBranch != "" {
					branchKey := gitBranch
					if strings.HasPrefix(gitBranch, "HEAD (") {
						branchKey = "HEAD"
					}
					reviewID = StableReviewID(entryPath, branchKey)
					_, isReg = regByID[reviewID]
				}
			}
			entries = append(entries, FSEntry{
				Name:         name,
				Path:         entryPath,
				RelativePath: relPath,
				Kind:         "dir",
				IsSymlink:    isSymlink,
				ModifiedAt:   modAt,
				Hidden:       hidden,
				IsGitRepo:    isGit,
				GitBranch:    gitBranch,
				GitWorktree:  gitWorktree,
				ReviewID:     reviewID,
				Registered:   isReg,
			})
			continue
		}

		if !info.Mode().IsRegular() {
			continue
		}

		isImg := isImageFilename(name)
		isMD := isMarkdownFilename(name)
		lang := detectFileLanguage(name, isImg)
		entries = append(entries, FSEntry{
			Name:         name,
			Path:         entryPath,
			RelativePath: relPath,
			Kind:         "file",
			IsSymlink:    isSymlink,
			SizeBytes:    info.Size(),
			ModifiedAt:   modAt,
			Hidden:       hidden,
			Language:     lang,
			IsImage:      isImg,
			IsMarkdown:   isMD,
		})
	}

	sort.Slice(entries, func(i, j int) bool {
		if entries[i].Kind != entries[j].Kind {
			return entries[i].Kind == "dir"
		}
		li := strings.ToLower(entries[i].Name)
		lj := strings.ToLower(entries[j].Name)
		if li != lj {
			return li < lj
		}
		return entries[i].Name < entries[j].Name
	})

	totalEntries := len(entries)
	truncated := false
	if len(entries) > maxDirEntries {
		entries = entries[:maxDirEntries]
		truncated = true
	}

	parentPath := ""
	if clean != rootPath {
		parent := filepath.Dir(clean)
		if isSameOrWithinDir(rootPath, parent) {
			parentPath = parent
		}
	}

	var gitProject *GitProjectInfo
	isGitRoot := false
	if repoRoot := m.findEnclosingGitRepo(clean, rootPath); repoRoot != "" {
		gitProject = m.inspectGitProject(ctx, repoRoot, regByID)
		isGitRoot = (repoRoot == clean)
	}

	return &DirectoryListing{
		Roots:            roots,
		RootPath:         rootPath,
		Path:             clean,
		ParentPath:       parentPath,
		RelativePath:     relativeSlash(rootPath, clean),
		GitProject:       gitProject,
		IsGitProjectRoot: isGitRoot,
		Entries:          entries,
		TotalEntries:     totalEntries,
		Truncated:        truncated,
	}, nil
}

// ReadFSFile reads a working-tree file directly from disk with Chroma syntax highlighting.
// Supports optional 1-based inclusive line slicing via startLine/endLine.
func (m *Manager) ReadFSFile(ctx context.Context, rawPath string, startLine, endLine int) (*FSFileContent, error) {
	if startLine < 0 || endLine < 0 {
		return nil, fmt.Errorf("invalid line range: start=%d end=%d", startLine, endLine)
	}
	if startLine > 0 && endLine > 0 && endLine < startLine {
		return nil, fmt.Errorf("invalid line range: end (%d) < start (%d)", endLine, startLine)
	}

	clean, rootPath, _, err := m.resolveAllowedFSPath(rawPath)
	if err != nil {
		return nil, err
	}
	fi, err := os.Stat(clean)
	if err != nil {
		if os.IsNotExist(err) {
			return nil, ErrFSNotFound
		}
		return nil, err
	}
	if fi.IsDir() || !fi.Mode().IsRegular() {
		return nil, ErrFSNotRegularFile
	}

	name := filepath.Base(clean)
	relPath := relativeSlash(rootPath, clean)
	modAt := fi.ModTime().UTC().Format(time.RFC3339)
	isImg := isImageFilename(name)
	isMD := isMarkdownFilename(name)
	lang := detectFileLanguage(name, isImg)

	var gitProject *GitProjectInfo
	repoRelPath := ""
	if repoRoot := m.findEnclosingGitRepo(filepath.Dir(clean), rootPath); repoRoot != "" {
		regByID := m.registeredReviewsByID()
		gitProject = m.inspectGitProject(ctx, repoRoot, regByID)
		repoRelPath = relativeSlash(repoRoot, clean)
	}

	if isImg {
		mimeType := detectMimeType(name, nil)
		return &FSFileContent{
			Path:         clean,
			Name:         name,
			RelativePath: relPath,
			Language:     lang,
			MimeType:     mimeType,
			SizeBytes:    fi.Size(),
			ModifiedAt:   modAt,
			IsBinary:     true,
			IsImage:      true,
			IsMarkdown:   false,
			TotalLines:   0,
			Lines:        []diff.Line{},
			GitProject:   gitProject,
			RepoRelPath:  repoRelPath,
		}, nil
	}

	readCap := int64(maxFSReadBytes)
	if startLine > 0 || endLine > 0 {
		readCap = int64(maxFSSliceScanBytes)
	}

	f, err := os.Open(clean)
	if err != nil {
		return nil, err
	}
	defer f.Close()

	limited, err := io.ReadAll(io.LimitReader(f, readCap+1))
	if err != nil {
		return nil, err
	}
	bytesTruncated := int64(len(limited)) > readCap
	if bytesTruncated {
		limited = trimTrailingPartialUTF8(limited[:readCap])
	}

	mimeType := detectMimeType(name, limited)
	if isBinaryPayload(limited) {
		return &FSFileContent{
			Path:         clean,
			Name:         name,
			RelativePath: relPath,
			Language:     lang,
			MimeType:     mimeType,
			SizeBytes:    fi.Size(),
			ModifiedAt:   modAt,
			IsBinary:     true,
			IsImage:      strings.HasPrefix(mimeType, "image/"),
			IsMarkdown:   false,
			TotalLines:   0,
			Lines:        []diff.Line{},
			GitProject:   gitProject,
			RepoRelPath:  repoRelPath,
		}, nil
	}

	text := string(limited)
	rawLines := strings.Split(text, "\n")
	if !bytesTruncated && len(rawLines) > 0 && rawLines[len(rawLines)-1] == "" {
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
	} else if totalLines > defaultMaxFileLines {
		effEnd = defaultMaxFileLines
	}

	truncated := bytesTruncated || effEnd < totalLines

	if totalLines == 0 || effStart > totalLines || effEnd < effStart {
		return &FSFileContent{
			Path:         clean,
			Name:         name,
			RelativePath: relPath,
			Language:     lang,
			MimeType:     mimeType,
			SizeBytes:    fi.Size(),
			ModifiedAt:   modAt,
			IsMarkdown:   isMD,
			Truncated:    truncated,
			TotalLines:   totalLines,
			Lines:        []diff.Line{},
			RawText:      markdownRawText(isMD, truncated, text),
			GitProject:   gitProject,
			RepoRelPath:  repoRelPath,
		}, nil
	}

	count := effEnd - effStart + 1
	sliceTexts := make([]string, count)
	lines := make([]diff.Line, count)
	for i := 0; i < count; i++ {
		lineText := strings.TrimRight(rawLines[effStart-1+i], "\r")
		sliceTexts[i] = lineText
		lineNo := effStart + i
		lines[i] = diff.Line{
			Kind:  "context",
			OldNo: lineNo,
			NewNo: lineNo,
			Text:  lineText,
		}
	}

	if spansByLine := diff.HighlightLines(name, "", sliceTexts); len(spansByLine) == count {
		for i := range lines {
			if len(spansByLine[i]) > 0 {
				lines[i].Spans = spansByLine[i]
			}
		}
	}

	return &FSFileContent{
		Path:         clean,
		Name:         name,
		RelativePath: relPath,
		Language:     lang,
		MimeType:     mimeType,
		SizeBytes:    fi.Size(),
		ModifiedAt:   modAt,
		IsMarkdown:   isMD,
		Truncated:    truncated,
		TotalLines:   totalLines,
		StartLine:    effStart,
		EndLine:      effEnd,
		Lines:        lines,
		RawText:      markdownRawText(isMD, truncated, text),
		GitProject:   gitProject,
		RepoRelPath:  repoRelPath,
	}, nil
}

// ReadFSRawFile reads raw bytes of an allowed regular file (bounded to maxFSRawBytes).
func (m *Manager) ReadFSRawFile(ctx context.Context, rawPath string) ([]byte, string, string, error) {
	_ = ctx
	clean, _, _, err := m.resolveAllowedFSPath(rawPath)
	if err != nil {
		return nil, "", "", err
	}
	fi, err := os.Stat(clean)
	if err != nil {
		if os.IsNotExist(err) {
			return nil, "", "", ErrFSNotFound
		}
		return nil, "", "", err
	}
	if fi.IsDir() || !fi.Mode().IsRegular() {
		return nil, "", "", ErrFSNotRegularFile
	}
	if fi.Size() > maxFSRawBytes {
		return nil, "", "", ErrFSFileTooLarge
	}
	f, err := os.Open(clean)
	if err != nil {
		return nil, "", "", err
	}
	defer f.Close()
	data, err := io.ReadAll(io.LimitReader(f, maxFSRawBytes+1))
	if err != nil {
		return nil, "", "", err
	}
	if int64(len(data)) > maxFSRawBytes {
		return nil, "", "", ErrFSFileTooLarge
	}
	name := filepath.Base(clean)
	return data, detectMimeType(name, data), name, nil
}

// SearchFS recursively searches files, folders, and git repositories beneath rawRootPath.
func (m *Manager) SearchFS(ctx context.Context, rawRootPath, query string, showHidden bool, limit int) (*FSSearchResponse, error) {
	cleanRoot, scanRoot, roots, err := m.resolveAllowedFSPath(rawRootPath)
	if err != nil {
		return nil, err
	}
	fi, err := os.Stat(cleanRoot)
	if err != nil {
		if os.IsNotExist(err) {
			return nil, ErrFSNotFound
		}
		return nil, err
	}
	if !fi.IsDir() {
		return nil, ErrFSNotDirectory
	}

	q := strings.TrimSpace(query)
	if limit <= 0 {
		limit = defaultSearchLimit
	}
	if limit > maxSearchLimit {
		limit = maxSearchLimit
	}
	if q == "" {
		return &FSSearchResponse{
			RootPath: cleanRoot,
			Query:    "",
			Results:  []FSEntry{},
		}, nil
	}

	qLower := strings.ToLower(q)
	regByID := m.registeredReviewsByID()
	searchCtx, cancel := context.WithTimeout(ctx, 1500*time.Millisecond)
	defer cancel()

	type scoredEntry struct {
		entry FSEntry
		score int
	}
	var matches []scoredEntry
	truncated := false

	skipDirNames := map[string]bool{
		".git":         true,
		"node_modules": true,
		"target":       true,
		".build":       true,
		"DerivedData":  true,
		".direnv":      true,
		"__pycache__":  true,
		".venv":        true,
		".cache":       true,
		"vendor":       true,
	}

	type walkNode struct {
		dir   string
		depth int
	}
	queue := []walkNode{{dir: cleanRoot, depth: 0}}
	visitedDirs := 0
	const maxVisitedDirs = 1200

	for len(queue) > 0 {
		if searchCtx.Err() != nil {
			truncated = true
			break
		}
		cur := queue[0]
		queue = queue[1:]
		visitedDirs++
		if visitedDirs > maxVisitedDirs {
			truncated = true
			break
		}

		dents, err := os.ReadDir(cur.dir)
		if err != nil {
			continue
		}
		for _, de := range dents {
			name := de.Name()
			if name == ".git" {
				continue
			}
			hidden := strings.HasPrefix(name, ".")
			if hidden && !showHidden {
				continue
			}
			entryPath := filepath.Clean(filepath.Join(cur.dir, name))
			if m.isSensitiveResolved(entryPath) || m.isInsideStateDir(entryPath) {
				continue
			}
			isSymlink := de.Type()&os.ModeSymlink != 0
			var info os.FileInfo
			if !isSymlink {
				st, stErr := de.Info()
				if stErr != nil {
					continue
				}
				if st.Mode()&os.ModeSymlink != 0 {
					isSymlink = true
				} else {
					info = st
				}
			}
			if isSymlink {
				// Avoid symlink loops and escapes during recursive search.
				resolved, evalErr := filepath.EvalSymlinks(entryPath)
				if evalErr != nil {
					continue
				}
				resolved = filepath.Clean(resolved)
				if hasDotGitComponent(resolved) || m.isSensitiveResolved(resolved) || m.isInsideStateDir(resolved) {
					continue
				}
				if m.matchScanRoot(resolved, true, roots) == "" {
					continue
				}
				st, stErr := os.Stat(entryPath)
				if stErr != nil {
					continue
				}
				info = st
			}

			relFromSearchRoot := relativeSlash(cleanRoot, entryPath)
			relFromScanRoot := relativeSlash(scanRoot, entryPath)
			nameLower := strings.ToLower(name)
			relLower := strings.ToLower(relFromSearchRoot)

			isDir := info.IsDir()
			isGit := false
			gitBranch := ""
			gitWorktree := false
			reviewID := ""
			isReg := false

			if isDir {
				isGit = isGitRepoDir(entryPath)
				if isGit {
					gitBranch = readGitBranchFast(entryPath)
					gitWorktree = isGitWorktreeDir(entryPath)
					if gitBranch != "" {
						branchKey := gitBranch
						if strings.HasPrefix(gitBranch, "HEAD (") {
							branchKey = "HEAD"
						}
						reviewID = StableReviewID(entryPath, branchKey)
						_, isReg = regByID[reviewID]
					}
				}
				if !isSymlink && !skipDirNames[name] && cur.depth+1 < maxSearchDepth {
					queue = append(queue, walkNode{dir: entryPath, depth: cur.depth + 1})
				}
			} else if !info.Mode().IsRegular() {
				continue
			}

			branchLower := strings.ToLower(gitBranch)
			score := 0
			switch {
			case nameLower == qLower:
				score = 100
			case strings.HasPrefix(nameLower, qLower):
				score = 80
			case strings.Contains(nameLower, qLower):
				score = 60
			case isGit && branchLower != "" && strings.Contains(branchLower, qLower):
				score = 55
			case strings.Contains(relLower, qLower):
				score = 35
			}

			if score > 0 {
				if isGit {
					score += 20
				} else if isDir {
					score += 5
				}
				score -= cur.depth * 3

				isImg := !isDir && isImageFilename(name)
				isMD := !isDir && isMarkdownFilename(name)
				lang := ""
				if !isDir {
					lang = detectFileLanguage(name, isImg)
				}
				kind := "file"
				sizeBytes := info.Size()
				if isDir {
					kind = "dir"
					sizeBytes = 0
				}
				matches = append(matches, scoredEntry{
					entry: FSEntry{
						Name:         name,
						Path:         entryPath,
						RelativePath: relFromScanRoot,
						Kind:         kind,
						IsSymlink:    isSymlink,
						SizeBytes:    sizeBytes,
						ModifiedAt:   info.ModTime().UTC().Format(time.RFC3339),
						Hidden:       hidden,
						Language:     lang,
						IsImage:      isImg,
						IsMarkdown:   isMD,
						IsGitRepo:    isGit,
						GitBranch:    gitBranch,
						GitWorktree:  gitWorktree,
						ReviewID:     reviewID,
						Registered:   isReg,
					},
					score: score,
				})
				if len(matches) >= limit*4 {
					truncated = true
					break
				}
			}
		}
		if truncated && len(matches) >= limit*4 {
			break
		}
	}

	sort.Slice(matches, func(i, j int) bool {
		if matches[i].score != matches[j].score {
			return matches[i].score > matches[j].score
		}
		if matches[i].entry.IsGitRepo != matches[j].entry.IsGitRepo {
			return matches[i].entry.IsGitRepo
		}
		if matches[i].entry.Kind != matches[j].entry.Kind {
			return matches[i].entry.Kind == "dir"
		}
		return strings.ToLower(matches[i].entry.RelativePath) < strings.ToLower(matches[j].entry.RelativePath)
	})

	if len(matches) > limit {
		matches = matches[:limit]
		truncated = true
	}
	results := make([]FSEntry, 0, len(matches))
	for _, item := range matches {
		results = append(results, item.entry)
	}
	return &FSSearchResponse{
		RootPath:  cleanRoot,
		Query:     q,
		Results:   results,
		Truncated: truncated,
	}, nil
}

func relativeSlash(base, target string) string {
	if filepath.Clean(base) == filepath.Clean(target) {
		return ""
	}
	rel, err := filepath.Rel(base, target)
	if err != nil || rel == "." {
		return ""
	}
	return filepath.ToSlash(rel)
}

func isImageFilename(name string) bool {
	switch strings.ToLower(filepath.Ext(name)) {
	case ".png", ".jpg", ".jpeg", ".gif", ".webp", ".heic", ".bmp", ".tiff", ".tif", ".ico":
		return true
	default:
		return false
	}
}

func isMarkdownFilename(name string) bool {
	switch strings.ToLower(filepath.Ext(name)) {
	case ".md", ".markdown", ".mdx":
		return true
	default:
		return false
	}
}

func detectFileLanguage(name string, isImg bool) string {
	if isImg {
		return "image"
	}
	if lexer := diff.ResolveLexer(name, ""); lexer != nil {
		return strings.ToLower(lexer.Config().Name)
	}
	ext := strings.TrimPrefix(strings.ToLower(filepath.Ext(name)), ".")
	if ext != "" {
		return ext
	}
	return "text"
}

func detectMimeType(name string, sample []byte) string {
	if ext := filepath.Ext(name); ext != "" {
		if t := mime.TypeByExtension(strings.ToLower(ext)); t != "" {
			return t
		}
	}
	if len(sample) > 0 {
		head := sample
		if len(head) > 512 {
			head = head[:512]
		}
		return http.DetectContentType(head)
	}
	return "application/octet-stream"
}

func isBinaryPayload(data []byte) bool {
	if len(data) == 0 {
		return false
	}
	sample := data
	if len(sample) > 8192 {
		sample = sample[:8192]
	}
	if bytes.IndexByte(sample, 0) >= 0 {
		return true
	}
	// Trim up to 3 trailing bytes in case sample cut mid-UTF-8 rune.
	check := sample
	for trim := 0; trim < 3 && len(check) > 0 && !utf8.Valid(check); trim++ {
		if utf8.RuneStart(check[len(check)-1]) {
			check = check[:len(check)-1]
			break
		}
		check = check[:len(check)-1]
	}
	if !utf8.Valid(check) {
		return true
	}
	// Count non-whitespace control bytes.
	control := 0
	for _, b := range check {
		if b < 0x20 && b != '\t' && b != '\n' && b != '\r' && b != '\f' {
			control++
		}
	}
	return len(check) > 0 && control*10 > len(check)
}

func trimTrailingPartialUTF8(b []byte) []byte {
	for trim := 0; trim < 3 && len(b) > 0 && !utf8.Valid(b); trim++ {
		if utf8.RuneStart(b[len(b)-1]) {
			return b[:len(b)-1]
		}
		b = b[:len(b)-1]
	}
	return b
}

func markdownRawText(isMD, truncated bool, text string) string {
	if !isMD || truncated || len(text) > maxMarkdownRawBytes {
		return ""
	}
	return text
}
