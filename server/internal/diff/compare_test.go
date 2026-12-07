package diff

import (
	"context"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

func newCompareTestRepo(t *testing.T) (string, func(args ...string) string) {
	t.Helper()
	dir := t.TempDir()
	// Set hostile global gitconfig to prove CompareAgainst ignores user gitconfig.
	hostileCfg := filepath.Join(t.TempDir(), "hostile.gitconfig")
	if err := os.WriteFile(hostileCfg, []byte("[diff]\n\tmnemonicPrefix = true\n\tnoprefix = true\n"), 0600); err != nil {
		t.Fatal(err)
	}
	t.Setenv("GIT_CONFIG_GLOBAL", hostileCfg)

	run := func(args ...string) string {
		t.Helper()
		cmd := exec.Command("git", append([]string{"-C", dir}, args...)...)
		cmd.Env = append(os.Environ(),
			"GIT_CONFIG_NOSYSTEM=1",
			"GIT_CONFIG_GLOBAL=/dev/null",
			"GIT_AUTHOR_NAME=Calvin",
			"GIT_AUTHOR_EMAIL=calvin@example.com",
			"GIT_COMMITTER_NAME=Calvin",
			"GIT_COMMITTER_EMAIL=calvin@example.com",
		)
		out, err := cmd.CombinedOutput()
		if err != nil {
			t.Fatalf("git %v failed: %v\n%s", args, err, out)
		}
		return strings.TrimSpace(string(out))
	}

	run("init", "-b", "main")
	writeFile(t, dir, "core.go", "package core\n\nfunc Base() int {\n\treturn 1\n}\n")
	writeFile(t, dir, "upstream.go", "package core\n\nfunc Upstream() int {\n\treturn 10\n}\n")
	run("add", ".")
	run("commit", "-m", "initial base")
	return dir, run
}

func writeFile(t *testing.T, dir, rel, content string) {
	t.Helper()
	p := filepath.Join(dir, rel)
	if err := os.MkdirAll(filepath.Dir(p), 0755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(p, []byte(content), 0644); err != nil {
		t.Fatal(err)
	}
}

func TestCompareAgainstAncestorStackedReviewFixes(t *testing.T) {
	dir, run := newCompareTestRepo(t)
	baseSHA := run("rev-parse", "HEAD")

	run("checkout", "-b", "pr-branch")
	writeFile(t, dir, "feat.go", "package core\n\nfunc Feat() int {\n\tanswer := 42\n\treturn answer\n}\n")
	run("add", ".")
	run("commit", "-m", "feat: add Feat")
	origPRHead := run("rev-parse", "HEAD")

	// Address GitHub review by adding a fixup commit on top of origPRHead.
	writeFile(t, dir, "feat.go", "package core\n\n// Feat returns the answer.\nfunc Feat() int {\n\tupdated := 43\n\treturn updated\n}\n")
	run("add", ".")
	run("commit", "-m", "feat: address review comment")
	newHead := run("rev-parse", "HEAD")

	res, err := CompareAgainst(context.Background(), CompareRequest{
		RepoDir:    dir,
		RepoName:   "demo",
		BaseRef:    baseSHA,
		HeadRef:    "pr-branch",
		AgainstRef: origPRHead,
	})
	if err != nil {
		t.Fatalf("CompareAgainst: %v", err)
	}
	if res.Relation != "ancestor" {
		t.Fatalf("want relation=ancestor, got %q", res.Relation)
	}
	if res.NetDiffMethod != "direct" {
		t.Fatalf("want netDiffMethod=direct, got %q", res.NetDiffMethod)
	}
	if res.HeadSHA != newHead || res.AgainstSHA != origPRHead {
		t.Fatalf("unexpected SHAs: head=%s against=%s", res.HeadSHA, res.AgainstSHA)
	}
	if res.Summary.Unchanged != 1 || res.Summary.New != 1 || res.Summary.Reworked != 0 {
		t.Fatalf("unexpected summary: %+v", res.Summary)
	}
	if res.Summary.NetFiles != 1 || res.Summary.NetAdded != 3 || res.Summary.NetDeleted != 2 {
		t.Fatalf("unexpected net diff stats: %+v", res.Summary)
	}

	// Verify deleted lines in NetDiff are marked non-answerable, added lines keep answerable spans.
	var sawDel, sawAnsAdd bool
	for _, h := range res.NetDiff.Files[0].Hunks {
		for _, ln := range h.Lines {
			if ln.Kind == "del" {
				sawDel = true
				for _, sp := range ln.Spans {
					if sp.Answerable {
						t.Fatalf("deleted line span must not be answerable in compare diff: %+v", sp)
					}
				}
			}
			if ln.Kind == "add" {
				for _, sp := range ln.Spans {
					if sp.Answerable {
						sawAnsAdd = true
					}
				}
			}
		}
	}
	if !sawDel || !sawAnsAdd {
		t.Fatalf("expected deleted line and answerable added identifier in net diff (sawDel=%v sawAnsAdd=%v)", sawDel, sawAnsAdd)
	}
}

func TestCompareAgainstRebasedReworkStripsUpstreamNoise(t *testing.T) {
	dir, run := newCompareTestRepo(t)
	m1 := run("rev-parse", "HEAD")

	// Original PR on M1: 2 commits (c1 unchanged, c2 will be reworked, c3 will be dropped).
	run("checkout", "-b", "pr-v1")
	writeFile(t, dir, "alpha.go", "package core\n\nfunc Alpha() int {\n\ta := 1\n\tb := 2\n\treturn a + b\n}\n")
	run("add", ".")
	run("commit", "-m", "alpha: add Alpha helper")

	writeFile(t, dir, "beta.go", "package core\n\nfunc Beta() int {\n\tx := 10\n\ty := 20\n\tz := 30\n\treturn x + y + z\n}\n")
	run("add", ".")
	run("commit", "-m", "beta: add Beta helper")

	writeFile(t, dir, "drop.go", "package core\n\nfunc DropMe() {}\n")
	run("add", ".")
	run("commit", "-m", "drop: temporary helper")
	oldHead := run("rev-parse", "HEAD")

	// Upstream main advances to M2 touching unrelated file upstream.go.
	run("checkout", "main")
	writeFile(t, dir, "upstream.go", "package core\n\nfunc Upstream() int {\n\treturn 999\n}\nfunc UpstreamExtra() int {\n\treturn 1000\n}\n")
	run("add", ".")
	run("commit", "-m", "main: unrelated upstream change")
	m2 := run("rev-parse", "HEAD")

	// Reworked PR on M2: c1 identical, c2 tweaked one line + message, c3 dropped, c4 added.
	run("checkout", "-b", "pr-v2")
	writeFile(t, dir, "alpha.go", "package core\n\nfunc Alpha() int {\n\ta := 1\n\tb := 2\n\treturn a + b\n}\n")
	run("add", ".")
	run("commit", "-m", "alpha: add Alpha helper")

	writeFile(t, dir, "beta.go", "package core\n\nfunc Beta() int {\n\tx := 10\n\ty := 25\n\tz := 30\n\treturn x + y + z\n}\n")
	run("add", ".")
	run("commit", "-m", "beta: add Beta helper\n\nAdjusted y to 25 per review.")

	writeFile(t, dir, "gamma.go", "package core\n\nfunc Gamma() int {\n\treturn 7\n}\n")
	run("add", ".")
	run("commit", "-m", "gamma: add Gamma test helper")

	res, err := CompareAgainst(context.Background(), CompareRequest{
		RepoDir:    dir,
		RepoName:   "demo",
		BaseRef:    "main",
		HeadRef:    "pr-v2",
		AgainstRef: oldHead,
	})
	if err != nil {
		t.Fatalf("CompareAgainst: %v", err)
	}
	if res.Relation != "rebased_rework" {
		t.Fatalf("want rebased_rework, got %q", res.Relation)
	}
	if res.OldBaseSHA != m1 || res.NewBaseSHA != m2 {
		t.Fatalf("want oldBase=%s newBase=%s, got oldBase=%s newBase=%s", m1, m2, res.OldBaseSHA, res.NewBaseSHA)
	}
	if res.BaseMovedCommits != 1 {
		t.Fatalf("want baseMovedCommits=1, got %d", res.BaseMovedCommits)
	}
	if res.NetDiffMethod != "merge_tree" {
		t.Fatalf("want netDiffMethod=merge_tree, got %q (note=%s)", res.NetDiffMethod, res.NetDiffNote)
	}

	// Crucial property: upstream.go MUST NOT appear in NetDiff, and alpha.go (unchanged) MUST NOT appear!
	for _, f := range res.NetDiff.Files {
		if f.Path == "upstream.go" {
			t.Fatalf("upstream noise leaked into merge-tree net diff!")
		}
		if f.Path == "alpha.go" {
			t.Fatalf("unchanged alpha.go should not appear in net diff!")
		}
	}
	if res.Summary.NetFiles != 3 { // beta.go modified, drop.go deleted, gamma.go added
		t.Fatalf("want 3 net files (beta.go, drop.go, gamma.go), got %d: %+v", res.Summary.NetFiles, res.NetDiff.Files)
	}

	// Verify per-commit range-diff entries: 1 unchanged, 1 reworked, 1 dropped, 1 new.
	if res.Summary.Unchanged != 1 || res.Summary.Reworked != 1 || res.Summary.Dropped != 1 || res.Summary.New != 1 {
		t.Fatalf("unexpected per-commit summary: %+v", res.Summary)
	}

	var reworked *CompareEntry
	for i := range res.Entries {
		if res.Entries[i].Status == "reworked" {
			reworked = &res.Entries[i]
		}
		if res.Entries[i].Status == "dropped" && res.Entries[i].Decidable {
			t.Fatalf("dropped entry must not be decidable")
		}
	}
	if reworked == nil {
		t.Fatalf("expected reworked entry")
	}
	if reworked.InterdiffMode != "merge_tree" {
		t.Fatalf("expected merge_tree interdiff for reworked commit, got %q", reworked.InterdiffMode)
	}
	if len(reworked.Commit.Files) != 1 || reworked.Commit.Files[0].Path != "beta.go" {
		t.Fatalf("unexpected reworked files: %+v", reworked.Commit.Files)
	}
	if reworked.Commit.Files[0].Added != 1 || reworked.Commit.Files[0].Deleted != 1 {
		t.Fatalf("expected +1/-1 in beta.go interdiff, got +%d/-%d", reworked.Commit.Files[0].Added, reworked.Commit.Files[0].Deleted)
	}
	if !strings.Contains(reworked.MessageDiff, "+ Adjusted y to 25 per review.") {
		t.Fatalf("expected commit message diff, got %q", reworked.MessageDiff)
	}
	if res.RangeDiffText == "" {
		t.Fatalf("expected non-empty rangeDiffText")
	}

	// DirectOnly=true should include upstream.go in NetDiff.
	directRes, err := CompareAgainst(context.Background(), CompareRequest{
		RepoDir:    dir,
		RepoName:   "demo",
		BaseRef:    "main",
		HeadRef:    "pr-v2",
		AgainstRef: oldHead,
		DirectOnly: true,
	})
	if err != nil {
		t.Fatalf("CompareAgainst DirectOnly: %v", err)
	}
	if directRes.NetDiffMethod != "direct" {
		t.Fatalf("want direct, got %q", directRes.NetDiffMethod)
	}
	var sawUpstream bool
	for _, f := range directRes.NetDiff.Files {
		if f.Path == "upstream.go" {
			sawUpstream = true
		}
	}
	if !sawUpstream {
		t.Fatalf("expected upstream.go in DirectOnly two-dot diff")
	}
}

func TestCompareAgainstMergeTreeConflictFallback(t *testing.T) {
	dir, run := newCompareTestRepo(t)

	// Old PR modifies core.go line 4.
	run("checkout", "-b", "old-pr")
	writeFile(t, dir, "core.go", "package core\n\nfunc Base() int {\n\treturn 2\n}\n")
	run("add", ".")
	run("commit", "-m", "pr: change Base to 2")
	oldHead := run("rev-parse", "HEAD")

	// Main ALSO modifies core.go line 4 -> guaranteed 3-way merge conflict!
	run("checkout", "main")
	writeFile(t, dir, "core.go", "package core\n\nfunc Base() int {\n\treturn 99\n}\n")
	run("add", ".")
	run("commit", "-m", "main: change Base to 99")

	// Rebased PR resolves conflict with 100.
	run("checkout", "-b", "new-pr")
	writeFile(t, dir, "core.go", "package core\n\nfunc Base() int {\n\treturn 100\n}\n")
	run("add", ".")
	run("commit", "-m", "pr: change Base to 100")

	res, err := CompareAgainst(context.Background(), CompareRequest{
		RepoDir:    dir,
		RepoName:   "demo",
		BaseRef:    "main",
		HeadRef:    "new-pr",
		AgainstRef: oldHead,
	})
	if err != nil {
		t.Fatalf("CompareAgainst conflict fallback: %v", err)
	}
	if res.NetDiffMethod != "conflict_fallback" {
		t.Fatalf("want conflict_fallback, got %q", res.NetDiffMethod)
	}
	if len(res.ConflictFiles) != 1 || res.ConflictFiles[0] != "core.go" {
		t.Fatalf("want conflictFiles=[core.go], got %v", res.ConflictFiles)
	}
	if len(res.NetDiff.Files) != 1 || res.NetDiff.Files[0].Path != "core.go" {
		t.Fatalf("expected fallback diff of core.go, got %+v", res.NetDiff.Files)
	}
}

func TestCompareAgainstIdenticalAndDescendantAndInvalidRef(t *testing.T) {
	dir, run := newCompareTestRepo(t)
	baseSHA := run("rev-parse", "HEAD")

	run("checkout", "-b", "feat")
	writeFile(t, dir, "a.go", "package core\n\nfunc A() {}\n")
	run("add", ".")
	run("commit", "-m", "add A")
	c1 := run("rev-parse", "HEAD")

	writeFile(t, dir, "b.go", "package core\n\nfunc B() {}\n")
	run("add", ".")
	run("commit", "-m", "add B")
	c2 := run("rev-parse", "HEAD")

	// Identical
	same, err := CompareAgainst(context.Background(), CompareRequest{
		RepoDir: dir, RepoName: "demo", BaseRef: baseSHA, HeadRef: "feat", AgainstRef: c2,
	})
	if err != nil {
		t.Fatalf("identical compare: %v", err)
	}
	if same.Relation != "identical" || same.Summary.NetFiles != 0 || same.Summary.Unchanged != 2 {
		t.Fatalf("unexpected identical result: relation=%s summary=%+v", same.Relation, same.Summary)
	}
	if !strings.Contains(same.NetDiff.Body, "2 unchanged") {
		t.Fatalf("expected identical netDiff body to report 2 unchanged commits, got:\n%s", same.NetDiff.Body)
	}

	// Descendant (branch reset back to c1, comparing against c2)
	run("reset", "--hard", c1)
	desc, err := CompareAgainst(context.Background(), CompareRequest{
		RepoDir: dir, RepoName: "demo", BaseRef: baseSHA, HeadRef: "feat", AgainstRef: c2,
	})
	if err != nil {
		t.Fatalf("descendant compare: %v", err)
	}
	if desc.Relation != "descendant" || desc.Summary.Dropped != 1 || desc.Summary.Unchanged != 1 {
		t.Fatalf("unexpected descendant result: relation=%s summary=%+v", desc.Relation, desc.Summary)
	}

	// Reject option-injection refs
	for _, bad := range []string{"", "--exec=evil", "-n", "HEAD --stat", "bad\nref"} {
		if _, err := CompareAgainst(context.Background(), CompareRequest{
			RepoDir: dir, RepoName: "demo", BaseRef: baseSHA, HeadRef: "feat", AgainstRef: bad,
		}); err == nil {
			t.Fatalf("expected error for invalid against ref %q", bad)
		}
	}
}

func TestCompareAgainstStaleRawBaseSHAAfterUpstreamRebase(t *testing.T) {
	dir, run := newCompareTestRepo(t)
	m1 := run("rev-parse", "HEAD")

	// Original PR forked from M1.
	run("checkout", "-b", "feat")
	writeFile(t, dir, "work.go", "package core\n\nfunc Work() int {\n\treturn 1\n}\n")
	run("add", ".")
	run("commit", "-m", "feat: add Work")
	origHead := run("rev-parse", "HEAD")

	// Main advances to M2 touching unrelated upstream.go.
	run("checkout", "main")
	writeFile(t, dir, "upstream.go", "package core\n\nfunc Upstream() int {\n\treturn 777\n}\n")
	run("add", ".")
	run("commit", "-m", "main: upstream bump")
	m2 := run("rev-parse", "HEAD")

	// Rebase feat onto M2 and amend Work.
	run("checkout", "feat")
	run("rebase", "main")
	writeFile(t, dir, "work.go", "package core\n\nfunc Work() int {\n\treturn 2\n}\n")
	run("add", ".")
	run("commit", "--amend", "-m", "feat: add Work (v2)")

	// Simulate stale inbox.json entry that still stores raw SHA m1 as BaseRef!
	res, err := CompareAgainst(context.Background(), CompareRequest{
		RepoDir:    dir,
		RepoName:   "demo",
		BaseRef:    m1,
		HeadRef:    "feat",
		AgainstRef: origHead,
	})
	if err != nil {
		t.Fatalf("CompareAgainst with stale BaseRef SHA: %v", err)
	}
	if res.NewBaseSHA != m2 || res.OldBaseSHA != m1 {
		t.Fatalf("expected resolved newBase=%s oldBase=%s, got newBase=%s oldBase=%s", m2, m1, res.NewBaseSHA, res.OldBaseSHA)
	}
	if res.Relation != "rebased_rework" || res.NetDiffMethod != "merge_tree" {
		t.Fatalf("expected rebased_rework + merge_tree, got relation=%q method=%q", res.Relation, res.NetDiffMethod)
	}
	for _, f := range res.NetDiff.Files {
		if f.Path == "upstream.go" {
			t.Fatalf("upstream.go leaked into net diff despite rebase onto main")
		}
	}
	if len(res.NetDiff.Files) != 1 || res.NetDiff.Files[0].Path != "work.go" {
		t.Fatalf("expected only work.go in net diff, got %+v", res.NetDiff.Files)
	}
	// Passing full SHA as AgainstRef should format Subject concisely without repeating 40-char SHA.
	if strings.Contains(res.NetDiff.Subject, origHead) {
		t.Fatalf("expected concise short SHA in NetDiff.Subject, got %q", res.NetDiff.Subject)
	}
}
