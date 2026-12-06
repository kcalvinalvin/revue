# revue — iPad mini Code Review Reader Specification

Locked specification produced from `/home/calvin/bitcoin-projects/ipad-code-review-plan/` and the 2026-12-06 design review. Research measurements and rejected alternatives remain archived in `../ipad-code-review-plan/`.

## 1. Core Architecture

Two languages, one standalone monorepo (`/home/calvin/bitcoin-projects/revue`), no `swipe` dependency:

| Component | Runs on | Tech | Responsibility |
|---|---|---|---|
| `server/` (`revued`, `revue`, `revue-heads`, `revue-lsp-check`) | Linux (NixOS) | Go 1.26 (`CGO_ENABLED=0`), Chroma v2 (`v2.27.0`) as the only external Go module | Git diffs, saved PR heads, stops (LSP `documentSymbol` + hunk-header fallback), syntax tokens, live & precomputed LSP answers, review decisions/comments, agent CLI, GitHub posting, APNs alerts |
| `server/` LSP Broker (`revue-broker`, Stage 2+) | Linux (NixOS) | Go, JSON-RPC over stdio | Keeps `gopls`, `rust-analyzer`, `clangd` (~16 GB ceiling), `pylsp`, and `leanls` warm on two worktrees per repo inside each project's nix shell |
| `ios/Packages/RevueCore/` | Linux + macOS (`swift test`) & iPad | Pure Swift 6 (zero UIKit imports) | Display map (wrapping, tabs, hanging indent, bidi escaping), token hit-testing/picking, gesture reducer, layout geometry, review state & ACK blob verification |
| `ios/RevueApp/` | iPad mini (iPadOS 27) | Swift 6.4, UIKit + Core Text code painter, SwiftUI chrome, XcodeGen | Native recycled-layer Core Text row painter, left-hand thumb rail, verb strip, peek pane, Yes/No decision card, Push/Post Confirm + Touch ID, APNs |
| `mac/` | MacBook Pro M1 (macOS 26.6+, Xcode 27) | Shell + `xcodegen` + `xcodebuild` + `devicectl` + XCUITest | Remote build/install over Tailscale + Wi-Fi, plus separate-user lease service gating physical-iPad agent UI tests |

### Key Simplifications vs Draft Plan
- **No `swipe` legacy**: Standalone monorepo and CLI (`revue send`, `revue status`, `revue comments [--wait]` in `tuicr`-style numbered markdown).
- **Tailnet-first, memory-only on iPad**: Assumes Wi-Fi/cellular + Tailscale VPN On Demand. Review data lives in memory on the iPad (no on-device SQLite bundle cache, no Notification Service Extension, no offline decision outbox, no pinned offline repos). Stage 5 still precomputes Level 2 LSP answers on the server and sends them into memory on review open for zero-latency taps.
- **Pure Swift client core**: Drops Rust + UniFFI cross-compilation. `RevueCore` runs `swift test` directly on both Linux (Swift 6.4) and macOS.
- **Tap-only decision card**: No swipe gesture on the decision card. Two well-separated `Yes` and `No` tap buttons on a dedicated code-free card (matches tripod mode, 400 ms arming delay).

## 2. Interaction & Layout Defaults

- **Portrait primary (756 × 1158 pt @ 2x)**, one-handed with **left-hand thumb rail by default** (mirrorable in settings).
- **Chrome**: Single top status + scope row (`commit X of Y, stop A of B > file > fn`), left edge rail (`Home`, `Prev`, `Back`, `Next`, rest pad, mini commit map), 640 pt monospace code column (44 pt gutter), bottom verb strip with prime slots nearest the left rail, on-demand peek pane (no persistent panels/tabs/file tree).
- **Typography**: Iosevka Fixed default (85 columns × 45 rows at 15 pt; normal-width monospace option in Settings). Pinch on code steps text size (12–20 pt) with no free zoom. Rows forced LTR; bidi controls rendered as visible escapes; non-ASCII identifiers tinted.
- **Reading line**: Stops land at the **thumb band** (~85 mm above bottom, below mid-screen) near the left thumb with the peek pane fixed above it. A setting toggles top-of-screen landing (45 rows/press, peek pane above strip).
- **Token targeting**: Any token can be picked. Hit boxes expand to 3 cells wide × full row without crossing neighbor glyphs; nearest server-answerable name within 24 pt wins with the literal token under finger offered as the `"or"` chip. 300 ms small still press opens a 20 pt loupe.
- **Stops**: Cut via LSP `textDocument/documentSymbol` (falling back to git hunk headers when no LSP is warm). Default order is git diff order; Declarations-first is toggleable.
- **Decisions & comments**: Dedicated code-free decision card after the last stop, with well-separated `Yes` and `No` tap buttons, unseen-stop warning (warn-only, never blocks), and Undo until the next decision. `No` on an agent branch opens quick chips (`nit`, `why`, `needs test`, `rename`, `wrong approach`, `split this`) + system keyboard (with system dictation). Push unlocks only once every commit on the branch is `Yes`.

## 3. Security & Privacy

- **Network**: Server binds `127.0.0.1` behind `tailscale serve` on port `9443` (never Funnel-eligible) and verifies `Tailscale-User-Login`. Stage 6 adds QR pairing and per-device revocable tokens.
- **Push safety**: Per-repo push-host allowlist in server config (default `github.com`). Two-tap `Push` → `Confirm` (200 pt apart, 600 ms delay) in Stages 2–5; finger-only Secure Enclave Touch ID (`biometryCurrentSet`, no passcode fallback) added in Stage 6. Server rejects 409 if HEAD moved.
- **Sensitive branches (rare vulnerability disclosures)**: Memory-only on iPad keeps code off disk and iCloud backups by default. Per-clone `sensitive: true` config (enforced end of Stage 6) blocks GitHub calls, forces fixed neutral APNs alert text, blanks app switcher snapshot, disables Look Up/Translate/Share, restricts pasteboard to local, and enforces the outbound canary test (`A4`).
- **GitHub isolation (Stage 7)**: Server runs under its own Linux user with dedicated push key and GitHub token; supports `Comment`, `utACK`, `ACK`, `tACK`, `re-ACK`, `Concept ACK`, `Approach ACK` with full commit SHA verification and atomic anti-double-post marker.
- **Device testing lease**: Physical iPad UI automation runs through a separate macOS user on the MacBook Pro M1 via a lease service that must be explicitly enabled by the developer (Developer Mode stays on).

## 4. Roadmap

| Stage | Goal | Key Deliverables & Exit Checks |
|---|---|---|
| **1** | Foundation & quick checks | Repo + `SPEC.md`, Go fixture exporter (`btcd` 12-commit branch), `revued` (`/v1/tunables`, `/v1/ping`, `/v1/events`, fixture endpoint), `revue-heads` PR head-saver + systemd timer, `A2` nix-shell LSP verification (`gopls`, `rust-analyzer`, `clangd`, `pylsp`, `leanls`), `A4` outbound leak guard + canary test, pure-Swift `RevueCore` + `swift test`, XcodeGen native Core Text iPad app with left-hand rail + `A3` tailnet benchmark + `A17` edge-gesture audit + `XCUITest`, MacBook `A1` build/lease scripts |
| **2** | Live code view (Go & Rust) | Open local agent branches, syntax highlighting + line numbers, live LSP hover/definition/references, whole file view, Yes/No tap decisions + two-tap Push, `revue send`/`status`, painter gates `G1`–`G3` on 10k-line file / 5k-line diff |
| **3** | Full review loop | LSP `documentSymbol` stops, word diffs, moved blocks, folds, rejection reasons, line comments + `revue comments --wait`, `git range-diff` + `git merge-tree` interdiffs on rework |
| **4** | Search, history & layouts | Symbol/file/text search, find in diff, blame & history, landscape two-column layout, tripod mode |
| **5** | Precomputed answers, C++ & Python | Server-side Level 2 precompute fetched into memory on review open, callers/implementations/tests, `clangd` (~16 GB ceiling) + `pylsp` |
| **6** | Security, Touch ID & APNs | QR pairing + per-device tokens, Secure Enclave finger-only Touch ID for Push/Post, plain APNs alerts, sensitive-branch lockdown & on-device canary |
| **7** | GitHub PRs | Dedicated Linux user, per-commit PR reading + threads, force-push interdiff from saved heads, verified ACK review posting |
| **8** | Lean | `leanls` proof goal state after picked line |

Deferred unless requested: Web reading client (Stage 9), custom Talk key (Stage 10), Apple Pencil support.
