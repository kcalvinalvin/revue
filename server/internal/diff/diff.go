package diff

import (
	"bufio"
	"bytes"
	"context"
	"fmt"
	"os"
	"os/exec"
	"strconv"
	"strings"
)

// ReviewFixture is the immutable Stage 1 wire and fixture representation of a commit range.
type ReviewFixture struct {
	SchemaVersion int      `json:"schemaVersion"`
	RepoName      string   `json:"repoName"`
	BaseSHA       string   `json:"baseSha"`
	HeadSHA       string   `json:"headSha"`
	Commits       []Commit `json:"commits"`
}

// Commit holds one commit's metadata and unified diff files.
type Commit struct {
	SHA        string `json:"sha"`
	ShortSHA   string `json:"shortSha"`
	Subject    string `json:"subject"`
	Body       string `json:"body"`
	Author     string `json:"author"`
	AuthoredAt string `json:"authoredAt"`
	Files      []File `json:"files"`
}

// File holds one changed file inside a commit.
type File struct {
	Path      string   `json:"path"`
	OldPath   string   `json:"oldPath,omitempty"`
	Change    string   `json:"change"` // modified, added, deleted, renamed, copied
	Language  string   `json:"language"`
	Notes     []string `json:"notes,omitempty"`
	Added     int      `json:"added"`
	Deleted   int      `json:"deleted"`
	Hunks     []Hunk   `json:"hunks"`
}

// Hunk is one unified diff hunk with exact old/new start positions and lines.
type Hunk struct {
	OldStart int    `json:"oldStart"`
	OldCount int    `json:"oldCount"`
	NewStart int    `json:"newStart"`
	NewCount int    `json:"newCount"`
	Section  string `json:"section,omitempty"`
	Lines    []Line `json:"lines"`
}

// Line is one line inside a hunk with exact old/new line numbers and syntax spans.
type Line struct {
	Kind   string  `json:"kind"` // context, add, del, no_newline
	OldNo  int     `json:"oldNo,omitempty"`
	NewNo  int     `json:"newNo,omitempty"`
	Text   string  `json:"text"`
	Spans  []Span  `json:"spans,omitempty"`
}

// Span is a syntax/token span measured in UTF-16/rune-safe character offsets [Start, End)
// within Line.Text (measured in Unicode scalar values / runes; Swift String.UnicodeScalarView aligns 1:1).
type Span struct {
	Start      int    `json:"start"`
	End        int    `json:"end"`
	Kind       string `json:"kind"` // keyword, type, func, ident, string, number, comment, operator, punct, plain
	Answerable bool   `json:"answerable,omitempty"`
}

// runGit invokes git with every formatting/config option pinned so user gitconfig cannot affect output.
func runGit(ctx context.Context, repoDir string, args ...string) ([]byte, error) {
	fullArgs := append([]string{
		"-C", repoDir,
		"-c", "core.quotepath=false",
		"-c", "color.ui=never",
		"-c", "diff.mnemonicPrefix=false",
		"-c", "diff.noprefix=false",
		"-c", "diff.renames=true",
		"-c", "diff.algorithm=histogram",
	}, args...)

	cmd := exec.CommandContext(ctx, "git", fullArgs...)
	cmd.Env = cleanGitEnv()
	var stdout, stderr bytes.Buffer
	cmd.Stdout = &stdout
	cmd.Stderr = &stderr
	if err := cmd.Run(); err != nil {
		return nil, fmt.Errorf("git %s: %w: %s", strings.Join(args, " "), err, strings.TrimSpace(stderr.String()))
	}
	return stdout.Bytes(), nil
}

func cleanGitEnv() []string {
	env := make([]string, 0, len(os.Environ())+3)
	for _, kv := range os.Environ() {
		if strings.HasPrefix(kv, "GIT_CONFIG") ||
			strings.HasPrefix(kv, "GIT_EXTERNAL_DIFF") ||
			strings.HasPrefix(kv, "GIT_DIFF_OPTS") {
			continue
		}
		env = append(env, kv)
	}
	env = append(env,
		"GIT_CONFIG_NOSYSTEM=1",
		"GIT_CONFIG_GLOBAL=/dev/null",
		"LC_ALL=C",
	)
	return env
}

// ExtractRange builds a ReviewFixture for base..head in chronological order (oldest first).
func ExtractRange(ctx context.Context, repoDir, repoName, baseRef, headRef string) (*ReviewFixture, error) {
	baseOut, err := runGit(ctx, repoDir, "rev-parse", "--verify", baseRef+"^{commit}")
	if err != nil {
		return nil, fmt.Errorf("resolve base %q: %w", baseRef, err)
	}
	headOut, err := runGit(ctx, repoDir, "rev-parse", "--verify", headRef+"^{commit}")
	if err != nil {
		return nil, fmt.Errorf("resolve head %q: %w", headRef, err)
	}
	baseSHA := strings.TrimSpace(string(baseOut))
	headSHA := strings.TrimSpace(string(headOut))

	revOut, err := runGit(ctx, repoDir, "rev-list", "--reverse", baseSHA+".."+headSHA)
	if err != nil {
		return nil, fmt.Errorf("list commits: %w", err)
	}

	rawSHAs := strings.Fields(string(revOut))
	commits := make([]Commit, 0, len(rawSHAs))
	for _, sha := range rawSHAs {
		c, err := extractCommit(ctx, repoDir, sha)
		if err != nil {
			return nil, fmt.Errorf("extract commit %s: %w", sha, err)
		}
		commits = append(commits, c)
	}

	return &ReviewFixture{
		SchemaVersion: 1,
		RepoName:      repoName,
		BaseSHA:       baseSHA,
		HeadSHA:       headSHA,
		Commits:       commits,
	}, nil
}

// ExtractSingleCommit builds a 1-commit ReviewFixture for a single revision (used as a fallback
// when exploring a single-commit root repository with no parent commit).
func ExtractSingleCommit(ctx context.Context, repoDir, repoName, ref string) (*ReviewFixture, error) {
	headOut, err := runGit(ctx, repoDir, "rev-parse", "--verify", ref+"^{commit}")
	if err != nil {
		return nil, fmt.Errorf("resolve head %q: %w", ref, err)
	}
	headSHA := strings.TrimSpace(string(headOut))
	c, err := extractCommit(ctx, repoDir, headSHA)
	if err != nil {
		return nil, fmt.Errorf("extract commit %s: %w", headSHA, err)
	}
	return &ReviewFixture{
		SchemaVersion: 1,
		RepoName:      repoName,
		BaseSHA:       headSHA,
		HeadSHA:       headSHA,
		Commits:       []Commit{c},
	}, nil
}

func extractCommit(ctx context.Context, repoDir, sha string) (Commit, error) {
	metaOut, err := runGit(ctx, repoDir, "show", "-s", "--format=%H%x00%h%x00%an%x00%aI%x00%s%x00%b", sha)
	if err != nil {
		return Commit{}, err
	}
	parts := strings.SplitN(string(metaOut), "\x00", 6)
	if len(parts) != 6 {
		return Commit{}, fmt.Errorf("unexpected commit metadata format for %s", sha)
	}

	patchOut, err := runGit(ctx, repoDir,
		"diff-tree", "--root", "-p", "--no-commit-id",
		"--no-ext-diff", "--no-textconv",
		"--histogram", "-U3", "-M",
		"--src-prefix=a/", "--dst-prefix=b/",
		sha,
	)
	if err != nil {
		return Commit{}, err
	}

	files, err := ParseUnifiedDiff(patchOut)
	if err != nil {
		return Commit{}, err
	}
	for i := range files {
		HighlightFile(&files[i])
	}

	return Commit{
		SHA:        parts[0],
		ShortSHA:   parts[1],
		Author:     parts[2],
		AuthoredAt: parts[3],
		Subject:    strings.TrimRight(parts[4], "\r\n"),
		Body:       strings.TrimSpace(parts[5]),
		Files:      files,
	}, nil
}

// ParseUnifiedDiff parses git unified diff output generated with --src-prefix=a/ --dst-prefix=b/.
func ParseUnifiedDiff(patch []byte) ([]File, error) {
	var files []File
	var curFile *File
	var curHunk *Hunk
	var oldLine, newLine int

	scanner := bufio.NewScanner(bytes.NewReader(patch))
	// Allow very long generated/minified lines up to 16 MiB.
	scanner.Buffer(make([]byte, 64*1024), 16*1024*1024)

	flushFile := func() {
		if curFile == nil {
			return
		}
		if curHunk != nil {
			curFile.Hunks = append(curFile.Hunks, *curHunk)
			curHunk = nil
		}
		files = append(files, *curFile)
		curFile = nil
	}

	for scanner.Scan() {
		raw := scanner.Text()
		if strings.HasPrefix(raw, "diff --git ") {
			flushFile()
			oldP, newP := parseDiffGitHeader(raw)
			curFile = &File{
				Path:   newP,
				Change: "modified",
			}
			if oldP != newP {
				curFile.OldPath = oldP
			}
			continue
		}
		if curFile == nil {
			continue
		}

		// File header metadata before first hunk.
		if curHunk == nil {
			switch {
			case strings.HasPrefix(raw, "new file mode "):
				curFile.Change = "added"
				mode := strings.TrimPrefix(raw, "new file mode ")
				if mode == "120000" {
					curFile.Notes = append(curFile.Notes, "symlink")
				} else if mode == "160000" {
					curFile.Notes = append(curFile.Notes, "submodule")
				}
			case strings.HasPrefix(raw, "deleted file mode "):
				curFile.Change = "deleted"
			case strings.HasPrefix(raw, "old mode "), strings.HasPrefix(raw, "new mode "):
				curFile.Notes = append(curFile.Notes, raw)
			case strings.HasPrefix(raw, "rename from "):
				curFile.Change = "renamed"
				curFile.OldPath = strings.TrimPrefix(raw, "rename from ")
			case strings.HasPrefix(raw, "rename to "):
				curFile.Change = "renamed"
				curFile.Path = strings.TrimPrefix(raw, "rename to ")
			case strings.HasPrefix(raw, "copy from "):
				curFile.Change = "copied"
				curFile.OldPath = strings.TrimPrefix(raw, "copy from ")
			case strings.HasPrefix(raw, "copy to "):
				curFile.Change = "copied"
				curFile.Path = strings.TrimPrefix(raw, "copy to ")
			case strings.HasPrefix(raw, "Binary files ") || raw == "GIT binary patch":
				curFile.Notes = append(curFile.Notes, "binary")
			case strings.HasPrefix(raw, "--- "):
				p := strings.TrimPrefix(raw, "--- ")
				if p != "/dev/null" {
					p = strings.TrimPrefix(p, "a/")
					if curFile.OldPath == "" && p != curFile.Path {
						curFile.OldPath = p
					}
				}
			case strings.HasPrefix(raw, "+++ "):
				p := strings.TrimPrefix(raw, "+++ ")
				if p != "/dev/null" {
					curFile.Path = strings.TrimPrefix(p, "b/")
				}
			case strings.HasPrefix(raw, "@@ "):
				h, err := parseHunkHeader(raw)
				if err != nil {
					return nil, err
				}
				curHunk = &h
				oldLine = h.OldStart
				newLine = h.NewStart
			}
			continue
		}

		// Inside a hunk: another hunk can start at any time.
		if strings.HasPrefix(raw, "@@ ") {
			curFile.Hunks = append(curFile.Hunks, *curHunk)
			h, err := parseHunkHeader(raw)
			if err != nil {
				return nil, err
			}
			curHunk = &h
			oldLine = h.OldStart
			newLine = h.NewStart
			continue
		}

		if len(raw) == 0 {
			// Empty context line if trailing space was stripped.
			curHunk.Lines = append(curHunk.Lines, Line{
				Kind:  "context",
				OldNo: oldLine,
				NewNo: newLine,
				Text:  "",
			})
			oldLine++
			newLine++
			continue
		}

		switch raw[0] {
		case ' ':
			curHunk.Lines = append(curHunk.Lines, Line{
				Kind:  "context",
				OldNo: oldLine,
				NewNo: newLine,
				Text:  raw[1:],
			})
			oldLine++
			newLine++
		case '+':
			curHunk.Lines = append(curHunk.Lines, Line{
				Kind:  "add",
				NewNo: newLine,
				Text:  raw[1:],
			})
			curFile.Added++
			newLine++
		case '-':
			curHunk.Lines = append(curHunk.Lines, Line{
				Kind:  "del",
				OldNo: oldLine,
				Text:  raw[1:],
			})
			curFile.Deleted++
			oldLine++
		case '\\':
			curHunk.Lines = append(curHunk.Lines, Line{
				Kind: "no_newline",
				Text: raw,
			})
		}
	}
	if err := scanner.Err(); err != nil {
		return nil, err
	}
	flushFile()
	return files, nil
}

func parseDiffGitHeader(line string) (string, string) {
	rest := strings.TrimPrefix(line, "diff --git ")
	// Format is: a/<old> b/<new>
	// Split on " b/" from the right if no rename, or find balanced split.
	if strings.HasPrefix(rest, "a/") {
		rest = rest[2:]
		if idx := strings.Index(rest, " b/"); idx >= 0 {
			return rest[:idx], rest[idx+3:]
		}
	}
	fields := strings.Fields(rest)
	if len(fields) >= 2 {
		return strings.TrimPrefix(fields[0], "a/"), strings.TrimPrefix(fields[1], "b/")
	}
	return rest, rest
}

// HunkSections returns the section at the start and end of the requested range
// and each line where it changes. Git selects the diff driver from the blob path.
func HunkSections(ctx context.Context, repoDir, revPath string, raw []byte, start, end int) (map[int]string, error) {
	// A single insertion before each possible hunk start makes Git emit
	// all the headings for this slice in one zero-context diff.
	var marked bytes.Buffer
	n := 0
	for line := range bytes.Lines(raw) {
		n++
		if n >= start && n <= end {
			marked.WriteString("\x00\n")
		}
		marked.Write(line)
	}

	// Keep the temporary blob out of the reviewed repository.
	objects, err := os.MkdirTemp("", "revue-sections-")
	if err != nil {
		return nil, err
	}
	defer os.RemoveAll(objects)
	hash := exec.CommandContext(ctx, "git", "-C", repoDir, "hash-object", "-w", "--stdin")
	hash.Env = append(cleanGitEnv(), "GIT_OBJECT_DIRECTORY="+objects)
	hash.Stdin = &marked
	oid, err := hash.Output()
	if err != nil {
		return nil, err
	}
	cmd := exec.CommandContext(ctx, "git", "-C", repoDir, "diff", "--no-color",
		"--no-ext-diff", "--no-textconv", "--text", "-U0", "--inter-hunk-context=0",
		"--no-indent-heuristic", revPath, strings.TrimSpace(string(oid)), "--")
	cmd.Env = append(cleanGitEnv(), "GIT_ALTERNATE_OBJECT_DIRECTORIES="+objects)
	patch, err := cmd.Output()
	if err != nil {
		return nil, err
	}

	sections := make(map[int]string)
	var previous string
	for line := range bytes.Lines(patch) {
		if !bytes.HasPrefix(line, []byte("@@ ")) {
			continue
		}
		hunk, err := parseHunkHeader(string(line))
		if err != nil {
			return nil, err
		}
		lineNo := hunk.OldStart + 1
		if lineNo == start || lineNo == end || hunk.Section != previous {
			sections[lineNo] = hunk.Section
			previous = hunk.Section
		}
	}
	return sections, nil
}

func parseHunkHeader(line string) (Hunk, error) {
	// Format: @@ -oldStart[,oldCount] +newStart[,newCount] @@[ section]
	rest := strings.TrimPrefix(line, "@@ ")
	endIdx := strings.Index(rest, " @@")
	if endIdx < 0 {
		return Hunk{}, fmt.Errorf("malformed hunk header: %q", line)
	}
	rangePart := rest[:endIdx]
	section := strings.TrimSpace(rest[endIdx+3:])

	parts := strings.Fields(rangePart)
	if len(parts) < 2 {
		return Hunk{}, fmt.Errorf("malformed hunk range: %q", line)
	}
	oldStart, oldCount, err := parseRange(strings.TrimPrefix(parts[0], "-"))
	if err != nil {
		return Hunk{}, fmt.Errorf("parse old range %q: %w", parts[0], err)
	}
	newStart, newCount, err := parseRange(strings.TrimPrefix(parts[1], "+"))
	if err != nil {
		return Hunk{}, fmt.Errorf("parse new range %q: %w", parts[1], err)
	}
	return Hunk{
		OldStart: oldStart,
		OldCount: oldCount,
		NewStart: newStart,
		NewCount: newCount,
		Section:  section,
	}, nil
}

func parseRange(s string) (int, int, error) {
	if idx := strings.IndexByte(s, ','); idx >= 0 {
		start, err := strconv.Atoi(s[:idx])
		if err != nil {
			return 0, 0, err
		}
		count, err := strconv.Atoi(s[idx+1:])
		if err != nil {
			return 0, 0, err
		}
		return start, count, nil
	}
	start, err := strconv.Atoi(s)
	if err != nil {
		return 0, 0, err
	}
	return start, 1, nil
}
