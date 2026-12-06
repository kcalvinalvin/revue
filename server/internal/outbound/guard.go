package outbound

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"strings"
)

const FixedSensitiveAlertText = "New review ready"

var (
	ErrUnknownRepo      = errors.New("outbound: unknown repository (fail closed)")
	ErrSensitiveBlocked = errors.New("outbound: GitHub egress blocked for sensitive repository")
	ErrDenyPatternMatch = errors.New("outbound: payload matched deny pattern")
	ErrPushHostDenied   = errors.New("outbound: remote host not in repository push allowlist")
	ErrPolicyMissing    = errors.New("outbound: deny-pattern policy file missing (fail closed)")
)

// RepoPolicy configures sensitivity and push-host allowlists for one local clone path.
type RepoPolicy struct {
	ClonePath        string   `json:"clonePath"`
	Sensitive        bool     `json:"sensitive"`
	AllowedPushHosts []string `json:"allowedPushHosts"`
}

// NotificationPayload is the exact JSON sent to APNs (or test relay).
type NotificationPayload struct {
	ReviewID string `json:"reviewId"`
	Alert    string `json:"alert"`
}

// Guard is the single server egress boundary for APNs notifications, GitHub API calls,
// and push-host enforcement. Any unknown repo or missing deny-pattern file fails closed.
type Guard struct {
	repos        map[string]RepoPolicy
	denyPatterns []*regexp.Regexp
	client       *http.Client
	apnsEndpoint string
	ghEndpoint   string
}

// Options configures a Guard.
type Options struct {
	Repos          []RepoPolicy
	DenyPolicyFile string   // Optional path to newline-delimited regex deny patterns; if set and missing -> fail closed
	DenyPatterns   []string // Inline regex deny patterns
	HTTPClient     *http.Client
	APNsEndpoint   string
	GitHubEndpoint string
}

// NewGuard constructs an outbound Guard and fails closed if the configured policy file cannot be read.
func NewGuard(opts Options) (*Guard, error) {
	repos := make(map[string]RepoPolicy, len(opts.Repos))
	for _, r := range opts.Repos {
		clean := filepath.Clean(r.ClonePath)
		hosts := r.AllowedPushHosts
		if len(hosts) == 0 && !r.Sensitive {
			hosts = []string{"github.com"}
		}
		r.ClonePath = clean
		r.AllowedPushHosts = hosts
		repos[clean] = r
	}

	rawPatterns := append([]string(nil), opts.DenyPatterns...)
	if opts.DenyPolicyFile != "" {
		b, err := os.ReadFile(opts.DenyPolicyFile)
		if err != nil {
			return nil, fmt.Errorf("%w: %v", ErrPolicyMissing, err)
		}
		for _, line := range strings.Split(string(b), "\n") {
			line = strings.TrimSpace(line)
			if line == "" || strings.HasPrefix(line, "#") {
				continue
			}
			rawPatterns = append(rawPatterns, line)
		}
	}

	compiled := make([]*regexp.Regexp, 0, len(rawPatterns))
	for _, p := range rawPatterns {
		re, err := regexp.Compile("(?i)" + p)
		if err != nil {
			return nil, fmt.Errorf("compile deny pattern %q: %w", p, err)
		}
		compiled = append(compiled, re)
	}

	client := opts.HTTPClient
	if client == nil {
		client = http.DefaultClient
	}

	return &Guard{
		repos:        repos,
		denyPatterns: compiled,
		client:       client,
		apnsEndpoint: opts.APNsEndpoint,
		ghEndpoint:   opts.GitHubEndpoint,
	}, nil
}

func (g *Guard) lookup(clonePath string) (RepoPolicy, error) {
	pol, ok := g.repos[filepath.Clean(clonePath)]
	if !ok {
		return RepoPolicy{}, fmt.Errorf("%w: %s", ErrUnknownRepo, clonePath)
	}
	return pol, nil
}

func (g *Guard) checkDenyPatterns(data []byte) error {
	for _, re := range g.denyPatterns {
		if re.Match(data) {
			return fmt.Errorf("%w: %s", ErrDenyPatternMatch, re.String())
		}
	}
	return nil
}

// SendNotification transmits an alert through the single egress boundary.
// Sensitive repos ALWAYS send FixedSensitiveAlertText + opaque ReviewID only.
func (g *Guard) SendNotification(ctx context.Context, clonePath, opaqueReviewID, nonSensitiveAlert string) error {
	pol, err := g.lookup(clonePath)
	if err != nil {
		return err
	}
	if strings.ContainsAny(opaqueReviewID, " /\r\n\t") || opaqueReviewID == "" {
		return fmt.Errorf("outbound: review id must be a non-empty opaque token")
	}

	alertText := nonSensitiveAlert
	if pol.Sensitive {
		alertText = FixedSensitiveAlertText
	}
	payload := NotificationPayload{
		ReviewID: opaqueReviewID,
		Alert:    alertText,
	}
	body, err := json.Marshal(payload)
	if err != nil {
		return err
	}
	if err := g.checkDenyPatterns(body); err != nil {
		return err
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, g.apnsEndpoint, bytes.NewReader(body))
	if err != nil {
		return err
	}
	req.Header.Set("Content-Type", "application/json")
	resp, err := g.client.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode >= 300 {
		return fmt.Errorf("outbound: apns status %d", resp.StatusCode)
	}
	return nil
}

// CallGitHub performs an outbound GitHub API POST for a non-sensitive repo only.
func (g *Guard) CallGitHub(ctx context.Context, clonePath, path string, body []byte) error {
	pol, err := g.lookup(clonePath)
	if err != nil {
		return err
	}
	if pol.Sensitive {
		return fmt.Errorf("%w: %s", ErrSensitiveBlocked, pol.ClonePath)
	}
	if err := g.checkDenyPatterns(body); err != nil {
		return err
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, strings.TrimRight(g.ghEndpoint, "/")+path, bytes.NewReader(body))
	if err != nil {
		return err
	}
	req.Header.Set("Content-Type", "application/json")
	resp, err := g.client.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode >= 300 {
		return fmt.Errorf("outbound: github status %d", resp.StatusCode)
	}
	return nil
}

// CheckPushRemote verifies that remoteURL targets a host explicitly allowed for clonePath.
func (g *Guard) CheckPushRemote(clonePath, remoteURL string) error {
	pol, err := g.lookup(clonePath)
	if err != nil {
		return err
	}
	host, err := ExtractRemoteHost(remoteURL)
	if err != nil {
		return err
	}
	for _, allowed := range pol.AllowedPushHosts {
		if strings.EqualFold(host, allowed) {
			return nil
		}
	}
	return fmt.Errorf("%w: host %q not in %v", ErrPushHostDenied, host, pol.AllowedPushHosts)
}

// ExtractRemoteHost parses SSH SCP-like (git@host:org/repo.git) and standard URL remotes.
func ExtractRemoteHost(remoteURL string) (string, error) {
	remoteURL = strings.TrimSpace(remoteURL)
	if remoteURL == "" {
		return "", fmt.Errorf("empty remote URL")
	}
	if strings.Contains(remoteURL, "://") {
		u, err := url.Parse(remoteURL)
		if err != nil {
			return "", fmt.Errorf("parse remote URL %q: %w", remoteURL, err)
		}
		if u.Hostname() == "" {
			return "", fmt.Errorf("remote URL %q has no host", remoteURL)
		}
		return u.Hostname(), nil
	}
	// SCP-like syntax: [user@]host:path
	colon := strings.IndexByte(remoteURL, ':')
	if colon <= 0 {
		return "", fmt.Errorf("unsupported local or malformed remote %q", remoteURL)
	}
	hostPart := remoteURL[:colon]
	if at := strings.LastIndexByte(hostPart, '@'); at >= 0 {
		hostPart = hostPart[at+1:]
	}
	if hostPart == "" {
		return "", fmt.Errorf("remote %q has empty host", remoteURL)
	}
	return hostPart, nil
}
