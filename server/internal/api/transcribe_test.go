package api

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"mime/multipart"
	"net/http"
	"net/http/httptest"
	"testing"

	"github.com/kcalvinalvin/revue/server/internal/transcribe"
)

type mockTranscriber struct {
	status transcribe.Status
	fn     func(ctx context.Context, req transcribe.Request) (transcribe.Result, error)
}

func (m mockTranscriber) Status(ctx context.Context) transcribe.Status {
	return m.status
}

func (m mockTranscriber) Transcribe(ctx context.Context, req transcribe.Request) (transcribe.Result, error) {
	return m.fn(ctx, req)
}

func TestTranscribeEndpoints(t *testing.T) {
	var (
		gotHints    []string
		gotLang     string
		gotFilename string
		gotAudio    []byte
	)
	srv := NewServer(Config{
		AllowedTailscaleUser: "calvin@example.com",
		Transcriber: mockTranscriber{
			status: transcribe.Status{
				Available: true,
				Engine:    "whisper",
				Model:     "large-v3-turbo-q8_0",
			},
			fn: func(ctx context.Context, req transcribe.Request) (transcribe.Result, error) {
				gotHints = req.Hints
				gotLang = req.Language
				gotFilename = req.Filename
				gotAudio, _ = io.ReadAll(req.Audio)
				return transcribe.Result{
					Text:       "Check ValidateProof for nil roots.",
					Engine:     "whisper",
					Model:      "large-v3-turbo-q8_0",
					DurationMs: 412,
				}, nil
			},
		},
	})
	ts := httptest.NewServer(srv)
	defer ts.Close()

	// Auth enforced on /v1/transcribe/status
	resp, err := http.Get(ts.URL + "/v1/transcribe/status")
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusForbidden {
		t.Fatalf("want 403 without Tailscale-User-Login, got %d", resp.StatusCode)
	}

	// Authorized status check
	req, _ := http.NewRequest(http.MethodGet, ts.URL+"/v1/transcribe/status", nil)
	req.Header.Set("Tailscale-User-Login", "calvin@example.com")
	resp, err = http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("want 200 status, got %d", resp.StatusCode)
	}
	var st transcribe.Status
	if err := json.NewDecoder(resp.Body).Decode(&st); err != nil {
		t.Fatal(err)
	}
	if !st.Available || st.Engine != "whisper" || st.Model != "large-v3-turbo-q8_0" {
		t.Fatalf("unexpected transcribe status: %+v", st)
	}

	// Multipart POST /v1/transcribe
	var body bytes.Buffer
	mw := multipart.NewWriter(&body)
	fw, err := mw.CreateFormFile("file", "note.m4a")
	if err != nil {
		t.Fatal(err)
	}
	_, _ = fw.Write([]byte("AUDIO-DATA"))
	_ = mw.WriteField("language", "en")
	_ = mw.WriteField("hints", `["ValidateProof","utreexo"]`)
	_ = mw.Close()

	postReq, _ := http.NewRequest(http.MethodPost, ts.URL+"/v1/transcribe", &body)
	postReq.Header.Set("Tailscale-User-Login", "calvin@example.com")
	postReq.Header.Set("Content-Type", mw.FormDataContentType())
	postResp, err := http.DefaultClient.Do(postReq)
	if err != nil {
		t.Fatal(err)
	}
	defer postResp.Body.Close()
	if postResp.StatusCode != http.StatusOK {
		raw, _ := io.ReadAll(postResp.Body)
		t.Fatalf("want 200 transcribe, got %d: %s", postResp.StatusCode, string(raw))
	}
	var res transcribe.Result
	if err := json.NewDecoder(postResp.Body).Decode(&res); err != nil {
		t.Fatal(err)
	}
	if res.Text != "Check ValidateProof for nil roots." || res.Engine != "whisper" {
		t.Fatalf("unexpected transcribe result: %+v", res)
	}
	if gotFilename != "note.m4a" || string(gotAudio) != "AUDIO-DATA" || gotLang != "en" {
		t.Fatalf("unexpected request forwarded: file=%q audio=%q lang=%q", gotFilename, string(gotAudio), gotLang)
	}
	if len(gotHints) != 2 || gotHints[0] != "ValidateProof" || gotHints[1] != "utreexo" {
		t.Fatalf("unexpected hints forwarded: %#v", gotHints)
	}
}

func TestTranscribeUnavailableReturns503(t *testing.T) {
	srv := NewServer(Config{
		Transcriber: mockTranscriber{
			fn: func(ctx context.Context, req transcribe.Request) (transcribe.Result, error) {
				return transcribe.Result{}, fmt.Errorf("%w: connection refused", transcribe.ErrUnavailable)
			},
		},
	})
	ts := httptest.NewServer(srv)
	defer ts.Close()

	var body bytes.Buffer
	mw := multipart.NewWriter(&body)
	fw, _ := mw.CreateFormFile("file", "note.m4a")
	_, _ = fw.Write([]byte("x"))
	_ = mw.Close()

	req, _ := http.NewRequest(http.MethodPost, ts.URL+"/v1/transcribe", &body)
	req.Header.Set("Content-Type", mw.FormDataContentType())
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusServiceUnavailable {
		t.Fatalf("want 503 when whisper unavailable, got %d", resp.StatusCode)
	}
}
