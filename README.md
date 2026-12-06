# revue

Touch-first iPad mini code review reader backed by a Go server/LSP broker on NixOS and a pure-Swift + UIKit/Core Text native iPadOS 27 app.

See [SPEC.md](SPEC.md) for the locked architecture, interaction defaults, security model, and staged roadmap.

## Layout
- `SPEC.md` — locked design specification & roadmap
- `shell.nix` — NixOS dev shell (Go 1.26, Swift 5.10, `gh`, `git`, `zstd`, `sqlite`)
- `server/` — Go 1.26 server (`revued`), PR head-saver (`revue-heads`), fixture exporter (`revue-fixture`), Experiment `A2` LSP checker (`revue-lsp-check`), outbound leak guard (`A4`), server-owned nix shells (`server/shells/`), and systemd user unit templates (`server/contrib/`)
- `ios/Packages/RevueCore/` — pure-Swift core (zero UIKit imports: `DisplayMap`, `TokenPicker`, `GestureReducer`, `LayoutMetrics`), tested via `swift test` on Linux and macOS
- `ios/RevueApp/` — XcodeGen native iPadOS 27 app (`CodeCanvasView` Core Text painter, left-hand thumb rail, Yes/No decision card, Stage 1 Lab diagnostics, and `RevueUITests`)
- `mac/` — M1 MacBook Pro build/install/timing script (`A1`) and separate-user physical-iPad lease service
- `fixtures/` — exported public 12-commit `btcd` diff fixture and `A2` LSP verification report

## Quick Commands (Linux / NixOS)
```bash
# Run all Go tests (including hostile-gitconfig diff tests, PR head-saver, and A4 leak canary)
nix-shell --run 'cd server && CGO_ENABLED=0 go test ./...'

# Run pure-Swift RevueCore tests + 5,000-pick benchmark on Linux
nix-shell --run 'cd ios/Packages/RevueCore && swift test --disable-index-store'

# Run Experiment A2 across Go, Rust, Python, C++, and Lean
nix-shell --run 'cd server && CGO_ENABLED=0 go run ./cmd/revue-lsp-check'

# Start revued on loopback (publish on tailnet with: tailscale serve --bg --https=9443 http://127.0.0.1:8790)
nix-shell --run 'cd server && CGO_ENABLED=0 go run ./cmd/revued -fixture ../fixtures/btcd-12-commits.json'

# Save open/involved GitHub PR heads into immutable local mirror refs
nix-shell --run 'cd server && CGO_ENABLED=0 go run ./cmd/revue-heads'
```

## Quick Commands (MacBook Pro M1 — Stage 1 A1)
See [mac/README.md](mac/README.md) for Simulator smoke tests, Wi-Fi iPad installs, XCUITest screenshots, and the device lease isolation check.
