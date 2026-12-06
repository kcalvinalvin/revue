package main

import (
	"context"
	"flag"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/kcalvinalvin/revue/server/internal/heads"
)

func main() {
	home, _ := os.UserHomeDir()
	stateDir := flag.String("state", filepath.Join(home, ".local/share/revue"), "state directory for bare mirrors and heads-log.jsonl")
	login := flag.String("login", "kcalvinalvin", "GitHub username whose open/commented/reviewed PRs are saved")
	reposCSV := flag.String("repos", "utreexo/utreexo,utreexo/utreexod,btcsuite/btcd,utreexo/rustreexo,bitcoin/bitcoin", "comma-separated owner/repo list")
	timeout := flag.Duration("timeout", 3*time.Minute, "overall sync timeout")
	flag.Parse()

	var repos []string
	for _, r := range strings.Split(*reposCSV, ",") {
		if s := strings.TrimSpace(r); s != "" {
			repos = append(repos, s)
		}
	}

	ctx, cancel := context.WithTimeout(context.Background(), *timeout)
	defer cancel()

	saver := &heads.Saver{StateDir: *stateDir}
	res, err := saver.Sync(ctx, *login, repos)
	if err != nil {
		fmt.Fprintf(os.Stderr, "revue-heads: %v\n", err)
		os.Exit(1)
	}
	fmt.Printf("revue-heads: checked=%d saved=%d skipped=%d errors=%d\n",
		res.Checked, res.Saved, res.Skipped, len(res.Errors))
	for _, e := range res.Errors {
		fmt.Fprintf(os.Stderr, "  error: %s\n", e)
	}
	if len(res.Errors) > 0 {
		os.Exit(1)
	}
}
