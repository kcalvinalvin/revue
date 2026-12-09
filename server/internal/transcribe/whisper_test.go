package transcribe

import (
	"bytes"
	"context"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"unicode/utf8"
)

func TestBuildPromptAndCleanTranscript(t *testing.T) {
	got := BuildPrompt("", []string{"utreexo", "Utreexo", "BlockHeader", "a", "   ", "ValidateProof\n"})
	want := "utreexo, BlockHeader, ValidateProof"
	if got != want {
		t.Fatalf("BuildPrompt = %q, want %q", got, want)
	}

	// Ensure multi-byte UTF-8 truncation never splits a rune.
	koreanFreeform := strings.Repeat("가나다라마", 60) // 300 runes, 900 bytes
	koreanHints := []string{strings.Repeat("비트코인", 10), strings.Repeat("유트릭소", 10)}
	cappedUTF8 := BuildPrompt(koreanFreeform, koreanHints)
	if !utf8.ValidString(cappedUTF8) {
		t.Fatalf("BuildPrompt produced invalid UTF-8: %q", cappedUTF8)
	}
	if utf8.RuneCountInString(cappedUTF8) > 420 {
		t.Fatalf("expected BuildPrompt <= 420 runes, got %d", utf8.RuneCountInString(cappedUTF8))
	}

	longHints := make([]string, 0, 50)
	for i := 0; i < 50; i++ {
		longHints = append(longHints, "VeryLongSymbolIdentifierNameForTesting_"+strings.Repeat("x", 10)+string(rune('a'+(i%26))))
	}
	capped := BuildPrompt("reviewing consensus", longHints)
	if utf8.RuneCountInString(capped) > 420 {
		t.Fatalf("expected BuildPrompt capped <= 420 runes, got %d (%q)", utf8.RuneCountInString(capped), capped)
	}

	for _, blank := range []string{"", "   \n ", "[BLANK_AUDIO]", " (silence) "} {
		if out := CleanTranscript(blank); out != "" {
			t.Fatalf("CleanTranscript(%q) = %q, want empty", blank, out)
		}
	}
	if out := CleanTranscript("  check   BlockHeader\n  validation  "); out != "check BlockHeader validation" {
		t.Fatalf("CleanTranscript whitespace normalization failed: %q", out)
	}
}

func TestSanitizeFilename(t *testing.T) {
	cases := [][2]string{
		{"clip.m4a", "dictation.m4a"},
		{"../../weird\";rm -rf /.WAV", "dictation.wav"},
		{"malicious.sh", "dictation.m4a"},
		{"", "dictation.m4a"},
		{"voice.caf", "dictation.caf"},
	}
	for _, tc := range cases {
		if got := sanitizeFilename(tc[0]); got != tc[1] {
			t.Fatalf("sanitizeFilename(%q) = %q, want %q", tc[0], got, tc[1])
		}
	}
}

func TestNormalizeLanguage(t *testing.T) {
	cases := [][3]string{
		{"", "en", "en"},
		{"en-US", "en", "en"},
		{"ko_KR", "en", "ko"},
		{"auto", "en", "auto"},
		{"123!bad", "en", "en"},
	}
	for _, tc := range cases {
		if got := NormalizeLanguage(tc[0], tc[1]); got != tc[2] {
			t.Fatalf("NormalizeLanguage(%q, %q) = %q, want %q", tc[0], tc[1], got, tc[2])
		}
	}
}

func TestWhisperClientTranscribeAndStatus(t *testing.T) {
	var (
		gotFilename string
		gotAudio    []byte
		gotPrompt   string
		gotLang     string
		gotFormat   string
	)
	mock := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/health":
			w.Header().Set("Content-Type", "application/json")
			_, _ = w.Write([]byte(`{"status":"ok"}`))
		case "/inference":
			if err := r.ParseMultipartForm(4 << 20); err != nil {
				http.Error(w, err.Error(), http.StatusBadRequest)
				return
			}
			f, hdr, err := r.FormFile("file")
			if err != nil {
				http.Error(w, err.Error(), http.StatusBadRequest)
				return
			}
			defer f.Close()
			gotFilename = hdr.Filename
			gotAudio, _ = io.ReadAll(f)
			gotPrompt = r.FormValue("prompt")
			gotLang = r.FormValue("language")
			gotFormat = r.FormValue("response_format")

			w.Header().Set("Content-Type", "application/json")
			_, _ = w.Write([]byte(`{"text":"  Rename BlockHeader to HeaderView.\n"}`))
		default:
			http.NotFound(w, r)
		}
	}))
	defer mock.Close()

	client := NewWhisperClient(mock.URL, "large-v3-turbo-q8_0")
	st := client.Status(context.Background())
	if !st.Available || st.Engine != "whisper" || st.Model != "large-v3-turbo-q8_0" {
		t.Fatalf("unexpected status: %+v", st)
	}

	res, err := client.Transcribe(context.Background(), Request{
		Audio:    bytes.NewReader([]byte("FAKE-AUDIO-BYTES")),
		Filename: "../../untrusted-name.m4a",
		Hints:    []string{"BlockHeader", "HeaderView"},
		Language: "en-US",
	})
	if err != nil {
		t.Fatalf("Transcribe failed: %v", err)
	}
	if res.Text != "Rename BlockHeader to HeaderView." {
		t.Fatalf("unexpected transcript: %q", res.Text)
	}
	if res.Engine != "whisper" || res.Model != "large-v3-turbo-q8_0" {
		t.Fatalf("unexpected metadata: %+v", res)
	}
	if gotFilename != "dictation.m4a" || string(gotAudio) != "FAKE-AUDIO-BYTES" {
		t.Fatalf("unexpected uploaded audio: name=%q bytes=%q", gotFilename, string(gotAudio))
	}
	if gotPrompt != "BlockHeader, HeaderView" || gotLang != "en" || gotFormat != "json" {
		t.Fatalf("unexpected form fields: prompt=%q lang=%q format=%q", gotPrompt, gotLang, gotFormat)
	}
}

func TestWhisperClientInvalidAudioNotUnavailable(t *testing.T) {
	mock := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(http.StatusInternalServerError)
		_, _ = w.Write([]byte(`{"error":"FFmpeg conversion failed."}`))
	}))
	defer mock.Close()

	client := NewWhisperClient(mock.URL, "large-v3-turbo-q8_0")
	_, err := client.Transcribe(context.Background(), Request{
		Audio: bytes.NewReader([]byte("corrupt")),
	})
	if err == nil {
		t.Fatal("expected error for corrupt audio")
	}
	if errors.Is(err, ErrUnavailable) {
		t.Fatalf("corrupt audio should not be classified as ErrUnavailable: %v", err)
	}
	if !strings.Contains(err.Error(), "FFmpeg conversion failed") {
		t.Fatalf("unexpected error message: %v", err)
	}
}

func TestWhisperClientCanceledAndUnavailable(t *testing.T) {
	// Closed server guarantees connection refused.
	dead := httptest.NewServer(http.NotFoundHandler())
	deadURL := dead.URL
	dead.Close()

	client := NewWhisperClient(deadURL, "large-v3-turbo-q8_0")
	st := client.Status(context.Background())
	if st.Available {
		t.Fatalf("expected unavailable status, got %+v", st)
	}
	_, err := client.Transcribe(context.Background(), Request{
		Audio: bytes.NewReader([]byte("x")),
	})
	if !errors.Is(err, ErrUnavailable) {
		t.Fatalf("expected ErrUnavailable, got %v", err)
	}

	canceledCtx, cancel := context.WithCancel(context.Background())
	cancel()
	_, err = client.Transcribe(canceledCtx, Request{
		Audio: bytes.NewReader([]byte("x")),
	})
	if !errors.Is(err, context.Canceled) {
		t.Fatalf("expected context.Canceled, got %v", err)
	}
}
