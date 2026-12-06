package heads

import (
	"context"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

type stubLister struct {
	prs []PRRef
}

func (s stubLister) ListInvolvedOpenPRs(_ context.Context, repo, _ string) ([]PRRef, error) {
	return s.prs, nil
}

func TestSaverPreservesForcePushedPRHeads(t *testing.T) {
	ctx := context.Background()
	origin := t.TempDir()
	work := t.TempDir()
	stateDir := t.TempDir()

	run := func(dir string, args ...string) string {
		t.Helper()
		cmd := exec.Command("git", append([]string{"-C", dir}, args...)...)
		cmd.Env = append(os.Environ(),
			"GIT_CONFIG_NOSYSTEM=1",
			"GIT_CONFIG_GLOBAL=/dev/null",
			"GIT_AUTHOR_NAME=Tester",
			"GIT_AUTHOR_EMAIL=test@example.com",
			"GIT_COMMITTER_NAME=Tester",
			"GIT_COMMITTER_EMAIL=test@example.com",
		)
		out, err := cmd.CombinedOutput()
		if err != nil {
			t.Fatalf("git %v failed: %v\n%s", args, err, out)
		}
		return strings.TrimSpace(string(out))
	}

	run(origin, "init", "--bare")
	run(work, "init", "-b", "main")
	if err := os.WriteFile(filepath.Join(work, "a.txt"), []byte("v1\n"), 0644); err != nil {
		t.Fatal(err)
	}
	run(work, "add", "a.txt")
	run(work, "commit", "-m", "v1")
	sha1 := run(work, "rev-parse", "HEAD")
	run(work, "push", origin, "HEAD:refs/pull/42/head")

	saver := &Saver{
		StateDir: stateDir,
		Lister: stubLister{prs: []PRRef{{
			Repo:       "utreexo/utreexod",
			Number:     42,
			HeadRefOid: sha1,
			Title:      "first attempt",
		}}},
		RemoteURLFn: func(string) string { return origin },
	}

	res1, err := saver.Sync(ctx, "kcalvinalvin", []string{"utreexo/utreexod"})
	if err != nil || len(res1.Errors) > 0 {
		t.Fatalf("first sync failed: err=%v errors=%v", err, res1.Errors)
	}
	if res1.Saved != 1 || res1.Skipped != 0 {
		t.Fatalf("want Saved=1 Skipped=0, got %+v", res1)
	}

	// Second sync with same head should skip.
	res2, err := saver.Sync(ctx, "kcalvinalvin", []string{"utreexo/utreexod"})
	if err != nil || res2.Skipped != 1 || res2.Saved != 0 {
		t.Fatalf("expected skip on unchanged head, got res=%+v err=%v", res2, err)
	}

	// Force-push PR #42 with an amended commit, overwriting refs/pull/42/head on origin!
	if err := os.WriteFile(filepath.Join(work, "a.txt"), []byte("v2 amended\n"), 0644); err != nil {
		t.Fatal(err)
	}
	run(work, "add", "a.txt")
	run(work, "commit", "--amend", "-m", "v2")
	sha2 := run(work, "rev-parse", "HEAD")
	if sha2 == sha1 {
		t.Fatal("expected amended commit SHA to differ")
	}
	run(work, "push", "--force", origin, "HEAD:refs/pull/42/head")

	saver.Lister = stubLister{prs: []PRRef{{
		Repo:       "utreexo/utreexod",
		Number:     42,
		HeadRefOid: sha2,
		Title:      "reworked attempt",
	}}}
	res3, err := saver.Sync(ctx, "kcalvinalvin", []string{"utreexo/utreexod"})
	if err != nil || len(res3.Errors) > 0 || res3.Saved != 1 {
		t.Fatalf("third sync failed: res=%+v err=%v", res3, err)
	}

	// Verify BOTH sha1 and sha2 survive inside our bare mirror even though origin overwrote sha1.
	mirrorDir := saver.mirrorPath("utreexo/utreexod")
	got1 := run(mirrorDir, "rev-parse", "refs/revue/pr/42/"+sha1)
	got2 := run(mirrorDir, "rev-parse", "refs/revue/pr/42/"+sha2)
	if got1 != sha1 || got2 != sha2 {
		t.Fatalf("saved refs mismatch: got1=%s got2=%s", got1, got2)
	}
}
