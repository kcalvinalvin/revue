package main

import (
	"bytes"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"strings"

	"github.com/kcalvinalvin/revue/server/internal/agentedit"
	"github.com/kcalvinalvin/revue/server/internal/review"
)

func main() {
	if len(os.Args) < 2 {
		usage()
		os.Exit(2)
	}
	sub := os.Args[1]
	switch sub {
	case "send":
		runSend(os.Args[2:])
	case "status":
		runStatus(os.Args[2:])
	case "compare", "diff":
		runCompare(os.Args[2:])
	case "comments":
		runComments(os.Args[2:])
	case "questions":
		runQuestions(os.Args[2:])
	default:
		usage()
		os.Exit(2)
	}
}

func usage() {
	fmt.Fprintln(os.Stderr, "usage:")
	fmt.Fprintln(os.Stderr, "  revue send    [--server URL] [--repo .] [--branch <name>] [--base <ref>] [--against <commit-or-ref>]")
	fmt.Fprintln(os.Stderr, "  revue status  [--server URL] [--id <review-id>]")
	fmt.Fprintln(os.Stderr, "  revue compare [--server URL] [--id <review-id> | --repo . --branch <name>] [--against <ref>] [--list] [--direct] [--range-diff]")
	fmt.Fprintln(os.Stderr, "  revue comments  [--server URL] [--id <review-id> | --repo . --branch <name>] [--commit <sha>]")
	fmt.Fprintln(os.Stderr, "  revue questions [--server URL] [--id <review-id> | --repo . --branch <name>] [--commit <sha>]")
}

func runSend(args []string) {
	fs := flag.NewFlagSet("send", flag.ExitOnError)
	serverURL := fs.String("server", defaultServerURL(), "revued base URL")
	repo := fs.String("repo", ".", "git repository path")
	branch := fs.String("branch", "", "branch name (defaults to HEAD)")
	base := fs.String("base", "", "base ref (defaults to merge-base with origin/HEAD)")
	var against string
	fs.StringVar(&against, "against", "", "existing commit or ref to diff against on open (e.g. origin/<branch> or commit SHA)")
	fs.StringVar(&against, "compare", "", "alias for --against")
	_ = fs.Parse(args)

	absRepo, err := resolveRepoRoot(*repo)
	if err != nil {
		fatal(err)
	}
	payload, _ := json.Marshal(map[string]string{
		"repoPath":   absRepo,
		"branch":     *branch,
		"baseRef":    *base,
		"compareRef": against,
	})
	resp, err := http.Post(strings.TrimRight(*serverURL, "/")+"/v1/reviews/register", "application/json", bytes.NewReader(payload))
	if err != nil {
		fatal(err)
	}
	defer resp.Body.Close()
	body, _ := io.ReadAll(resp.Body)
	if resp.StatusCode >= 300 {
		fatal(fmt.Errorf("server returned %d: %s", resp.StatusCode, strings.TrimSpace(string(body))))
	}
	var reg review.RegisteredReview
	if err := json.Unmarshal(body, &reg); err != nil {
		fatal(err)
	}
	if reg.CompareRef != "" {
		shortCmp := reg.CompareSHA
		if len(shortCmp) > 10 {
			shortCmp = shortCmp[:10]
		}
		fmt.Printf("registered %s (%s @ %s, base %s, compare vs %s [%s])\n",
			reg.ID, reg.RepoName, reg.Branch, reg.BaseRef, reg.CompareRef, shortCmp)
	} else {
		fmt.Printf("registered %s (%s @ %s, base %s)\n", reg.ID, reg.RepoName, reg.Branch, reg.BaseRef)
	}
}

func runStatus(args []string) {
	fs := flag.NewFlagSet("status", flag.ExitOnError)
	serverURL := fs.String("server", defaultServerURL(), "revued base URL")
	reviewID := fs.String("id", "", "specific review id (lists inbox if omitted)")
	_ = fs.Parse(args)

	base := strings.TrimRight(*serverURL, "/")
	if *reviewID == "" {
		resp, err := http.Get(base + "/v1/reviews")
		if err != nil {
			fatal(err)
		}
		defer resp.Body.Close()
		var out struct {
			Reviews []review.ReviewSummary `json:"reviews"`
		}
		if err := json.NewDecoder(resp.Body).Decode(&out); err != nil {
			fatal(err)
		}
		for _, r := range out.Reviews {
			mark := " "
			if r.Registered {
				mark = "*"
			}
			cmpSuffix := ""
			if r.CompareRef != "" {
				cmpSuffix = fmt.Sprintf("  vs=%s", r.CompareRef)
			}
			agentSuffix := ""
			if r.RunningEdits > 0 || r.QueuedEdits > 0 || r.RunningQuestions > 0 || r.QueuedQuestions > 0 {
				agentSuffix = fmt.Sprintf("  agents(edit=%d/%dq ask=%d/%dq)", r.RunningEdits, r.QueuedEdits, r.RunningQuestions, r.QueuedQuestions)
			}
			fmt.Printf("%s %-14s %-28s %-24s commits=%d (yes=%d no=%d pending=%d)%s%s\n",
				mark, r.ID, r.RepoName, r.Branch, r.CommitCount, r.Approved, r.Rejected, r.Pending, cmpSuffix, agentSuffix)
		}
		return
	}

	resp, err := http.Get(base + "/v1/reviews/" + *reviewID)
	if err != nil {
		fatal(err)
	}
	defer resp.Body.Close()
	body, _ := io.ReadAll(resp.Body)
	if resp.StatusCode >= 300 {
		fatal(fmt.Errorf("server returned %d: %s", resp.StatusCode, strings.TrimSpace(string(body))))
	}
	var detail review.ReviewDetail
	if err := json.Unmarshal(body, &detail); err != nil {
		fatal(err)
	}
	if detail.CompareRef != "" {
		fmt.Printf("%s (%s @ %s, compare vs %s)\n", detail.RepoName, detail.ID, detail.Branch, detail.CompareRef)
	} else {
		fmt.Printf("%s (%s @ %s)\n", detail.RepoName, detail.ID, detail.Branch)
	}
	for i, c := range detail.Commits {
		fmt.Printf("  %2d. [%-9s] %s %s\n", i+1, c.Decision, c.ShortSHA, c.Subject)
	}
}

func runCompare(args []string) {
	fs := flag.NewFlagSet("compare", flag.ExitOnError)
	serverURL := fs.String("server", defaultServerURL(), "revued base URL")
	reviewID := fs.String("id", "", "review id (defaults to current repo + branch)")
	repo := fs.String("repo", ".", "git repository path (used when --id is omitted)")
	branch := fs.String("branch", "", "branch name (defaults to HEAD when --id is omitted)")
	var against string
	fs.StringVar(&against, "against", "", "existing commit or ref to diff against (defaults to configured compareRef)")
	fs.StringVar(&against, "compare", "", "alias for --against")
	listOnly := fs.Bool("list", false, "list discovered compare targets for this review")
	directOnly := fs.Bool("direct", false, "skip git merge-tree rebasing and compute raw two-dot diff")
	showRangeDiff := fs.Bool("range-diff", false, "print plain git range-diff text")
	_ = fs.Parse(args)

	id := strings.TrimSpace(*reviewID)
	if id == "" {
		absRepo, err := resolveRepoRoot(*repo)
		if err != nil {
			fatal(err)
		}
		br := strings.TrimSpace(*branch)
		if br == "" {
			out, err := exec.Command("git", "-C", absRepo, "rev-parse", "--abbrev-ref", "HEAD").Output()
			if err != nil {
				fatal(fmt.Errorf("detect branch in %s: %w", absRepo, err))
			}
			br = strings.TrimSpace(string(out))
		}
		id = review.StableReviewID(absRepo, br)
	}

	base := strings.TrimRight(*serverURL, "/")

	if *listOnly {
		resp, err := http.Get(base + "/v1/reviews/" + url.PathEscape(id) + "/compare-targets")
		if err != nil {
			fatal(err)
		}
		defer resp.Body.Close()
		body, _ := io.ReadAll(resp.Body)
		if resp.StatusCode >= 300 {
			fatal(fmt.Errorf("server returned %d: %s", resp.StatusCode, strings.TrimSpace(string(body))))
		}
		var out review.CompareTargetsResponse
		if err := json.Unmarshal(body, &out); err != nil {
			fatal(err)
		}
		fmt.Printf("Compare targets for %s (%s @ %s)\n", out.ReviewID, out.Branch, short(out.HeadSHA))
		if len(out.Targets) == 0 {
			fmt.Println("  (no targets discovered — pass any commit SHA or ref to --against)")
			return
		}
		for _, t := range out.Targets {
			fmt.Printf("  [%-13s] %-10s %-32s %s\n", t.Category, t.ShortSHA, t.Label, t.Subject)
		}
		return
	}

	q := url.Values{}
	if against != "" {
		q.Set("against", against)
	}
	if *directOnly {
		q.Set("direct", "true")
	}
	endpoint := base + "/v1/reviews/" + url.PathEscape(id) + "/compare"
	if encoded := q.Encode(); encoded != "" {
		endpoint += "?" + encoded
	}
	resp, err := http.Get(endpoint)
	if err != nil {
		fatal(err)
	}
	defer resp.Body.Close()
	body, _ := io.ReadAll(resp.Body)
	if resp.StatusCode >= 300 {
		fatal(fmt.Errorf("server returned %d: %s", resp.StatusCode, strings.TrimSpace(string(body))))
	}
	var out review.ReviewCompareResponse
	if err := json.Unmarshal(body, &out); err != nil {
		fatal(err)
	}

	fmt.Printf("%s @ %s (%s) vs %s (%s)\n", out.RepoName, out.Branch, out.HeadShortSHA, out.AgainstRef, out.AgainstShortSHA)
	fmt.Printf("relation=%s  method=%s  baseMoved=%d  net=%d files (+%d/-%d)\n",
		out.Relation, out.NetDiffMethod, out.BaseMovedCommits, out.Summary.NetFiles, out.Summary.NetAdded, out.Summary.NetDeleted)
	if out.NetDiffNote != "" {
		fmt.Printf("note: %s\n", out.NetDiffNote)
	}
	if len(out.NetDiff.Files) > 0 {
		fmt.Println("\nNet changed files:")
		for _, f := range out.NetDiff.Files {
			fmt.Printf("  %-9s %-48s (+%d -%d)\n", f.Change, f.Path, f.Added, f.Deleted)
		}
	}
	if len(out.Entries) > 0 {
		fmt.Printf("\nPer-commit interdiff (reworked=%d new=%d msg_only=%d dropped=%d unchanged=%d):\n",
			out.Summary.Reworked, out.Summary.New, out.Summary.MessageOnly, out.Summary.Dropped, out.Summary.Unchanged)
		for i, e := range out.Entries {
			dec := ""
			if e.Decision != "" {
				dec = " [" + e.Decision + "]"
			}
			fmt.Printf("  %2d. [%-12s]%s %s %s\n", i+1, e.Status, dec, e.Commit.ShortSHA, e.Commit.Subject)
		}
	}
	if *showRangeDiff && out.RangeDiffText != "" {
		fmt.Println("\ngit range-diff:")
		fmt.Println(out.RangeDiffText)
	}
}

func runComments(args []string) {
	fs := flag.NewFlagSet("comments", flag.ExitOnError)
	serverURL := fs.String("server", defaultServerURL(), "revued base URL")
	reviewID := fs.String("id", "", "review id (defaults to current repo + branch)")
	repo := fs.String("repo", ".", "git repository path (used when --id is omitted)")
	branch := fs.String("branch", "", "branch name (defaults to HEAD when --id is omitted)")
	commitSHA := fs.String("commit", "", "optional commit SHA filter")
	_ = fs.Parse(args)

	id := strings.TrimSpace(*reviewID)
	if id == "" {
		absRepo, err := resolveRepoRoot(*repo)
		if err != nil {
			fatal(err)
		}
		br := strings.TrimSpace(*branch)
		if br == "" {
			out, err := exec.Command("git", "-C", absRepo, "rev-parse", "--abbrev-ref", "HEAD").Output()
			if err != nil {
				fatal(fmt.Errorf("detect branch in %s: %w", absRepo, err))
			}
			br = strings.TrimSpace(string(out))
		}
		id = review.StableReviewID(absRepo, br)
	}

	q := url.Values{}
	if c := strings.TrimSpace(*commitSHA); c != "" {
		q.Set("commitSha", c)
	}
	endpoint := strings.TrimRight(*serverURL, "/") + "/v1/reviews/" + url.PathEscape(id) + "/comments"
	if encoded := q.Encode(); encoded != "" {
		endpoint += "?" + encoded
	}
	resp, err := http.Get(endpoint)
	if err != nil {
		fatal(err)
	}
	defer resp.Body.Close()
	body, _ := io.ReadAll(resp.Body)
	if resp.StatusCode >= 300 {
		fatal(fmt.Errorf("server returned %d: %s", resp.StatusCode, strings.TrimSpace(string(body))))
	}
	var out struct {
		Comments []review.LineComment `json:"comments"`
	}
	if err := json.Unmarshal(body, &out); err != nil {
		fatal(err)
	}
	if len(out.Comments) == 0 {
		fmt.Println("No line comments.")
		return
	}
	for i, c := range out.Comments {
		loc := fmt.Sprintf("%s:%d", c.FilePath, c.Line)
		if c.IsCommitMessage() {
			loc = fmt.Sprintf("commit message:%d", c.Line)
		} else if c.IsCommitLevel() {
			loc = "whole commit"
		}
		fmt.Printf("%d. [%s] %s (%s)\n", i+1, c.Status, loc, short(c.CommitSHA))
		if c.LineText != "" {
			fmt.Printf("   > %s\n", c.LineText)
		}
		fmt.Printf("   %s\n", c.Body)
	}
}

func runQuestions(args []string) {
	fs := flag.NewFlagSet("questions", flag.ExitOnError)
	serverURL := fs.String("server", defaultServerURL(), "revued base URL")
	reviewID := fs.String("id", "", "review id (defaults to current repo + branch)")
	repo := fs.String("repo", ".", "git repository path (used when --id is omitted)")
	branch := fs.String("branch", "", "branch name (defaults to HEAD when --id is omitted)")
	commitSHA := fs.String("commit", "", "optional commit SHA filter")
	_ = fs.Parse(args)

	id := strings.TrimSpace(*reviewID)
	if id == "" {
		absRepo, err := resolveRepoRoot(*repo)
		if err != nil {
			fatal(err)
		}
		br := strings.TrimSpace(*branch)
		if br == "" {
			out, err := exec.Command("git", "-C", absRepo, "rev-parse", "--abbrev-ref", "HEAD").Output()
			if err != nil {
				fatal(fmt.Errorf("detect branch in %s: %w", absRepo, err))
			}
			br = strings.TrimSpace(string(out))
		}
		id = review.StableReviewID(absRepo, br)
	}

	q := url.Values{}
	if c := strings.TrimSpace(*commitSHA); c != "" {
		q.Set("commitSha", c)
	}
	endpoint := strings.TrimRight(*serverURL, "/") + "/v1/reviews/" + url.PathEscape(id) + "/questions"
	if encoded := q.Encode(); encoded != "" {
		endpoint += "?" + encoded
	}
	resp, err := http.Get(endpoint)
	if err != nil {
		fatal(err)
	}
	defer resp.Body.Close()
	body, _ := io.ReadAll(resp.Body)
	if resp.StatusCode >= 300 {
		fatal(fmt.Errorf("server returned %d: %s", resp.StatusCode, strings.TrimSpace(string(body))))
	}
	var out struct {
		Questions []agentedit.Question `json:"questions"`
	}
	if err := json.Unmarshal(body, &out); err != nil {
		fatal(err)
	}
	if len(out.Questions) == 0 {
		fmt.Println("No review questions.")
		return
	}
	for i, item := range out.Questions {
		loc := fmt.Sprintf("commit %s", item.TargetShortSHA)
		if item.IsCommitMessage() {
			loc = fmt.Sprintf("commit message:%d (%s)", item.Line, item.TargetShortSHA)
		} else if !item.IsCommitLevel() {
			loc = fmt.Sprintf("%s:%d (%s)", item.FilePath, item.Line, item.TargetShortSHA)
		}
		fixNote := ""
		if len(item.EditJobIDs) > 0 {
			fixNote = fmt.Sprintf(", %d fix(es)", len(item.EditJobIDs))
		}
		fmt.Printf("%d. [%s] %s (%s, %d turn(s)%s)\n", i+1, item.Status, loc, item.Backend, len(item.Turns), fixNote)
		for ti, t := range item.Turns {
			fmt.Printf("   Q%d: %s\n", ti+1, t.Question)
			if t.Answer != "" {
				fmt.Printf("   A%d: %s\n", ti+1, t.Answer)
			} else if t.Error != "" {
				fmt.Printf("   Err: %s\n", t.Error)
			}
		}
	}
}

func resolveRepoRoot(repo string) (string, error) {
	absRepo, err := filepath.Abs(repo)
	if err != nil {
		return "", err
	}
	if out, err := exec.Command("git", "-C", absRepo, "rev-parse", "--show-toplevel").Output(); err == nil {
		if top := strings.TrimSpace(string(out)); top != "" {
			return filepath.Clean(top), nil
		}
	}
	return filepath.Clean(absRepo), nil
}

func short(sha string) string {
	if len(sha) > 10 {
		return sha[:10]
	}
	return sha
}

func defaultServerURL() string {
	if v := os.Getenv("REVUE_SERVER"); v != "" {
		return v
	}
	return "http://127.0.0.1:8790"
}

func fatal(err error) {
	fmt.Fprintf(os.Stderr, "revue: %v\n", err)
	os.Exit(1)
}
