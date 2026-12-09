package transcribe

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"mime/multipart"
	"net/http"
	"path/filepath"
	"strings"
	"time"
	"unicode/utf8"
)

// MaxAudioBytes caps uploaded audio payloads (25 MiB, ~70 minutes at 48 kbps AAC).
const MaxAudioBytes = 25 << 20

// ErrUnavailable indicates the upstream transcription daemon could not be reached or failed transiently.
var ErrUnavailable = errors.New("transcription backend unavailable")

// ErrAudioTooLarge indicates the uploaded audio exceeded MaxAudioBytes.
var ErrAudioTooLarge = errors.New("audio payload exceeds 25 MiB limit")

// Request describes one audio transcription request.
type Request struct {
	Audio    io.Reader
	Filename string
	Prompt   string
	Hints    []string
	Language string
}

// Result is returned by Transcribe and serialized to JSON by POST /v1/transcribe.
type Result struct {
	Text       string `json:"text"`
	Engine     string `json:"engine"`
	Model      string `json:"model,omitempty"`
	DurationMs int64  `json:"durationMs"`
}

// Status describes the live availability of the server transcription backend.
type Status struct {
	Available bool   `json:"available"`
	Engine    string `json:"engine"`
	Model     string `json:"model,omitempty"`
	Error     string `json:"error,omitempty"`
}

// Transcriber abstracts audio-to-text transcription for revued.
type Transcriber interface {
	Transcribe(ctx context.Context, req Request) (Result, error)
	Status(ctx context.Context) Status
}

// WhisperClient talks to a local whisper.cpp `whisper-server` over loopback HTTP.
type WhisperClient struct {
	BaseURL         string
	Model           string
	DefaultLanguage string
	HTTPClient      *http.Client
	HealthClient    *http.Client
}

// NewWhisperClient creates a WhisperClient targeting a local whisper-server instance.
func NewWhisperClient(baseURL, model string) *WhisperClient {
	return &WhisperClient{
		BaseURL:         strings.TrimRight(strings.TrimSpace(baseURL), "/"),
		Model:           strings.TrimSpace(model),
		DefaultLanguage: "en",
		HTTPClient: &http.Client{
			Timeout: 90 * time.Second,
		},
		HealthClient: &http.Client{
			Timeout: 1500 * time.Millisecond,
		},
	}
}

func (c *WhisperClient) httpClient() *http.Client {
	if c.HTTPClient != nil {
		return c.HTTPClient
	}
	return &http.Client{Timeout: 90 * time.Second}
}

func (c *WhisperClient) healthClient() *http.Client {
	if c.HealthClient != nil {
		return c.HealthClient
	}
	return &http.Client{Timeout: 1500 * time.Millisecond}
}

// Status probes whisper-server's GET /health endpoint.
func (c *WhisperClient) Status(ctx context.Context) Status {
	st := Status{
		Engine: "whisper",
		Model:  c.Model,
	}
	if c.BaseURL == "" {
		st.Error = "whisper URL not configured"
		return st
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, c.BaseURL+"/health", nil)
	if err != nil {
		st.Error = err.Error()
		return st
	}
	resp, err := c.healthClient().Do(req)
	if err != nil {
		st.Error = err.Error()
		return st
	}
	defer resp.Body.Close()
	_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 4096))
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		st.Error = fmt.Sprintf("whisper health returned HTTP %d", resp.StatusCode)
		return st
	}
	st.Available = true
	return st
}

// Transcribe posts audio to whisper-server's POST /inference endpoint and returns cleaned text.
func (c *WhisperClient) Transcribe(ctx context.Context, req Request) (Result, error) {
	if c.BaseURL == "" {
		return Result{}, fmt.Errorf("%w: whisper URL not configured", ErrUnavailable)
	}
	if req.Audio == nil {
		return Result{}, errors.New("missing audio reader")
	}

	filename := sanitizeFilename(req.Filename)
	language := NormalizeLanguage(req.Language, c.DefaultLanguage)
	prompt := BuildPrompt(req.Prompt, req.Hints)

	var body bytes.Buffer
	mw := multipart.NewWriter(&body)

	fw, err := mw.CreateFormFile("file", filename)
	if err != nil {
		return Result{}, fmt.Errorf("create audio form file: %w", err)
	}
	n, err := io.Copy(fw, io.LimitReader(req.Audio, MaxAudioBytes+1))
	if err != nil {
		return Result{}, fmt.Errorf("read audio payload: %w", err)
	}
	if n == 0 {
		return Result{}, errors.New("empty audio payload")
	}
	if n > MaxAudioBytes {
		return Result{}, ErrAudioTooLarge
	}

	fields := [][2]string{
		{"response_format", "json"},
		{"temperature", "0.0"},
		{"temperature_inc", "0.2"},
		{"language", language},
	}
	if prompt != "" {
		fields = append(fields, [2]string{"prompt", prompt})
	}
	for _, kv := range fields {
		if err := mw.WriteField(kv[0], kv[1]); err != nil {
			return Result{}, fmt.Errorf("write form field %s: %w", kv[0], err)
		}
	}
	if err := mw.Close(); err != nil {
		return Result{}, fmt.Errorf("close multipart payload: %w", err)
	}

	started := time.Now()
	httpReq, err := http.NewRequestWithContext(ctx, http.MethodPost, c.BaseURL+"/inference", &body)
	if err != nil {
		return Result{}, fmt.Errorf("build whisper request: %w", err)
	}
	httpReq.Header.Set("Content-Type", mw.FormDataContentType())

	resp, err := c.httpClient().Do(httpReq)
	if err != nil {
		if errors.Is(err, context.Canceled) || ctx.Err() == context.Canceled {
			return Result{}, context.Canceled
		}
		return Result{}, fmt.Errorf("%w: %v", ErrUnavailable, err)
	}
	defer resp.Body.Close()

	raw, err := io.ReadAll(io.LimitReader(resp.Body, 4<<20))
	if err != nil {
		return Result{}, fmt.Errorf("read whisper response: %w", err)
	}
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		msg := extractWhisperError(raw)
		if isInvalidAudioError(msg) {
			return Result{}, fmt.Errorf("invalid or unsupported audio: %s", msg)
		}
		if resp.StatusCode >= 500 {
			return Result{}, fmt.Errorf("%w: whisper-server HTTP %d: %s", ErrUnavailable, resp.StatusCode, msg)
		}
		return Result{}, fmt.Errorf("whisper-server HTTP %d: %s", resp.StatusCode, msg)
	}

	var parsed struct {
		Text  string `json:"text"`
		Error string `json:"error"`
	}
	if err := json.Unmarshal(raw, &parsed); err != nil {
		return Result{}, fmt.Errorf("parse whisper JSON response: %w", err)
	}
	if parsed.Error != "" {
		return Result{}, fmt.Errorf("whisper-server error: %s", parsed.Error)
	}

	return Result{
		Text:       CleanTranscript(parsed.Text),
		Engine:     "whisper",
		Model:      c.Model,
		DurationMs: time.Since(started).Milliseconds(),
	}, nil
}

// BuildPrompt constructs a concise initial prompt for Whisper conditioning from optional
// freeform context and code symbol hints, capped so it stays well within Whisper's 224-token prompt window.
func BuildPrompt(freeform string, hints []string) string {
	const (
		maxHints = 32
		maxRunes = 420
	)
	var parts []string
	if f := cleanSingleLine(freeform); f != "" {
		f = strings.TrimSpace(truncateUTF8(f, 200))
		parts = append(parts, f)
	}

	seen := make(map[string]struct{}, maxHints)
	var cleanHints []string
	for _, h := range hints {
		s := cleanSingleLine(h)
		rc := utf8.RuneCountInString(s)
		if rc < 2 || rc > 64 {
			continue
		}
		key := strings.ToLower(s)
		if _, dup := seen[key]; dup {
			continue
		}
		seen[key] = struct{}{}
		cleanHints = append(cleanHints, s)
		if len(cleanHints) >= maxHints {
			break
		}
	}
	if len(cleanHints) > 0 {
		parts = append(parts, strings.Join(cleanHints, ", "))
	}

	combined := strings.Join(parts, ". ")
	if utf8.RuneCountInString(combined) > maxRunes {
		cut := truncateUTF8(combined, maxRunes)
		if idx := strings.LastIndexAny(cut, ", "); idx > len(cut)/2 {
			cut = cut[:idx]
		}
		combined = strings.TrimRight(strings.TrimSpace(cut), ",.")
	}
	return combined
}

// NormalizeLanguage validates a short ISO-639-1 language code or "auto", falling back to defaultLang.
func NormalizeLanguage(raw, defaultLang string) string {
	lang := strings.ToLower(strings.TrimSpace(raw))
	if lang == "" {
		lang = strings.ToLower(strings.TrimSpace(defaultLang))
	}
	if lang == "" {
		return "en"
	}
	// Accept "auto" or short locale prefix like "en", "ko", "en-US" -> "en".
	if lang == "auto" {
		return "auto"
	}
	if idx := strings.IndexAny(lang, "-_"); idx > 0 {
		lang = lang[:idx]
	}
	if len(lang) < 2 || len(lang) > 8 {
		return "en"
	}
	for _, r := range lang {
		if r < 'a' || r > 'z' {
			return "en"
		}
	}
	return lang
}

// CleanTranscript trims whitespace and strips known Whisper non-speech placeholder tokens.
func CleanTranscript(raw string) string {
	s := strings.TrimSpace(raw)
	if s == "" {
		return ""
	}
	// Strip standalone whisper.cpp blank-audio / silence markers.
	lower := strings.ToLower(s)
	switch lower {
	case "[blank_audio]", "(blank audio)", "[silence]", "(silence)", "[no speech]", "(no speech)":
		return ""
	}
	// Collapse accidental internal runs of newlines/spaces into clean single spaces.
	fields := strings.Fields(s)
	return strings.Join(fields, " ")
}

func cleanSingleLine(s string) string {
	s = strings.ReplaceAll(s, "\r", " ")
	s = strings.ReplaceAll(s, "\n", " ")
	s = strings.ReplaceAll(s, "\t", " ")
	return strings.TrimSpace(s)
}

// sanitizeFilename maps arbitrary client filenames to a fixed safe stem + allowlisted audio extension
// so untrusted characters are never passed down to whisper-server or ffmpeg.
func sanitizeFilename(raw string) string {
	ext := strings.ToLower(filepath.Ext(strings.TrimSpace(raw)))
	switch ext {
	case ".m4a", ".wav", ".mp3", ".ogg", ".flac", ".caf", ".webm", ".aac", ".mp4":
		return "dictation" + ext
	default:
		return "dictation.m4a"
	}
}

func truncateUTF8(s string, maxRunes int) string {
	if maxRunes <= 0 {
		return ""
	}
	if utf8.RuneCountInString(s) <= maxRunes {
		return s
	}
	count := 0
	for i := range s {
		if count == maxRunes {
			return s[:i]
		}
		count++
	}
	return s
}

func extractWhisperError(raw []byte) string {
	var parsed struct {
		Error string `json:"error"`
	}
	if err := json.Unmarshal(raw, &parsed); err == nil && strings.TrimSpace(parsed.Error) != "" {
		return truncateUTF8(strings.TrimSpace(parsed.Error), 300)
	}
	return truncateUTF8(strings.TrimSpace(string(raw)), 300)
}

func isInvalidAudioError(msg string) bool {
	lower := strings.ToLower(msg)
	return strings.Contains(lower, "ffmpeg conversion failed") ||
		strings.Contains(lower, "failed to read audio") ||
		strings.Contains(lower, "invalid audio")
}
