# MacBook Pro M1 Build & Device Lease Loop (Stage 1 — Experiment A1)

## One-time MacBook setup
1. Ensure macOS Tahoe 26.6+ and Xcode 27 are installed, plus XcodeGen (`brew install xcodegen`).
2. Create a dedicated macOS user (`revue-device`) that holds the iPad pairing, sign in to your Apple Developer account in Xcode under that user, and pair your iPad mini once over USB (enabling "Connect via network" on home Wi-Fi).
3. Clone `revue` on the MacBook (app source + public `btcd` fixture only — never reviewed private clones).

## Experiment A1 Checklist
1. **Simulator smoke test:**
   ```bash
   ./mac/build-and-install.sh --simulator --ui-test
   ```
2. **Physical iPad build, install over Wi-Fi, XCUITest tap + screenshot, and timing:**
   ```bash
   # Open a 30-minute device lease under the pairing user:
   ./mac/lease-service/revue-lease.sh open 30

   # Run build + Wi-Fi install + XCUITest through the lease:
   ./mac/lease-service/revue-lease.sh exec -- \
     ./mac/build-and-install.sh --device <IPAD_UDID> --team <TEAM_ID> --ui-test

   # Close lease when done:
   ./mac/lease-service/revue-lease.sh close
   ```
3. **Measure incremental Swift-only rebuild time:** touch a comment in `ios/RevueApp/Sources/ReviewShellViewController.swift` and re-run `build-and-install.sh`. Record `build+install` seconds.
4. **Verify user isolation while lease is closed:** from the agent login on the MacBook, run:
   ```bash
   ./mac/lease-service/a1-isolation-check.sh <IPAD_UDID>
   ```
   - If `PASS`: agents keep SSH build access on their own login, and physical iPad installs/tests go only through `revue-lease.sh`.
   - If `FAIL`: remove the agent login on the MacBook and expose only the lease service endpoint for builds.

## On-device Stage 1 Lab checks (once installed on the iPad mini)
1. Tap **Stage 1 Lab** in the top-right bar.
2. Record **Device Geometry** (confirm 756 × 1158 pt @ 2x and exact safe areas).
3. Run **A5a** (5,000 picks on `btcd`, budget < 1 ms at p99).
4. Start `revued` on NixOS (`tailscale serve --bg --https=9443 http://127.0.0.1:8790`), enter your Tailscale URL, and run **A3** (1,000 `/v1/ping` round trips + live `/v1/tunables` hot-reload + `/v1/events` check).
5. Toggle **A17 Edge Touch Audit** and swipe/tap all four edges to confirm system edge gestures are deferred cleanly.
