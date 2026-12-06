package main

import (
	"bytes"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"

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
	default:
		usage()
		os.Exit(2)
	}
}

func usage() {
	fmt.Fprintln(os.Stderr, "usage: revue <send|status> [--server http://127.0.0.1:8790] [--repo .] [--branch <name>] [--base <ref>]")
}

func runSend(args []string) {
	fs := flag.NewFlagSet("send", flag.ExitOnError)
	serverURL := fs.String("server", defaultServerURL(), "revued base URL")
	repo := fs.String("repo", ".", "git repository path")
	branch := fs.String("branch", "", "branch name (defaults to HEAD)")
	base := fs.String("base", "", "base ref (defaults to merge-base with origin/HEAD)")
	_ = fs.Parse(args)

	absRepo, err := filepath.Abs(*repo)
	if err != nil {
		fatal(err)
	}
	payload, _ := json.Marshal(map[string]string{
		"repoPath": absRepo,
		"branch":   *branch,
		"baseRef":  *base,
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
	fmt.Printf("registered %s (%s @ %s, base %s)\n", reg.ID, reg.RepoName, reg.Branch, reg.BaseRef)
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
			fmt.Printf("%s %-14s %-28s %-24s commits=%d (yes=%d no=%d pending=%d)\n",
				mark, r.ID, r.RepoName, r.Branch, r.CommitCount, r.Approved, r.Rejected, r.Pending)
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
	fmt.Printf("%s (%s @ %s)\n", detail.RepoName, detail.ID, detail.Branch)
	for i, c := range detail.Commits {
		fmt.Printf("  %2d. [%-9s] %s %s\n", i+1, c.Decision, c.ShortSHA, c.Subject)
	}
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
