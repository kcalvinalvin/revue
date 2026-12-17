package agentedit

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	"github.com/kcalvinalvin/revue/server/internal/review"
)

const (
	DefaultQwenURL       = "http://127.0.0.1:8000"
	DefaultQwenModel     = "qwen4-35b-a3b-uncensored"
	DefaultQwenModelName = "Qwen4 35B-A3B"
	DefaultQwenEffort    = "off"

	maxQwenToolRounds    = 8
	maxQwenToolOutputLen = 20 * 1024
	maxQwenReadLines     = 400
	defaultQwenReadLines = 250
)

// QwenSupportedEfforts lists the native thinking effort levels accepted by Qwen4's chat template.
var QwenSupportedEfforts = []string{"off", "low", "high", "xhigh"}

// QwenConfig configures the direct local OpenAI-compatible Qwen endpoint (e.g. llama-swap / llama-server).
type QwenConfig struct {
	BaseURL    string
	APIKey     string
	Model      string
	ModelName  string
	HTTPClient *http.Client
}

// Enabled reports whether a local Qwen endpoint URL is configured.
func (c QwenConfig) Enabled() bool {
	return strings.TrimSpace(c.BaseURL) != ""
}

// ResolvedModel returns the configured model ID or DefaultQwenModel.
func (c QwenConfig) ResolvedModel() string {
	if m := strings.TrimSpace(c.Model); m != "" {
		return m
	}
	return DefaultQwenModel
}

// ResolvedModelName returns the display name for the configured Qwen model.
func (c QwenConfig) ResolvedModelName() string {
	if n := strings.TrimSpace(c.ModelName); n != "" {
		return n
	}
	if m := strings.TrimSpace(c.Model); m != "" && m != DefaultQwenModel {
		return m
	}
	return DefaultQwenModelName
}

// ModelOptions returns the selectable model option(s) advertised by the local Qwen backend.
func (c QwenConfig) ModelOptions() []ModelOption {
	return []ModelOption{
		{
			ID:            c.ResolvedModel(),
			Name:          c.ResolvedModelName(),
			Efforts:       append([]string(nil), QwenSupportedEfforts...),
			DefaultEffort: DefaultQwenEffort,
		},
	}
}

// IsQwenEffort reports whether raw is a valid Qwen thinking effort level.
func IsQwenEffort(raw string) bool {
	e := strings.ToLower(strings.TrimSpace(raw))
	return containsString(QwenSupportedEfforts, e)
}

// NormalizeQwenEffort validates and normalizes a Qwen thinking effort (empty defaults to "off").
func NormalizeQwenEffort(raw string) (string, error) {
	e := strings.ToLower(strings.TrimSpace(raw))
	if e == "" {
		return DefaultQwenEffort, nil
	}
	if e == "none" {
		return "off", nil
	}
	if containsString(QwenSupportedEfforts, e) {
		return e, nil
	}
	return "", fmt.Errorf("unsupported qwen thinking level %q (supported: off, low, high, xhigh)", raw)
}

// QwenQuestionRequest carries all inputs needed to answer a read-only Revue question directly
// against a local Qwen OpenAI-compatible endpoint without creating a git worktree or spawning a CLI.
type QwenQuestionRequest struct {
	RepoDir      string
	TargetSHA    string
	Review       review.RegisteredReview
	Meta         commitMeta
	Question     Question
	ActiveTurnID string
	PriorFixes   []PriorFixSummary
	Model        string
	Effort       string
	OnProgress   func(line string)
}

// QwenRunner executes read-only Revue questions directly over HTTP against a local llama-swap / llama-server
// instance, exposing fast read-only git-object-database tools for inspecting files, diffs, and grep hits.
type QwenRunner struct {
	cfg QwenConfig
}

// NewQwenRunner creates a QwenRunner from cfg.
func NewQwenRunner(cfg QwenConfig) *QwenRunner {
	return &QwenRunner{cfg: cfg}
}

// Config returns the runner's QwenConfig.
func (r *QwenRunner) Config() QwenConfig {
	if r == nil {
		return QwenConfig{}
	}
	return r.cfg
}

type qwenChatMessage struct {
	Role             string         `json:"role"`
	Content          any            `json:"content,omitempty"`
	ReasoningContent string         `json:"reasoning_content,omitempty"`
	ToolCalls        []qwenToolCall `json:"tool_calls,omitempty"`
	ToolCallID       string         `json:"tool_call_id,omitempty"`
}

type qwenToolCall struct {
	ID       string           `json:"id"`
	Type     string           `json:"type"`
	Function qwenToolFunction `json:"function"`
}

type qwenToolFunction struct {
	Name      string `json:"name"`
	Arguments string `json:"arguments"`
}

type qwenToolDef struct {
	Type     string              `json:"type"`
	Function qwenToolFunctionDef `json:"function"`
}

type qwenToolFunctionDef struct {
	Name        string         `json:"name"`
	Description string         `json:"description"`
	Parameters  map[string]any `json:"parameters"`
}

type qwenChatRequest struct {
	Model              string            `json:"model"`
	Messages           []qwenChatMessage `json:"messages"`
	Tools              []qwenToolDef     `json:"tools,omitempty"`
	ToolChoice         string            `json:"tool_choice,omitempty"`
	Stream             bool              `json:"stream"`
	StreamOptions      map[string]any    `json:"stream_options,omitempty"`
	ChatTemplateKwargs map[string]any    `json:"chat_template_kwargs,omitempty"`
	Temperature        *float64          `json:"temperature,omitempty"`
}

type qwenTurnResult struct {
	Content          string
	ReasoningContent string
	ToolCalls        []qwenToolCall
	FinishReason     string
	PredictedTPS     float64
	PredictedTokens  int
	PromptTokens     int
	CachedTokens     int
}

// RunQuestion executes a read-only code review question directly against the configured Qwen endpoint.
func (r *QwenRunner) RunQuestion(ctx context.Context, req QwenQuestionRequest) (RunResult, error) {
	if r == nil || !r.cfg.Enabled() {
		return RunResult{}, fmt.Errorf("qwen local backend is not configured")
	}
	model := strings.TrimSpace(req.Model)
	if model == "" {
		model = r.cfg.ResolvedModel()
	}
	effort, err := NormalizeQwenEffort(req.Effort)
	if err != nil {
		return RunResult{}, err
	}

	messages := buildQwenQuestionMessages(ctx, req)
	tools := qwenReadOnlyTools()

	emitProgress(req.OnProgress, fmt.Sprintf("qwen (%s): connecting...", effort))

	var (
		lastTPS       float64
		totalPredicted int
		transcript    strings.Builder
	)

	for round := 0; round <= maxQwenToolRounds; round++ {
		if err := ctx.Err(); err != nil {
			return RunResult{}, err
		}

		// On the final round after hitting tool budget, omit tools to force a direct summary answer.
		roundTools := tools
		if round == maxQwenToolRounds {
			roundTools = nil
			messages = append(messages, qwenChatMessage{
				Role:    "user",
				Content: "Please provide your concise final answer now based on the code and diff already inspected.",
			})
		}

		turnRes, err := r.callChatCompletion(ctx, model, effort, messages, roundTools, req.OnProgress)
		if err != nil {
			return RunResult{}, err
		}
		if turnRes.PredictedTPS > 0 {
			lastTPS = turnRes.PredictedTPS
		}
		totalPredicted += turnRes.PredictedTokens

		if len(turnRes.ToolCalls) == 0 || round == maxQwenToolRounds {
			answer := cleanQwenAnswer(turnRes.Content)
			if answer == "" {
				return RunResult{}, errors.New("qwen finished without returning an answer")
			}
			if lastTPS > 0 {
				emitProgress(req.OnProgress, fmt.Sprintf("qwen (%s): %.0f tok/s (%d tok)", effort, lastTPS, totalPredicted))
			}
			transcript.WriteString(answer)
			return RunResult{
				Summary:  truncateText(answer, 1200),
				Response: truncateText(answer, 65536),
				Output:   transcript.String(),
			}, nil
		}

		// Append assistant message with tool calls (preserving reasoning_content for Qwen4 KV cache continuity).
		assistantMsg := qwenChatMessage{
			Role:             "assistant",
			Content:          turnRes.Content,
			ReasoningContent: turnRes.ReasoningContent,
			ToolCalls:        turnRes.ToolCalls,
		}
		messages = append(messages, assistantMsg)

		for _, tc := range turnRes.ToolCalls {
			if err := ctx.Err(); err != nil {
				return RunResult{}, err
			}
			emitProgress(req.OnProgress, formatQwenToolProgress(tc.Function.Name, tc.Function.Arguments))
			toolOut := executeQwenReadOnlyTool(ctx, req.RepoDir, req.TargetSHA, tc.Function.Name, tc.Function.Arguments)
			fmt.Fprintf(&transcript, "[tool:%s] %s\n", tc.Function.Name, truncateText(tc.Function.Arguments, 200))
			messages = append(messages, qwenChatMessage{
				Role:       "tool",
				ToolCallID: tc.ID,
				Content:    toolOut,
			})
		}
	}

	return RunResult{}, errors.New("qwen exceeded tool call limit without producing an answer")
}

func qwenThinkingKwargs(effort string) map[string]any {
	if effort == "" || effort == "off" {
		return map[string]any{
			"enable_thinking":  false,
			"reasoning_effort": "off",
		}
	}
	return map[string]any{
		"enable_thinking":  true,
		"reasoning_effort": effort,
	}
}

func (r *QwenRunner) callChatCompletion(
	ctx context.Context,
	model string,
	effort string,
	messages []qwenChatMessage,
	tools []qwenToolDef,
	onProgress func(string),
) (qwenTurnResult, error) {
	endpoint := strings.TrimRight(strings.TrimSpace(r.cfg.BaseURL), "/") + "/v1/chat/completions"

	temp := 0.2
	if effort != "off" {
		temp = 0.6
	}

	payload := qwenChatRequest{
		Model:              model,
		Messages:           messages,
		Tools:              tools,
		Stream:             true,
		StreamOptions:      map[string]any{"include_usage": true},
		ChatTemplateKwargs: qwenThinkingKwargs(effort),
		Temperature:        &temp,
	}
	if len(tools) > 0 {
		payload.ToolChoice = "auto"
	}

	bodyBytes, err := json.Marshal(payload)
	if err != nil {
		return qwenTurnResult{}, fmt.Errorf("encode qwen request: %w", err)
	}

	httpReq, err := http.NewRequestWithContext(ctx, http.MethodPost, endpoint, bytes.NewReader(bodyBytes))
	if err != nil {
		return qwenTurnResult{}, fmt.Errorf("build qwen request: %w", err)
	}
	httpReq.Header.Set("Content-Type", "application/json")
	httpReq.Header.Set("Accept", "text/event-stream")
	if key := strings.TrimSpace(r.cfg.APIKey); key != "" {
		httpReq.Header.Set("Authorization", "Bearer "+key)
	}

	client := r.cfg.HTTPClient
	if client == nil {
		client = &http.Client{
			Transport: &http.Transport{
				ResponseHeaderTimeout: 60 * time.Second,
				IdleConnTimeout:       90 * time.Second,
			},
		}
	}

	resp, err := client.Do(httpReq)
	if err != nil {
		if errors.Is(ctx.Err(), context.Canceled) {
			return qwenTurnResult{}, context.Canceled
		}
		if errors.Is(ctx.Err(), context.DeadlineExceeded) {
			return qwenTurnResult{}, context.DeadlineExceeded
		}
		return qwenTurnResult{}, fmt.Errorf("qwen request failed: %w", err)
	}
	defer resp.Body.Close()

	if resp.StatusCode != http.StatusOK {
		errBody, _ := io.ReadAll(io.LimitReader(resp.Body, 4096))
		return qwenTurnResult{}, fmt.Errorf("qwen endpoint returned HTTP %d: %s", resp.StatusCode, truncateText(string(errBody), 400))
	}

	contentType := strings.ToLower(resp.Header.Get("Content-Type"))
	if strings.Contains(contentType, "application/json") && !strings.Contains(contentType, "text/event-stream") {
		return parseQwenJSONCompletion(resp.Body)
	}
	return parseQwenSSECompletion(ctx, resp.Body, onProgress)
}

func parseQwenJSONCompletion(r io.Reader) (qwenTurnResult, error) {
	raw, err := io.ReadAll(io.LimitReader(r, 8*1024*1024))
	if err != nil {
		return qwenTurnResult{}, err
	}
	var payload struct {
		Choices []struct {
			FinishReason string `json:"finish_reason"`
			Message      struct {
				Content          string         `json:"content"`
				ReasoningContent string         `json:"reasoning_content"`
				ToolCalls        []qwenToolCall `json:"tool_calls"`
			} `json:"message"`
		} `json:"choices"`
		Timings *struct {
			PredictedPerSecond float64 `json:"predicted_per_second"`
			PredictedN         int     `json:"predicted_n"`
			PromptN            int     `json:"prompt_n"`
			CacheN             int     `json:"cache_n"`
		} `json:"timings"`
		Usage *struct {
			PromptTokens     int `json:"prompt_tokens"`
			CompletionTokens int `json:"completion_tokens"`
		} `json:"usage"`
		Error *struct {
			Message string `json:"message"`
		} `json:"error"`
	}
	if err := json.Unmarshal(raw, &payload); err != nil {
		return qwenTurnResult{}, fmt.Errorf("decode qwen response: %w", err)
	}
	if payload.Error != nil && strings.TrimSpace(payload.Error.Message) != "" {
		return qwenTurnResult{}, fmt.Errorf("qwen error: %s", truncateText(payload.Error.Message, 400))
	}
	if len(payload.Choices) == 0 {
		return qwenTurnResult{}, errors.New("qwen returned no choices")
	}
	ch := payload.Choices[0]
	out := qwenTurnResult{
		Content:          ch.Message.Content,
		ReasoningContent: ch.Message.ReasoningContent,
		ToolCalls:        ch.Message.ToolCalls,
		FinishReason:     ch.FinishReason,
	}
	if payload.Timings != nil {
		out.PredictedTPS = payload.Timings.PredictedPerSecond
		out.PredictedTokens = payload.Timings.PredictedN
		out.PromptTokens = payload.Timings.PromptN
		out.CachedTokens = payload.Timings.CacheN
	} else if payload.Usage != nil {
		out.PromptTokens = payload.Usage.PromptTokens
		out.PredictedTokens = payload.Usage.CompletionTokens
	}
	return out, nil
}

func parseQwenSSECompletion(ctx context.Context, body io.Reader, onProgress func(string)) (qwenTurnResult, error) {
	sc := bufio.NewScanner(body)
	sc.Buffer(make([]byte, 64*1024), 4*1024*1024)

	var (
		contentBuf   strings.Builder
		reasoningBuf strings.Builder
		finishReason string
		out          qwenTurnResult

		sawReasoning bool
		sawWriting   bool
		sawToolCall  bool
		toolMap      = make(map[int]*qwenToolCall)
		toolOrder    []int
	)

	for sc.Scan() {
		if err := ctx.Err(); err != nil {
			return qwenTurnResult{}, err
		}
		line := strings.TrimSpace(sc.Text())
		if line == "" || strings.HasPrefix(line, ":") {
			continue
		}
		if !strings.HasPrefix(line, "data:") {
			continue
		}
		data := strings.TrimSpace(strings.TrimPrefix(line, "data:"))
		if data == "" {
			continue
		}
		if data == "[DONE]" {
			break
		}

		var chunk struct {
			Choices []struct {
				FinishReason string `json:"finish_reason"`
				Delta        struct {
					Content          string `json:"content"`
					ReasoningContent string `json:"reasoning_content"`
					ToolCalls        []struct {
						Index    int    `json:"index"`
						ID       string `json:"id"`
						Type     string `json:"type"`
						Function struct {
							Name      string `json:"name"`
							Arguments string `json:"arguments"`
						} `json:"function"`
					} `json:"tool_calls"`
				} `json:"delta"`
			} `json:"choices"`
			Timings *struct {
				PredictedPerSecond float64 `json:"predicted_per_second"`
				PredictedN         int     `json:"predicted_n"`
				PromptN            int     `json:"prompt_n"`
				CacheN             int     `json:"cache_n"`
			} `json:"timings"`
			Usage *struct {
				PromptTokens     int `json:"prompt_tokens"`
				CompletionTokens int `json:"completion_tokens"`
			} `json:"usage"`
			Error *struct {
				Message string `json:"message"`
			} `json:"error"`
		}
		if err := json.Unmarshal([]byte(data), &chunk); err != nil {
			continue
		}
		if chunk.Error != nil && strings.TrimSpace(chunk.Error.Message) != "" {
			return qwenTurnResult{}, fmt.Errorf("qwen stream error: %s", truncateText(chunk.Error.Message, 400))
		}
		if chunk.Timings != nil {
			if chunk.Timings.PredictedPerSecond > 0 {
				out.PredictedTPS = chunk.Timings.PredictedPerSecond
			}
			if chunk.Timings.PredictedN > 0 {
				out.PredictedTokens = chunk.Timings.PredictedN
			}
			if chunk.Timings.PromptN > 0 {
				out.PromptTokens = chunk.Timings.PromptN
			}
			if chunk.Timings.CacheN > 0 {
				out.CachedTokens = chunk.Timings.CacheN
			}
		}
		if chunk.Usage != nil && out.PredictedTokens == 0 {
			out.PromptTokens = chunk.Usage.PromptTokens
			out.PredictedTokens = chunk.Usage.CompletionTokens
		}

		for _, ch := range chunk.Choices {
			if ch.FinishReason != "" {
				finishReason = ch.FinishReason
			}
			if ch.Delta.ReasoningContent != "" {
				if !sawReasoning {
					sawReasoning = true
					emitProgress(onProgress, "qwen: reasoning...")
				}
				if reasoningBuf.Len() < 131072 {
					reasoningBuf.WriteString(ch.Delta.ReasoningContent)
				}
			}
			if ch.Delta.Content != "" {
				if !sawWriting && !sawToolCall {
					sawWriting = true
					emitProgress(onProgress, "qwen: writing answer...")
				}
				if contentBuf.Len() < 131072 {
					contentBuf.WriteString(ch.Delta.Content)
				}
			}
			for _, tc := range ch.Delta.ToolCalls {
				if !sawToolCall {
					sawToolCall = true
				}
				entry, ok := toolMap[tc.Index]
				if !ok {
					entry = &qwenToolCall{Type: "function"}
					toolMap[tc.Index] = entry
					toolOrder = append(toolOrder, tc.Index)
				}
				if tc.ID != "" {
					entry.ID = tc.ID
				}
				if tc.Type != "" {
					entry.Type = tc.Type
				}
				if tc.Function.Name != "" {
					entry.Function.Name += tc.Function.Name
				}
				if tc.Function.Arguments != "" {
					entry.Function.Arguments += tc.Function.Arguments
				}
			}
		}
	}
	if err := sc.Err(); err != nil {
		if errors.Is(ctx.Err(), context.Canceled) {
			return qwenTurnResult{}, context.Canceled
		}
		if errors.Is(ctx.Err(), context.DeadlineExceeded) {
			return qwenTurnResult{}, context.DeadlineExceeded
		}
		return qwenTurnResult{}, fmt.Errorf("read qwen stream: %w", err)
	}

	out.Content = contentBuf.String()
	out.ReasoningContent = reasoningBuf.String()
	out.FinishReason = finishReason
	for i, idx := range toolOrder {
		tc := *toolMap[idx]
		if tc.ID == "" {
			tc.ID = fmt.Sprintf("call_%d", i+1)
		}
		if tc.Type == "" {
			tc.Type = "function"
		}
		if strings.TrimSpace(tc.Function.Name) != "" {
			out.ToolCalls = append(out.ToolCalls, tc)
		}
	}
	return out, nil
}

func cleanQwenAnswer(raw string) string {
	s := strings.TrimSpace(raw)
	// Strip stray <think>...</think> blocks if a server/template ever emitted them into content.
	for {
		start := strings.Index(s, "<think>")
		if start < 0 {
			break
		}
		end := strings.Index(s[start:], "</think>")
		if end < 0 {
			break
		}
		s = strings.TrimSpace(s[:start] + s[start+end+len("</think>"):])
	}
	return strings.TrimSpace(s)
}

func buildQwenQuestionMessages(ctx context.Context, req QwenQuestionRequest) []qwenChatMessage {
	systemPrompt := strings.Join([]string{
		"You are answering a code review question in Revue in STRICT READ-ONLY MODE.",
		"Answer directly, accurately, and concisely in clean Markdown suitable for an iPad screen (short paragraphs, bullet points, compact inline code).",
		"Ground your explanation in the actual code and cite file paths, symbol names, or line numbers when helpful.",
		"If the commit diff and surrounding context already provided in the prompt are sufficient to answer accurately, answer immediately without calling tools.",
		"If you need to inspect other files, callers, definitions, or larger diffs at this commit snapshot, use the provided read-only git tools.",
		"Never claim to modify files or run mutating git commands.",
	}, "\n")

	contextBlock := buildQwenAnchorContext(ctx, req.RepoDir, req.Review, req.Meta, req.Question)

	var priorTurns []QuestionTurn
	var currentQ string
	for _, t := range req.Question.Turns {
		if t.ID == req.ActiveTurnID {
			currentQ = t.Question
			break
		}
		if t.Status == "succeeded" && strings.TrimSpace(t.Answer) != "" {
			priorTurns = append(priorTurns, t)
		}
	}
	if currentQ == "" {
		currentQ = req.Question.Question
	}

	const maxPriorTurns = 8
	if len(priorTurns) > maxPriorTurns {
		priorTurns = priorTurns[len(priorTurns)-maxPriorTurns:]
	}

	msgs := make([]qwenChatMessage, 0, 2+len(priorTurns)*2+1)
	msgs = append(msgs, qwenChatMessage{
		Role:    "system",
		Content: systemPrompt,
	})

	fixesNote := formatPriorFixesNote(req.PriorFixes)

	if len(priorTurns) == 0 {
		var u strings.Builder
		u.WriteString(contextBlock)
		if fixesNote != "" {
			u.WriteString(fixesNote)
		}
		fmt.Fprintf(&u, "Reviewer question:\n%s", currentQ)
		msgs = append(msgs, qwenChatMessage{
			Role:    "user",
			Content: u.String(),
		})
		return msgs
	}

	// Put the shared anchor context in Turn 1 so llama-server KV cache reuses the entire diff prefix across follow-ups.
	for i, pt := range priorTurns {
		userText := pt.Question
		if i == 0 {
			userText = contextBlock + "Reviewer question:\n" + pt.Question
		}
		msgs = append(msgs, qwenChatMessage{
			Role:    "user",
			Content: userText,
		})
		msgs = append(msgs, qwenChatMessage{
			Role:    "assistant",
			Content: truncateText(pt.Answer, 6000),
		})
	}

	followUp := currentQ
	if fixesNote != "" {
		followUp = fixesNote + "Follow-up question from reviewer:\n" + currentQ
	}
	msgs = append(msgs, qwenChatMessage{
		Role:    "user",
		Content: followUp,
	})
	return msgs
}

func formatPriorFixesNote(priorFixes []PriorFixSummary) string {
	if len(priorFixes) == 0 {
		return ""
	}
	var b strings.Builder
	b.WriteString("Fix(es) already applied from this thread (the current commit reflects applied fixes):\n")
	for i, f := range priorFixes {
		shaRange := f.TargetShortSHA
		if f.NewShortSHA != "" {
			shaRange = f.TargetShortSHA + " -> " + f.NewShortSHA
		}
		fmt.Fprintf(&b, "- Fix %d (%s, %s): %s\n", i+1, shaRange, f.Status, truncateText(f.Instruction, 300))
		if f.Summary != "" {
			fmt.Fprintf(&b, "  Summary: %s\n", truncateText(f.Summary, 500))
		}
	}
	b.WriteString("\n")
	return b.String()
}

func buildQwenAnchorContext(
	ctx context.Context,
	repoDir string,
	reg review.RegisteredReview,
	meta commitMeta,
	q Question,
) string {
	var b strings.Builder
	fmt.Fprintf(&b, "Repository: %s (branch: %s)\n", reg.RepoName, reg.Branch)
	fmt.Fprintf(&b, "Commit: %s\n", meta.SHA)
	fmt.Fprintf(&b, "Commit message:\n%s\n\n", truncateText(meta.Body, 6000))

	if stat, err := gitRun(ctx, repoDir, nil, "show", "--stat", "--format=", meta.SHA); err == nil && strings.TrimSpace(stat) != "" {
		fmt.Fprintf(&b, "Files touched by this commit:\n%s\n\n", truncateText(stat, 4000))
	}

	switch {
	case q.IsCommitMessage():
		section := "body"
		if q.Line <= 1 {
			section = "subject"
		}
		fmt.Fprintf(&b, "Focus: Commit message line %d (%s)\n", q.Line, section)
		if q.LineText != "" {
			fmt.Fprintf(&b, "Selected commit message line: `%s`\n", truncateText(q.LineText, 500))
		}
		if ctxSnippet := extractCommitMessageContext(meta.Body, q.Line, q.LineText); ctxSnippet != "" {
			fmt.Fprintf(&b, "Commit message context:\n%s\n", truncateText(ctxSnippet, 3000))
		}
		if patch, err := gitRun(ctx, repoDir, nil, "show", "--format=", "--patch", meta.SHA); err == nil && strings.TrimSpace(patch) != "" {
			if len(patch) <= 16000 {
				fmt.Fprintf(&b, "\nCommit diff:\n```diff\n%s\n```\n", strings.TrimRight(patch, "\n"))
			} else {
				fmt.Fprintf(&b, "\nCommit diff is %d bytes (use `get_commit_diff` tool if you need specific file patches).\n", len(patch))
			}
		}
		b.WriteString("\n")

	case q.IsCommitLevel():
		b.WriteString("Focus: Whole commit\n")
		if patch, err := gitRun(ctx, repoDir, nil, "show", "--format=", "--patch", meta.SHA); err == nil && strings.TrimSpace(patch) != "" {
			if len(patch) <= 24000 {
				fmt.Fprintf(&b, "Commit diff:\n```diff\n%s\n```\n\n", strings.TrimRight(patch, "\n"))
			} else {
				fmt.Fprintf(&b, "Commit diff is large (%d bytes); showing first 16000 bytes (use `get_commit_diff` or `read_file` for more):\n```diff\n%s\n```\n\n", len(patch), truncateText(patch, 16000))
			}
		} else {
			b.WriteString("\n")
		}

	default:
		fmt.Fprintf(&b, "Focus: %s:%d (side: %s", q.FilePath, q.Line, q.Side)
		if q.TokenText != "" {
			fmt.Fprintf(&b, ", token: `%s`", q.TokenText)
		}
		b.WriteString(")\n")
		if q.LineText != "" {
			fmt.Fprintf(&b, "Selected line: `%s`\n", truncateText(q.LineText, 500))
		}
		if fileDiff, err := gitRun(ctx, repoDir, nil, "show", "--format=", "-U6", meta.SHA, "--", q.FilePath); err == nil && strings.TrimSpace(fileDiff) != "" {
			fmt.Fprintf(&b, "Commit diff for %s:\n```diff\n%s\n```\n", q.FilePath, truncateText(fileDiff, 8000))
		}
		if q.Side != "old" {
			if ctxSnippet := extractCommitLineContextRadius(ctx, repoDir, meta.SHA, q.FilePath, q.Line, q.Side, 15); ctxSnippet != "" {
				fmt.Fprintf(&b, "Surrounding lines in %s:\n%s\n", q.FilePath, truncateText(ctxSnippet, 4000))
			}
		}
		b.WriteString("\n")
	}

	return b.String()
}

func qwenReadOnlyTools() []qwenToolDef {
	return []qwenToolDef{
		{
			Type: "function",
			Function: qwenToolFunctionDef{
				Name:        "read_file",
				Description: "Read lines from a repository file at the reviewed commit snapshot (read-only).",
				Parameters: map[string]any{
					"type": "object",
					"properties": map[string]any{
						"path": map[string]any{
							"type":        "string",
							"description": "Repository-relative file path (e.g. 'server/internal/api/server.go').",
						},
						"start_line": map[string]any{
							"type":        "integer",
							"description": "Optional 1-based starting line number (default 1).",
						},
						"end_line": map[string]any{
							"type":        "integer",
							"description": "Optional 1-based ending line number (max 400 lines per call).",
						},
					},
					"required": []string{"path"},
				},
			},
		},
		{
			Type: "function",
			Function: qwenToolFunctionDef{
				Name:        "get_commit_diff",
				Description: "Get the unified diff patch of the reviewed commit, optionally filtered to a single file path and byte offset.",
				Parameters: map[string]any{
					"type": "object",
					"properties": map[string]any{
						"path": map[string]any{
							"type":        "string",
							"description": "Optional repository-relative file or directory path to filter the commit patch.",
						},
						"offset": map[string]any{
							"type":        "integer",
							"description": "Optional byte offset for paging through large diffs (default 0).",
						},
					},
				},
			},
		},
		{
			Type: "function",
			Function: qwenToolFunctionDef{
				Name:        "grep_code",
				Description: "Search the repository at the reviewed commit snapshot using git grep (read-only).",
				Parameters: map[string]any{
					"type": "object",
					"properties": map[string]any{
						"pattern": map[string]any{
							"type":        "string",
							"description": "Search pattern (regex by default, or fixed string when fixed_string is true).",
						},
						"path": map[string]any{
							"type":        "string",
							"description": "Optional repository-relative directory or file path to narrow the search.",
						},
						"fixed_string": map[string]any{
							"type":        "boolean",
							"description": "Treat pattern as a literal string instead of regex.",
						},
					},
					"required": []string{"pattern"},
				},
			},
		},
		{
			Type: "function",
			Function: qwenToolFunctionDef{
				Name:        "list_files",
				Description: "List files and subdirectories in a repository directory at the reviewed commit snapshot.",
				Parameters: map[string]any{
					"type": "object",
					"properties": map[string]any{
						"path": map[string]any{
							"type":        "string",
							"description": "Optional repository-relative directory path (empty for repository root).",
						},
					},
				},
			},
		},
		{
			Type: "function",
			Function: qwenToolFunctionDef{
				Name:        "git_log",
				Description: "Show recent commit history up to the reviewed commit, optionally filtered to a file path.",
				Parameters: map[string]any{
					"type": "object",
					"properties": map[string]any{
						"path": map[string]any{
							"type":        "string",
							"description": "Optional repository-relative file or directory path.",
						},
						"limit": map[string]any{
							"type":        "integer",
							"description": "Number of commits to show (1..25, default 10).",
						},
					},
				},
			},
		},
	}
}

func formatQwenToolProgress(name, rawArgs string) string {
	var args map[string]any
	_ = json.Unmarshal([]byte(rawArgs), &args)
	strArg := func(key string) string {
		if args == nil {
			return ""
		}
		if v, ok := args[key].(string); ok {
			return strings.TrimSpace(v)
		}
		return ""
	}
	switch name {
	case "read_file":
		if p := strArg("path"); p != "" {
			return "qwen: reading " + filepath.Base(p) + "..."
		}
		return "qwen: reading file..."
	case "get_commit_diff":
		if p := strArg("path"); p != "" {
			return "qwen: inspecting diff for " + filepath.Base(p) + "..."
		}
		return "qwen: inspecting commit diff..."
	case "grep_code":
		if pat := strArg("pattern"); pat != "" {
			return fmt.Sprintf("qwen: searching %q...", truncateText(pat, 36))
		}
		return "qwen: searching codebase..."
	case "list_files":
		if p := strArg("path"); p != "" {
			return "qwen: listing " + p + "..."
		}
		return "qwen: listing files..."
	case "git_log":
		return "qwen: checking git history..."
	default:
		return "qwen: inspecting code..."
	}
}

func validateCleanRelPath(raw string, allowEmpty bool) (string, error) {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		if allowEmpty {
			return "", nil
		}
		return "", errors.New("path is required")
	}
	if strings.ContainsRune(trimmed, 0) {
		return "", errors.New("invalid path containing NUL byte")
	}
	clean := filepath.ToSlash(filepath.Clean(trimmed))
	if clean == "." {
		if allowEmpty {
			return "", nil
		}
		return "", errors.New("path must reference a file")
	}
	if strings.HasPrefix(clean, "/") || strings.HasPrefix(clean, "..") || strings.HasPrefix(clean, "-") {
		return "", fmt.Errorf("invalid repository-relative path %q", raw)
	}
	return clean, nil
}

func executeQwenReadOnlyTool(ctx context.Context, repoDir, targetSHA, name, rawArgs string) string {
	switch name {
	case "read_file":
		var args struct {
			Path      string `json:"path"`
			StartLine int    `json:"start_line"`
			EndLine   int    `json:"end_line"`
		}
		if err := json.Unmarshal([]byte(rawArgs), &args); err != nil {
			return "error: invalid arguments: " + err.Error()
		}
		cleanPath, err := validateCleanRelPath(args.Path, false)
		if err != nil {
			return "error: " + err.Error()
		}
		// Inspect tree entry first so committed symlinks cannot confuse or leak external paths, and dirs are rejected cleanly.
		treeEntry, err := gitRun(ctx, repoDir, nil, "ls-tree", targetSHA, "--", cleanPath)
		if err != nil || strings.TrimSpace(treeEntry) == "" {
			return fmt.Sprintf("error: file %q not found at commit %s", cleanPath, shortSHA(targetSHA))
		}
		fields := strings.Fields(strings.TrimSpace(treeEntry))
		if len(fields) >= 2 {
			if fields[0] == "120000" {
				return fmt.Sprintf("error: %q is a symlink (refusing to dereference)", cleanPath)
			}
			if fields[1] == "tree" {
				return fmt.Sprintf("error: %q is a directory (use list_files instead)", cleanPath)
			}
		}
		raw, err := gitRun(ctx, repoDir, nil, "show", targetSHA+":"+cleanPath)
		if err != nil {
			return fmt.Sprintf("error reading %q: %v", cleanPath, err)
		}
		lines := strings.Split(raw, "\n")
		if len(lines) > 0 && lines[len(lines)-1] == "" {
			lines = lines[:len(lines)-1]
		}
		total := len(lines)
		start := args.StartLine
		if start < 1 {
			start = 1
		}
		if start > total {
			return fmt.Sprintf("file %s has %d lines (requested start_line %d)", cleanPath, total, start)
		}
		end := args.EndLine
		if end < start {
			end = start + defaultQwenReadLines - 1
		}
		if end-start+1 > maxQwenReadLines {
			end = start + maxQwenReadLines - 1
		}
		if end > total {
			end = total
		}
		var b strings.Builder
		fmt.Fprintf(&b, "%s (lines %d-%d of %d):\n", cleanPath, start, end, total)
		for ln := start; ln <= end; ln++ {
			fmt.Fprintf(&b, "%5d | %s\n", ln, strings.TrimRight(lines[ln-1], "\r"))
			if b.Len() >= maxQwenToolOutputLen {
				fmt.Fprintf(&b, "... (truncated at %d bytes; call read_file with start_line=%d for more)\n", maxQwenToolOutputLen, ln+1)
				break
			}
		}
		return b.String()

	case "get_commit_diff":
		var args struct {
			Path   string `json:"path"`
			Offset int    `json:"offset"`
		}
		if strings.TrimSpace(rawArgs) != "" {
			if err := json.Unmarshal([]byte(rawArgs), &args); err != nil {
				return "error: invalid arguments: " + err.Error()
			}
		}
		cleanPath, err := validateCleanRelPath(args.Path, true)
		if err != nil {
			return "error: " + err.Error()
		}
		gitArgs := []string{"show", "--format=", "--patch", targetSHA}
		if cleanPath != "" {
			gitArgs = append(gitArgs, "--", cleanPath)
		}
		patch, err := gitRun(ctx, repoDir, nil, gitArgs...)
		if err != nil {
			return "error reading commit diff: " + err.Error()
		}
		if strings.TrimSpace(patch) == "" {
			return "(no diff output for this path)"
		}
		off := args.Offset
		if off < 0 {
			off = 0
		}
		if off >= len(patch) {
			return fmt.Sprintf("(offset %d is past end of diff, total %d bytes)", off, len(patch))
		}
		chunk := patch[off:]
		if len(chunk) > maxQwenToolOutputLen {
			rem := len(chunk) - maxQwenToolOutputLen
			return chunk[:maxQwenToolOutputLen] + fmt.Sprintf("\n... (%d more bytes; call get_commit_diff with offset=%d)", rem, off+maxQwenToolOutputLen)
		}
		return chunk

	case "grep_code":
		var args struct {
			Pattern     string `json:"pattern"`
			Path        string `json:"path"`
			FixedString bool   `json:"fixed_string"`
		}
		if err := json.Unmarshal([]byte(rawArgs), &args); err != nil {
			return "error: invalid arguments: " + err.Error()
		}
		pat := strings.TrimSpace(args.Pattern)
		if pat == "" || strings.ContainsRune(pat, 0) {
			return "error: pattern is required"
		}
		cleanPath, err := validateCleanRelPath(args.Path, true)
		if err != nil {
			return "error: " + err.Error()
		}
		gitArgs := []string{"grep", "-n", "-I", "--max-count=50"}
		if args.FixedString {
			gitArgs = append(gitArgs, "-F")
		}
		gitArgs = append(gitArgs, "-e", pat, targetSHA)
		if cleanPath != "" {
			gitArgs = append(gitArgs, "--", cleanPath)
		}
		out, err := gitRun(ctx, repoDir, nil, gitArgs...)
		if err != nil {
			// git grep exits with code 1 when there are no matches.
			if strings.TrimSpace(out) == "" {
				return "(no matches)"
			}
		}
		prefix := targetSHA + ":"
		var b strings.Builder
		lines := strings.Split(strings.TrimRight(out, "\n"), "\n")
		count := 0
		for _, ln := range lines {
			if ln == "" {
				continue
			}
			b.WriteString(strings.TrimPrefix(ln, prefix))
			b.WriteByte('\n')
			count++
			if count >= 80 || b.Len() >= 16*1024 {
				b.WriteString("... (truncated; narrow path or pattern)\n")
				break
			}
		}
		if count == 0 {
			return "(no matches)"
		}
		return b.String()

	case "list_files":
		var args struct {
			Path string `json:"path"`
		}
		if strings.TrimSpace(rawArgs) != "" {
			if err := json.Unmarshal([]byte(rawArgs), &args); err != nil {
				return "error: invalid arguments: " + err.Error()
			}
		}
		cleanPath, err := validateCleanRelPath(args.Path, true)
		if err != nil {
			return "error: " + err.Error()
		}
		spec := targetSHA
		if cleanPath != "" {
			spec = targetSHA + ":" + cleanPath
		}
		out, err := gitRun(ctx, repoDir, nil, "ls-tree", spec)
		if err != nil {
			return fmt.Sprintf("error listing %q: %v", cleanPath, err)
		}
		var b strings.Builder
		count := 0
		for _, ln := range strings.Split(strings.TrimRight(out, "\n"), "\n") {
			if strings.TrimSpace(ln) == "" {
				continue
			}
			tab := strings.IndexByte(ln, '\t')
			if tab < 0 {
				continue
			}
			metaFields := strings.Fields(ln[:tab])
			name := ln[tab+1:]
			if len(metaFields) >= 2 && metaFields[1] == "tree" {
				name += "/"
			}
			b.WriteString(name)
			b.WriteByte('\n')
			count++
			if count >= 200 {
				b.WriteString("... (truncated at 200 entries)\n")
				break
			}
		}
		if count == 0 {
			return "(empty directory)"
		}
		return b.String()

	case "git_log":
		var args struct {
			Path  string `json:"path"`
			Limit int    `json:"limit"`
		}
		if strings.TrimSpace(rawArgs) != "" {
			if err := json.Unmarshal([]byte(rawArgs), &args); err != nil {
				return "error: invalid arguments: " + err.Error()
			}
		}
		cleanPath, err := validateCleanRelPath(args.Path, true)
		if err != nil {
			return "error: " + err.Error()
		}
		limit := args.Limit
		if limit <= 0 {
			limit = 10
		}
		if limit > 25 {
			limit = 25
		}
		gitArgs := []string{"log", "-n", strconv.Itoa(limit), "--oneline", targetSHA}
		if cleanPath != "" {
			gitArgs = append(gitArgs, "--", cleanPath)
		}
		out, err := gitRun(ctx, repoDir, nil, gitArgs...)
		if err != nil {
			return "error reading git log: " + err.Error()
		}
		if strings.TrimSpace(out) == "" {
			return "(no commits)"
		}
		return truncateText(out, 8000)

	default:
		return fmt.Sprintf("error: unsupported tool %q", name)
	}
}
