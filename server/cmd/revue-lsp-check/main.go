package main

import (
	"context"
	"encoding/json"
	"flag"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/kcalvinalvin/revue/server/internal/lspcheck"
)

type probeSpec struct {
	Target        lspcheck.Target
	FallbackShell string
}

func main() {
	only := flag.String("only", "", "comma-separated subset of targets (go,rust,cpp,python,lean)")
	outJSON := flag.String("json", "", "optional path to write JSON report")
	flag.Parse()

	revueShells := "/home/calvin/bitcoin-projects/revue/server/shells"
	specs := []probeSpec{
		{
			Target: lspcheck.Target{
				Name:       "go",
				LanguageID: "go",
				WorkDir:    "/home/calvin/bitcoin-projects/btcd-utxocache-fresh-flag",
				ShellFile:  "/home/calvin/bitcoin-projects/btcd/shell.nix",
				LSPCommand: "gopls",
				FilePath:   "blockchain/utxocache.go",
				Line:       30, // 1-based 31: maps []map[wire.OutPoint]*UtxoEntry
				Character:  27,
				Timeout:    15 * time.Second,
			},
			FallbackShell: filepath.Join(revueShells, "go.nix"),
		},
		{
			Target: lspcheck.Target{
				Name:       "rust",
				LanguageID: "rust",
				WorkDir:    "/home/calvin/bitcoin-projects/rustreexo/rustreexo",
				ShellFile:  "/home/calvin/bitcoin-projects/rustreexo/shell.nix",
				LSPCommand: "rust-analyzer",
				FilePath:   "src/accumulator/stump.rs",
				Line:       52, // 1-based 53: Stump::new()
				Character:  16,
				Timeout:    60 * time.Second,
			},
			FallbackShell: filepath.Join(revueShells, "rust.nix"),
		},
		{
			Target: lspcheck.Target{
				Name:       "python",
				LanguageID: "python",
				WorkDir:    "/home/calvin/bitcoin-projects/pytreexo",
				ShellFile:  "/home/calvin/bitcoin-projects/pytreexo/shell.nix",
				LSPCommand: "pylsp",
				FilePath:   "pytreexo.py",
				Line:       33, // 1-based 34: for row in range(tree_rows(...))
				Character:  26,
				Timeout:    30 * time.Second,
			},
			FallbackShell: filepath.Join(revueShells, "python.nix"),
		},
		{
			Target: lspcheck.Target{
				Name:       "cpp",
				LanguageID: "cpp",
				WorkDir:    "/home/calvin/bitcoin-projects/bitcoin-core/bitcoin",
				ShellFile:  "/home/calvin/bitcoin-projects/bitcoin-core/shell.nix",
				LSPCommand: "clangd --compile-commands-dir=build",
				FilePath:   "src/txmempool.cpp",
				Line:       39, // 1-based 40: bool TestLockPointValidity(CChain& active_chain, ...)
				Character:  28,
				Timeout:    60 * time.Second,
			},
			FallbackShell: filepath.Join(revueShells, "bitcoin-core.nix"),
		},
		{
			Target: lspcheck.Target{
				Name:       "lean",
				LanguageID: "lean",
				WorkDir:    "/home/calvin/bitcoin-projects/lean-oracle/lean",
				ShellFile:  "/home/calvin/bitcoin-projects/lean-oracle/shell.nix",
				LSPCommand: "lake serve",
				FilePath:   "LeanOracleTests.lean",
				Line:       22, // 1-based 23: let (next, json) := handle 10 step state line
				Character:  23,
				Timeout:    60 * time.Second,
			},
		},
	}

	filter := map[string]bool{}
	if *only != "" {
		for _, item := range strings.Split(*only, ",") {
			filter[strings.TrimSpace(item)] = true
		}
	}

	var results []lspcheck.Result
	for _, spec := range specs {
		if len(filter) > 0 && !filter[spec.Target.Name] {
			continue
		}
		fmt.Printf("[A2] probing %-6s using repo shell %s ...\n", spec.Target.Name, spec.Target.ShellFile)
		res := lspcheck.RunProbe(context.Background(), spec.Target)
		results = append(results, res)
		printResult(res)

		if !res.OK && spec.FallbackShell != "" {
			fb := spec.Target
			fb.Name = spec.Target.Name + " (server shell)"
			fb.ShellFile = spec.FallbackShell
			fmt.Printf("[A2] repo shell failed; probing %-6s using server-owned shell %s ...\n", spec.Target.Name, fb.ShellFile)
			fbRes := lspcheck.RunProbe(context.Background(), fb)
			results = append(results, fbRes)
			printResult(fbRes)
		}
	}

	if *outJSON != "" {
		b, _ := json.MarshalIndent(results, "", "  ")
		_ = os.WriteFile(*outJSON, b, 0644)
	}
}

func printResult(r lspcheck.Result) {
	if r.OK {
		fmt.Printf("  PASS %-22s %5d ms -> %s:%d\n", r.Name, r.DurationMs, r.TargetURI, r.TargetLine+1)
	} else {
		fmt.Printf("  FAIL %-22s %5d ms -> %s\n", r.Name, r.DurationMs, r.Error)
	}
}
