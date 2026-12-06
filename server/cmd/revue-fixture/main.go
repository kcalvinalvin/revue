package main

import (
	"context"
	"encoding/json"
	"flag"
	"fmt"
	"os"
	"path/filepath"

	"github.com/kcalvinalvin/revue/server/internal/diff"
)

func main() {
	repo := flag.String("repo", "/home/calvin/bitcoin-projects/btcd-utxocache-fresh-flag", "git repository path")
	name := flag.String("name", "btcd", "repository display name")
	base := flag.String("base", "05585e03", "base git ref")
	head := flag.String("head", "7fd507980a40c47ea5b826e407754260a6f209b7", "head git ref")
	out := flag.String("out", "", "output JSON path (stdout if empty)")
	flag.Parse()

	fix, err := diff.ExtractRange(context.Background(), *repo, *name, *base, *head)
	if err != nil {
		fmt.Fprintf(os.Stderr, "revue-fixture: %v\n", err)
		os.Exit(1)
	}

	b, err := json.Marshal(fix)
	if err != nil {
		fmt.Fprintf(os.Stderr, "revue-fixture: marshal: %v\n", err)
		os.Exit(1)
	}

	if *out == "" {
		_, _ = os.Stdout.Write(b)
		return
	}
	if err := os.MkdirAll(filepath.Dir(*out), 0755); err != nil {
		fmt.Fprintf(os.Stderr, "revue-fixture: mkdir: %v\n", err)
		os.Exit(1)
	}
	if err := os.WriteFile(*out, b, 0644); err != nil {
		fmt.Fprintf(os.Stderr, "revue-fixture: write: %v\n", err)
		os.Exit(1)
	}

	totalFiles := 0
	totalLines := 0
	for _, c := range fix.Commits {
		totalFiles += len(c.Files)
		for _, f := range c.Files {
			for _, h := range f.Hunks {
				totalLines += len(h.Lines)
			}
		}
	}
	fmt.Printf("wrote %s (%d bytes, %d commits, %d file diffs, %d hunk lines)\n",
		*out, len(b), len(fix.Commits), totalFiles, totalLines)
}
