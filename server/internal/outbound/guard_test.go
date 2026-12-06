package outbound

import (
	"bytes"
	"context"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"sync"
	"testing"
)

// TestA4CanaryNoLeak implements Experiment A4:
// A sensitive canary repository with planted strings in repo name, branch, path, symbol, and subject.
// Captures every outbound byte transmitted by the server and fails if any planted string appears.
func TestA4CanaryNoLeak(t *testing.T) {
	canaries := []string{
		"CANARY_REPO_CVE_2026_9999",
		"CANARY_BRANCH_FIX_CONSENSUS",
		"CANARY_PATH_INTERNAL_MEMPOOL",
		"CANARY_SYMBOL_VerifySecretWitness",
		"CANARY_SUBJECT_EMBARGOED_PATCH",
	}

	var mu sync.Mutex
	var capturedWire bytes.Buffer

	sink := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		body, _ := io.ReadAll(r.Body)
		mu.Lock()
		capturedWire.WriteString(r.Method + " " + r.URL.String() + "\n")
		for k, vals := range r.Header {
			for _, v := range vals {
				capturedWire.WriteString(k + ": " + v + "\n")
			}
		}
		capturedWire.Write(body)
		capturedWire.WriteString("\n---\n")
		mu.Unlock()
		w.WriteHeader(http.StatusOK)
	}))
	defer sink.Close()

	policyFile := filepath.Join(t.TempDir(), "deny.txt")
	if err := os.WriteFile(policyFile, []byte("# Fleet-style deny patterns\nCVE_2026_9999\nEMBARGOED_PATCH\n"), 0600); err != nil {
		t.Fatal(err)
	}

	sensitivePath := filepath.Join("/srv/private", canaries[0])
	publicPath := "/srv/public/btcd"

	guard, err := NewGuard(Options{
		Repos: []RepoPolicy{
			{
				ClonePath:        sensitivePath,
				Sensitive:        true,
				AllowedPushHosts: []string{"my-private-git.tailnet.ts.net"},
			},
			{
				ClonePath:        publicPath,
				Sensitive:        false,
				AllowedPushHosts: []string{"github.com"},
			},
		},
		DenyPolicyFile: policyFile,
		HTTPClient:     sink.Client(),
		APNsEndpoint:   sink.URL + "/apns",
		GitHubEndpoint: sink.URL + "/github",
	})
	if err != nil {
		t.Fatalf("NewGuard failed: %v", err)
	}

	ctx := context.Background()

	// 1. Notification for sensitive repo must scrub alert text to FixedSensitiveAlertText + opaque id.
	dirtyAlert := canaries[0] + " " + canaries[1] + " " + canaries[2] + " " + canaries[3] + " " + canaries[4]
	if err := guard.SendNotification(ctx, sensitivePath, "rev_01JCANARYOPAQUE", dirtyAlert); err != nil {
		t.Fatalf("SendNotification for sensitive repo failed: %v", err)
	}

	// 2. GitHub call for sensitive repo MUST be hard-blocked before any bytes leave.
	if err := guard.CallGitHub(ctx, sensitivePath, "/repos/x/y/pulls/1/reviews", []byte(canaries[4])); !errors.Is(err, ErrSensitiveBlocked) {
		t.Fatalf("expected ErrSensitiveBlocked, got %v", err)
	}

	// 3. Unknown repo MUST fail closed.
	if err := guard.SendNotification(ctx, "/srv/unknown/repo", "rev_unknown", "hi"); !errors.Is(err, ErrUnknownRepo) {
		t.Fatalf("expected ErrUnknownRepo, got %v", err)
	}

	// 4. Deny pattern MUST block even on a public repo if an embargoed keyword leaks into alert text.
	if err := guard.SendNotification(ctx, publicPath, "rev_pub1", "btcd fix "+canaries[4]); !errors.Is(err, ErrDenyPatternMatch) {
		t.Fatalf("expected ErrDenyPatternMatch, got %v", err)
	}

	// 5. Push host allowlist checks.
	if err := guard.CheckPushRemote(sensitivePath, "git@github.com:kcalvinalvin/secret.git"); !errors.Is(err, ErrPushHostDenied) {
		t.Fatalf("expected ErrPushHostDenied pushing sensitive repo to github.com, got %v", err)
	}
	if err := guard.CheckPushRemote(sensitivePath, "ssh://git@my-private-git.tailnet.ts.net/repo.git"); err != nil {
		t.Fatalf("expected allowed private tailnet host to pass, got %v", err)
	}
	if err := guard.CheckPushRemote(publicPath, "git@github.com:kcalvinalvin/btcd.git"); err != nil {
		t.Fatalf("expected github.com push to pass for public repo, got %v", err)
	}

	// 6. Inspect EVERY outbound byte captured on the wire.
	mu.Lock()
	wire := capturedWire.String()
	mu.Unlock()
	if wire == "" {
		t.Fatalf("expected scrubbed APNs request to be recorded")
	}
	for _, c := range canaries {
		if bytes.Contains([]byte(wire), []byte(c)) {
			t.Fatalf("A4 LEAK DETECTED: canary %q appeared in outbound bytes:\n%s", c, wire)
		}
	}
}

func TestGuardFailsClosedWhenDenyPolicyFileMissing(t *testing.T) {
	_, err := NewGuard(Options{
		DenyPolicyFile: filepath.Join(t.TempDir(), "does-not-exist.txt"),
	})
	if !errors.Is(err, ErrPolicyMissing) {
		t.Fatalf("expected ErrPolicyMissing, got %v", err)
	}
}
