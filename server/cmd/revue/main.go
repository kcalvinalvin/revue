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
	"strconv"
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
	case "queue":
		runQueue(os.Args[2:])
	case "compare", "diff":
		runCompare(os.Args[2:])
	case "comments":
		runComments(os.Args[2:])
	case "questions":
		runQuestions(os.Args[2:])
	case "push":
		runPush(os.Args[2:])
	default:
		usage()
		os.Exit(2)
	}
}

func usage() {
	fmt.Fprintln(os.Stderr, "usage:")
	fmt.Fprintln(os.Stderr, "  revue send    [--server URL] [--repo .] [--branch <name>] [--base <ref>] [--against <commit-or-ref>] [--top]")
	fmt.Fprintln(os.Stderr, "  revue status  [--server URL] [--id <review-id|#N>] [--queue]")
	fmt.Fprintln(os.Stderr, "  revue queue   [--server URL] [list | top | up | down | add [--top] | remove | done | reopen [--top=true]] [<review-id|#N>]")
	fmt.Fprintln(os.Stderr, "  revue push    [--server URL] [--id <review-id|#N> | --repo . --branch <name>] [--remote <name>] [--remote-branch <name>] [--force-with-lease] [--approve-all] [--create-pr] [--draft] [--dry-run]")
	fmt.Fprintln(os.Stderr, "  revue compare [--server URL] [--id <review-id|#N> | --repo . --branch <name>] [--against <ref>] [--list] [--direct] [--range-diff]")
	fmt.Fprintln(os.Stderr, "  revue comments  [--server URL] [--id <review-id|#N> | --repo . --branch <name>] [--commit <sha>]")
	fmt.Fprintln(os.Stderr, "  revue questions [--server URL] [--id <review-id|#N> | --repo . --branch <name>] [--commit <sha>]")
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
	atTop := fs.Bool("top", false, "place this branch at #1 in the Review Queue")
	_ = fs.Parse(args)

	absRepo, err := resolveRepoRoot(*repo)
	if err != nil {
		fatal(err)
	}
	payload, _ := json.Marshal(map[string]any{
		"repoPath":     absRepo,
		"branch":       *branch,
		"baseRef":      *base,
		"compareRef":   against,
		"enqueueAtTop": *atTop,
	})
	baseURL := strings.TrimRight(*serverURL, "/")
	resp, err := http.Post(baseURL+"/v1/reviews/register", "application/json", bytes.NewReader(payload))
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
	posPrefix := ""
	if reviews, err := fetchReviewsList(baseURL); err == nil {
		for _, r := range reviews {
			if r.ID == reg.ID && r.QueuePosition > 0 {
				posPrefix = fmt.Sprintf("#%d, ", r.QueuePosition)
				break
			}
		}
	}
	if reg.CompareRef != "" {
		shortCmp := reg.CompareSHA
		if len(shortCmp) > 10 {
			shortCmp = shortCmp[:10]
		}
		fmt.Printf("registered %s (%s%s @ %s, base %s, compare vs %s [%s])\n",
			reg.ID, posPrefix, reg.RepoName, reg.Branch, reg.BaseRef, reg.CompareRef, shortCmp)
	} else {
		fmt.Printf("registered %s (%s%s @ %s, base %s)\n", reg.ID, posPrefix, reg.RepoName, reg.Branch, reg.BaseRef)
	}
}

func runStatus(args []string) {
	fs := flag.NewFlagSet("status", flag.ExitOnError)
	serverURL := fs.String("server", defaultServerURL(), "revued base URL")
	reviewID := fs.String("id", "", "specific review id or #N queue number (lists inbox if omitted)")
	queueOnly := fs.Bool("queue", false, "show only reviews currently in the Review Queue (#1, #2, ...)")
	_ = fs.Parse(args)

	base := strings.TrimRight(*serverURL, "/")
	selector := strings.TrimSpace(*reviewID)
	if selector == "" && fs.NArg() > 0 {
		selector = strings.TrimSpace(fs.Arg(0))
	}
	if selector == "" {
		reviews, err := fetchReviewsList(base)
		if err != nil {
			fatal(err)
		}
		printReviewsTable(os.Stdout, reviews, *queueOnly)
		return
	}

	resolvedID, err := resolveReviewSelector(base, selector)
	if err != nil {
		fatal(err)
	}
	resp, err := http.Get(base + "/v1/reviews/" + url.PathEscape(resolvedID))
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

type parsedQueueCmd struct {
	serverURL string
	sub       string
	selector  string
	atTop     bool
}

func parseQueueArgs(args []string, defaultServer string) (parsedQueueCmd, error) {
	out := parsedQueueCmd{serverURL: defaultServer, sub: "list"}
	var positionals []string
	var explicitTop *bool

	for i := 0; i < len(args); i++ {
		arg := args[i]
		switch {
		case arg == "--server" || arg == "-server":
			if i+1 >= len(args) {
				return parsedQueueCmd{}, fmt.Errorf("flag %s requires a value", arg)
			}
			i++
			out.serverURL = args[i]
		case strings.HasPrefix(arg, "--server="):
			out.serverURL = strings.TrimPrefix(arg, "--server=")
		case strings.HasPrefix(arg, "-server="):
			out.serverURL = strings.TrimPrefix(arg, "-server=")
		case arg == "--top" || arg == "-top":
			v := true
			explicitTop = &v
		case strings.HasPrefix(arg, "--top=") || strings.HasPrefix(arg, "-top="):
			raw := arg[strings.IndexByte(arg, '=')+1:]
			v, err := strconv.ParseBool(raw)
			if err != nil {
				return parsedQueueCmd{}, fmt.Errorf("invalid boolean value %q for --top", raw)
			}
			explicitTop = &v
		case strings.HasPrefix(arg, "-") && arg != "-":
			return parsedQueueCmd{}, fmt.Errorf("unknown flag %q", arg)
		default:
			positionals = append(positionals, arg)
		}
	}

	if len(positionals) > 0 {
		out.sub = strings.ToLower(strings.TrimSpace(positionals[0]))
	}
	if len(positionals) > 1 {
		out.selector = strings.TrimSpace(positionals[1])
	}
	if len(positionals) > 2 {
		return parsedQueueCmd{}, fmt.Errorf("unexpected extra argument %q", positionals[2])
	}

	switch out.sub {
	case "list":
		if out.selector != "" {
			return parsedQueueCmd{}, fmt.Errorf("unexpected argument %q for queue list", out.selector)
		}
	case "top", "up", "down", "add", "remove", "done", "reopen":
		if out.selector == "" {
			return parsedQueueCmd{}, fmt.Errorf("usage: revue queue %s <review-id|#N>", out.sub)
		}
	default:
		return parsedQueueCmd{}, fmt.Errorf("unknown queue action %q (expected list, top, up, down, add, remove, done, reopen)", out.sub)
	}

	if explicitTop != nil {
		out.atTop = *explicitTop
	} else if out.sub == "reopen" {
		out.atTop = true
	}
	return out, nil
}

func runQueue(args []string) {
	parsed, err := parseQueueArgs(args, defaultServerURL())
	if err != nil {
		fatal(err)
	}
	base := strings.TrimRight(parsed.serverURL, "/")
	if parsed.sub == "list" {
		reviews, err := fetchReviewsList(base)
		if err != nil {
			fatal(err)
		}
		printReviewsTable(os.Stdout, reviews, true)
		return
	}

	resolvedID, err := resolveReviewSelector(base, parsed.selector)
	if err != nil {
		fatal(err)
	}

	var req review.ReviewQueueActionRequest
	req.ReviewID = resolvedID
	switch parsed.sub {
	case "top":
		req.Action = "move_to_top"
	case "up":
		req.Action = "move"
		req.Delta = -1
	case "down":
		req.Action = "move"
		req.Delta = 1
	case "add":
		req.Action = "enqueue"
		req.AtTop = parsed.atTop
	case "remove":
		req.Action = "dequeue"
	case "done":
		req.Action = "settle"
	case "reopen":
		req.Action = "reopen"
		req.AtTop = parsed.atTop
	}

	payload, _ := json.Marshal(req)
	resp, err := http.Post(base+"/v1/reviews/queue/action", "application/json", bytes.NewReader(payload))
	if err != nil {
		fatal(err)
	}
	defer resp.Body.Close()
	body, _ := io.ReadAll(resp.Body)
	if resp.StatusCode >= 300 {
		fatal(fmt.Errorf("server returned %d: %s", resp.StatusCode, strings.TrimSpace(string(body))))
	}

	reviews, err := fetchReviewsList(base)
	if err != nil {
		fatal(err)
	}
	printReviewsTable(os.Stdout, reviews, true)
}

func fetchReviewsList(baseURL string) ([]review.ReviewSummary, error) {
	resp, err := http.Get(baseURL + "/v1/reviews")
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	body, err := io.ReadAll(resp.Body)
	if err != nil {
		return nil, err
	}
	if resp.StatusCode >= 300 {
		return nil, fmt.Errorf("server returned %d: %s", resp.StatusCode, strings.TrimSpace(string(body)))
	}
	var out struct {
		Reviews []review.ReviewSummary `json:"reviews"`
	}
	if err := json.Unmarshal(body, &out); err != nil {
		return nil, err
	}
	return out.Reviews, nil
}

func resolveReviewSelector(baseURL, selector string) (string, error) {
	s := strings.TrimSpace(selector)
	if s == "" {
		return "", fmt.Errorf("empty review selector")
	}
	if !strings.HasPrefix(s, "#") {
		return s, nil
	}
	pos, err := strconv.Atoi(strings.TrimPrefix(s, "#"))
	if err != nil || pos <= 0 {
		return "", fmt.Errorf("invalid queue number %q", selector)
	}
	reviews, err := fetchReviewsList(baseURL)
	if err != nil {
		return "", err
	}
	for _, r := range reviews {
		if r.QueuePosition == pos {
			return r.ID, nil
		}
	}
	return "", fmt.Errorf("no review at queue position #%d", pos)
}

func printReviewsTable(w io.Writer, reviews []review.ReviewSummary, queueOnly bool) {
	for _, r := range reviews {
		if queueOnly && r.QueuePosition <= 0 {
			continue
		}
		posLabel := ""
		if r.QueuePosition > 0 {
			posLabel = fmt.Sprintf("#%d", r.QueuePosition)
		}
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
		pushSuffix := ""
		if r.LastPushedSHA != "" {
			if r.LastPushedSHA == r.HeadSHA {
				pushSuffix = fmt.Sprintf("  [pushed:%s]", r.LastPushedRemote)
			} else {
				pushSuffix = fmt.Sprintf("  [re-push:%s]", r.LastPushedRemote)
			}
		}
		if r.PRNumber > 0 {
			pushSuffix += fmt.Sprintf("  PR#%d", r.PRNumber)
		}
		doneSuffix := ""
		if r.Settled {
			doneSuffix = "  [done]"
		}
		fmt.Fprintf(w, "%-4s %s %-20s %-28s %-24s commits=%d (yes=%d no=%d pending=%d)%s%s%s%s\n",
			posLabel, mark, r.ID, r.RepoName, r.Branch, r.CommitCount, r.Approved, r.Rejected, r.Pending, cmpSuffix, agentSuffix, pushSuffix, doneSuffix)
	}
}

func resolveTargetReviewID(baseURL, reviewID, repo, branch string) string {
	id := strings.TrimSpace(reviewID)
	if id != "" {
		resolved, err := resolveReviewSelector(baseURL, id)
		if err != nil {
			fatal(err)
		}
		return resolved
	}
	absRepo, err := resolveRepoRoot(repo)
	if err != nil {
		fatal(err)
	}
	br := strings.TrimSpace(branch)
	if br == "" {
		out, err := exec.Command("git", "-C", absRepo, "rev-parse", "--abbrev-ref", "HEAD").Output()
		if err != nil {
			fatal(fmt.Errorf("detect branch in %s: %w", absRepo, err))
		}
		br = strings.TrimSpace(string(out))
	}
	return review.StableReviewID(absRepo, br)
}

func runCompare(args []string) {
	fs := flag.NewFlagSet("compare", flag.ExitOnError)
	serverURL := fs.String("server", defaultServerURL(), "revued base URL")
	reviewID := fs.String("id", "", "review id or #N queue number (defaults to current repo + branch)")
	repo := fs.String("repo", ".", "git repository path (used when --id is omitted)")
	branch := fs.String("branch", "", "branch name (defaults to HEAD when --id is omitted)")
	var against string
	fs.StringVar(&against, "against", "", "existing commit or ref to diff against (defaults to configured compareRef)")
	fs.StringVar(&against, "compare", "", "alias for --against")
	listOnly := fs.Bool("list", false, "list discovered compare targets for this review")
	directOnly := fs.Bool("direct", false, "skip git merge-tree rebasing and compute raw two-dot diff")
	showRangeDiff := fs.Bool("range-diff", false, "print plain git range-diff text")
	_ = fs.Parse(args)

	base := strings.TrimRight(*serverURL, "/")
	id := resolveTargetReviewID(base, *reviewID, *repo, *branch)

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
	reviewID := fs.String("id", "", "review id or #N queue number (defaults to current repo + branch)")
	repo := fs.String("repo", ".", "git repository path (used when --id is omitted)")
	branch := fs.String("branch", "", "branch name (defaults to HEAD when --id is omitted)")
	commitSHA := fs.String("commit", "", "optional commit SHA filter")
	_ = fs.Parse(args)

	base := strings.TrimRight(*serverURL, "/")
	id := resolveTargetReviewID(base, *reviewID, *repo, *branch)

	q := url.Values{}
	if c := strings.TrimSpace(*commitSHA); c != "" {
		q.Set("commitSha", c)
	}
	endpoint := base + "/v1/reviews/" + url.PathEscape(id) + "/comments"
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
	reviewID := fs.String("id", "", "review id or #N queue number (defaults to current repo + branch)")
	repo := fs.String("repo", ".", "git repository path (used when --id is omitted)")
	branch := fs.String("branch", "", "branch name (defaults to HEAD when --id is omitted)")
	commitSHA := fs.String("commit", "", "optional commit SHA filter")
	_ = fs.Parse(args)

	base := strings.TrimRight(*serverURL, "/")
	id := resolveTargetReviewID(base, *reviewID, *repo, *branch)

	q := url.Values{}
	if c := strings.TrimSpace(*commitSHA); c != "" {
		q.Set("commitSha", c)
	}
	endpoint := base + "/v1/reviews/" + url.PathEscape(id) + "/questions"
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

func runPush(args []string) {
	fs := flag.NewFlagSet("push", flag.ExitOnError)
	serverURL := fs.String("server", defaultServerURL(), "revued base URL")
	reviewID := fs.String("id", "", "review id or #N queue number (defaults to current repo + branch)")
	repo := fs.String("repo", ".", "git repository path (used when --id is omitted)")
	branch := fs.String("branch", "", "branch name (defaults to HEAD when --id is omitted)")
	remote := fs.String("remote", "", "target git remote (defaults to server recommendation)")
	remoteBranch := fs.String("remote-branch", "", "target remote branch name (defaults to local branch)")
	forceWithLease := fs.Bool("force-with-lease", false, "allow --force-with-lease when remote branch diverged")
	approveAll := fs.Bool("approve-all", false, "mark pending commits approved before pushing")
	allowRejected := fs.Bool("allow-rejected", false, "push even if commits are marked rejected")
	createPR := fs.Bool("create-pr", false, "create a GitHub Pull Request after pushing")
	draft := fs.Bool("draft", false, "create the Pull Request as a draft (with --create-pr)")
	prTitle := fs.String("pr-title", "", "override Pull Request title (with --create-pr)")
	prBody := fs.String("pr-body", "", "override Pull Request body (with --create-pr)")
	dryRun := fs.Bool("dry-run", false, "inspect remotes, push kind, and PR status without pushing")
	_ = fs.Parse(args)

	base := strings.TrimRight(*serverURL, "/")
	id := resolveTargetReviewID(base, *reviewID, *repo, *branch)
	q := url.Values{}
	q.Set("refresh", "true")
	if r := strings.TrimSpace(*remote); r != "" {
		q.Set("remote", r)
	}
	if rb := strings.TrimSpace(*remoteBranch); rb != "" {
		q.Set("remoteBranch", rb)
	}
	stResp, err := http.Get(base + "/v1/reviews/" + url.PathEscape(id) + "/push-status?" + q.Encode())
	if err != nil {
		fatal(err)
	}
	defer stResp.Body.Close()
	stBody, _ := io.ReadAll(stResp.Body)
	if stResp.StatusCode >= 300 {
		fatal(fmt.Errorf("server returned %d: %s", stResp.StatusCode, strings.TrimSpace(string(stBody))))
	}
	var st review.PushStatus
	if err := json.Unmarshal(stBody, &st); err != nil {
		fatal(err)
	}

	chosenRemote := strings.TrimSpace(*remote)
	if chosenRemote == "" {
		chosenRemote = st.DefaultRemote
	}
	var target *review.PushRemoteTarget
	for i := range st.Remotes {
		if st.Remotes[i].Name == chosenRemote {
			cp := st.Remotes[i]
			target = &cp
			break
		}
	}

	if *dryRun {
		fmt.Printf("%s @ %s (%s, %d commit(s) ahead of %s)\n", st.RepoName, st.Branch, st.ShortHead, st.CommitCount, st.BaseRef)
		fmt.Printf("default remote: %s  upstream PR target: %s:%s\n", st.DefaultRemote, st.UpstreamRepo, st.UpstreamBaseBranch)
		for _, r := range st.Remotes {
			mark := " "
			if r.Name == chosenRemote {
				mark = "*"
			}
			fmt.Printf("  %s %-14s %-34s allowed=%v kind=%-16s remoteHead=%s\n",
				mark, r.Name, r.GitHubRepo, r.Allowed, r.PushKind, r.RemoteShortSHA)
		}
		if st.PullRequest != nil {
			fmt.Printf("existing PR: #%d [%s] %s\n", st.PullRequest.Number, st.PullRequest.State, st.PullRequest.URL)
		} else if target != nil && target.CompareURL != "" {
			fmt.Printf("compare URL: %s\n", target.CompareURL)
		}
		for _, w := range st.Warnings {
			fmt.Printf("warning: %s\n", w)
		}
		return
	}

	if target == nil {
		fatal(fmt.Errorf("remote %q not found on %s", chosenRemote, st.RepoName))
	}
	targetBranch := strings.TrimSpace(*remoteBranch)
	if targetBranch == "" {
		targetBranch = target.RemoteBranch
	}

	pushReq := review.PushOptions{
		ExpectedHeadSHA:   st.HeadSHA,
		Remote:            target.Name,
		RemoteBranch:      targetBranch,
		ForceWithLease:    *forceWithLease,
		ExpectedRemoteSHA: target.RemoteHeadSHA,
		ApproveAll:        *approveAll,
		AllowUnapproved:   true,
		AllowRejected:     *allowRejected,
	}
	payload, _ := json.Marshal(pushReq)
	resp, err := http.Post(base+"/v1/reviews/"+url.PathEscape(id)+"/push", "application/json", bytes.NewReader(payload))
	if err != nil {
		fatal(err)
	}
	defer resp.Body.Close()
	body, _ := io.ReadAll(resp.Body)
	if resp.StatusCode >= 300 {
		fatal(fmt.Errorf("push failed (%d): %s", resp.StatusCode, strings.TrimSpace(string(body))))
	}
	var res review.PushResult
	if err := json.Unmarshal(body, &res); err != nil {
		fatal(err)
	}
	fmt.Printf("%s %s/%s @ %s\n", res.Status, res.Remote, res.RemoteBranch, res.ShortHead)
	if res.BranchURL != "" {
		fmt.Printf("branch:  %s\n", res.BranchURL)
	}
	if res.PullRequest != nil {
		fmt.Printf("pr:      #%d %s\n", res.PullRequest.Number, res.PullRequest.URL)
	} else if *createPR {
		prReq := review.CreatePRRequest{
			Remote:       res.Remote,
			RemoteBranch: res.RemoteBranch,
			BaseRepo:     st.UpstreamRepo,
			BaseBranch:   st.UpstreamBaseBranch,
			Title:        strings.TrimSpace(*prTitle),
			Body:         strings.TrimSpace(*prBody),
			Draft:        *draft,
		}
		if prReq.Title == "" {
			prReq.Title = st.SuggestedPRTitle
		}
		if prReq.Body == "" {
			prReq.Body = st.SuggestedPRBody
		}
		prPayload, _ := json.Marshal(prReq)
		prResp, err := http.Post(base+"/v1/reviews/"+url.PathEscape(id)+"/pull-request", "application/json", bytes.NewReader(prPayload))
		if err != nil {
			fatal(err)
		}
		defer prResp.Body.Close()
		prOut, _ := io.ReadAll(prResp.Body)
		if prResp.StatusCode >= 300 {
			fatal(fmt.Errorf("pr create failed (%d): %s", prResp.StatusCode, strings.TrimSpace(string(prOut))))
		}
		var pr review.PullRequestInfo
		if err := json.Unmarshal(prOut, &pr); err != nil {
			fatal(err)
		}
		fmt.Printf("pr:      #%d %s\n", pr.Number, pr.URL)
	} else if res.CompareURL != "" {
		fmt.Printf("compare: %s\n", res.CompareURL)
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
