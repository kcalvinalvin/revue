package main

import (
	"encoding/json"
	"flag"
	"fmt"
	"log"
	"net/http"
	"os"
	"strings"
	"time"

	"github.com/kcalvinalvin/revue/server/internal/api"
	"github.com/kcalvinalvin/revue/server/internal/diff"
	"github.com/kcalvinalvin/revue/server/internal/tunables"
)

func main() {
	listen := flag.String("listen", "127.0.0.1:8790", "loopback listen address")
	fixturePath := flag.String("fixture", "", "path to Stage 1 review fixture JSON")
	tunablesPath := flag.String("tunables", "", "optional path to tunables JSON override")
	allowedUser := flag.String("allowed-user", "", "required Tailscale-User-Login header (optional in local dev)")
	tokenFile := flag.String("token-file", "", "optional path to bearer token file (mode 0600)")
	flag.Parse()

	var fix *diff.ReviewFixture
	if *fixturePath != "" {
		b, err := os.ReadFile(*fixturePath)
		if err != nil {
			log.Fatalf("read fixture %s: %v", *fixturePath, err)
		}
		var parsed diff.ReviewFixture
		if err := json.Unmarshal(b, &parsed); err != nil {
			log.Fatalf("parse fixture %s: %v", *fixturePath, err)
		}
		fix = &parsed
	}

	t := tunables.Default()
	if *tunablesPath != "" {
		b, err := os.ReadFile(*tunablesPath)
		if err != nil {
			log.Fatalf("read tunables %s: %v", *tunablesPath, err)
		}
		if err := json.Unmarshal(b, &t); err != nil {
			log.Fatalf("parse tunables %s: %v", *tunablesPath, err)
		}
	}

	var token string
	if *tokenFile != "" {
		fi, err := os.Stat(*tokenFile)
		if err != nil {
			log.Fatalf("stat token file: %v", err)
		}
		if fi.Mode().Perm()&0077 != 0 {
			log.Fatalf("refusing token file %s with group/world permissions %o", *tokenFile, fi.Mode().Perm())
		}
		b, err := os.ReadFile(*tokenFile)
		if err != nil {
			log.Fatalf("read token file: %v", err)
		}
		token = strings.TrimSpace(string(b))
	}

	srv := api.NewServer(api.Config{
		AllowedTailscaleUser: *allowedUser,
		BearerToken:          token,
		Tunables:             t,
		Fixture:              fix,
		HeartbeatInterval:    15 * time.Second,
	})

	httpSrv := &http.Server{
		Addr:              *listen,
		Handler:           srv,
		ReadHeaderTimeout: 10 * time.Second,
	}
	fmt.Printf("revued listening on http://%s (publish via: tailscale serve --bg --https=9443 http://%s)\n", *listen, *listen)
	log.Fatal(httpSrv.ListenAndServe())
}
