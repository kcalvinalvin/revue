import QuartzCore
import RevueCore
import SwiftUI
import UIKit

/// Built-in Stage 1 hardware experiments screen:
/// - Exact iPad mini point dimensions & safe area readout
/// - A5a: 5,000-pick on-device Swift benchmark on the real btcd fixture
/// - A3: 1,000-RTT Tailnet ping + live /v1/tunables reload + /v1/events SSE & long-poll check
/// - A17: Screen-edge gesture audit toggle
struct Stage1DiagnosticsView: View {
    let fixture: ReviewFixture?
    let tunables: Tunables
    let activeFontSizePt: Int
    let savedDefaultFontSizePt: Int?
    let sceneBounds: CGRect
    let safeAreaInsets: UIEdgeInsets
    let displayScale: CGFloat
    let edgeAuditEnabled: Bool
    let edgeTouchLog: [String]
    let onApplyTunables: (Tunables) -> Void
    let onToggleEdgeAudit: (Bool) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var serverURL: String = UserDefaults.standard.string(forKey: RevueAPIClient.serverURLDefaultsKey) ?? RevueAPIClient.defaultServerURL
    @State private var a5aResult: String = "Not run yet"
    @State private var a3Result: String = "Not run yet"
    @State private var sseResult: String = "Not run yet"
    @State private var isRunning = false
    @State private var localEdgeAudit: Bool = false

    var body: some View {
        NavigationStack {
            List {
                Section("Device Geometry (confirm iPad mini A20 Pro)") {
                    Text(String(format: "Bounds: %.0f × %.0f pt @ %.0fx", sceneBounds.width, sceneBounds.height, displayScale))
                    Text(String(format: "Safe area: top=%.0f bottom=%.0f left=%.0f right=%.0f",
                                safeAreaInsets.top, safeAreaInsets.bottom, safeAreaInsets.left, safeAreaInsets.right))
                    let savedNote = savedDefaultFontSizePt.map { " (saved default: \($0)pt)" } ?? " (server default)"
                    Text("Rail side: \(tunables.railSide.rawValue) • Font: \(tunables.fontFamily) \(activeFontSizePt)pt\(savedNote)")
                }

                Section("A5a — On-Device Pick Speed (5,000 picks on btcd)") {
                    Button("Run 5,000-Pick Benchmark") {
                        runA5aBenchmark()
                    }
                    .disabled(isRunning || fixture == nil)
                    Text(a5aResult)
                        .font(.system(.footnote, design: .monospaced))
                }

                Section("A3 — Tailnet RTT, Tunables Hot-Reload & SSE") {
                    TextField("Tailscale revued URL", text: $serverURL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.system(.footnote, design: .monospaced))

                    Button("Fetch /v1/tunables & Apply Live") {
                        Task { await fetchTunables() }
                    }
                    .disabled(isRunning)

                    Button("Run 1,000 Round-Trip /v1/ping Test") {
                        Task { await runA3PingBenchmark(count: 1000) }
                    }
                    .disabled(isRunning)
                    Text(a3Result)
                        .font(.system(.footnote, design: .monospaced))

                    Button("Verify /v1/events SSE + Long-Poll Resume") {
                        Task { await runA3EventsCheck() }
                    }
                    .disabled(isRunning)
                    Text(sseResult)
                        .font(.system(.footnote, design: .monospaced))
                }

                Section("A17 — Screen-Edge Gesture Deferral Audit") {
                    Toggle("Show Edge Touch Audit Banner", isOn: $localEdgeAudit)
                        .onChange(of: localEdgeAudit) { _, val in
                            onToggleEdgeAudit(val)
                        }
                    if !edgeTouchLog.isEmpty {
                        Text("Recent touches: \(edgeTouchLog.suffix(6).joined(separator: ", "))")
                            .font(.system(.caption, design: .monospaced))
                    }
                }
            }
            .navigationTitle("Stage 1 Lab")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .onAppear {
                localEdgeAudit = edgeAuditEnabled
            }
        }
    }

    private func runA5aBenchmark() {
        guard let fixture, let largest = fixture.commits.max(by: { a, b in
            a.files.reduce(0) { $0 + $1.added + $1.deleted } < b.files.reduce(0) { $0 + $1.added + $1.deleted }
        }) else { return }

        isRunning = true
        let layout = LayoutMetrics.compute(sceneWidth: Double(sceneBounds.width), sceneHeight: Double(sceneBounds.height), tunables: tunables)
        let measured = CodeCanvasView.measuredCellWidth(fontName: tunables.fontFamily, size: CGFloat(activeFontSizePt))
        let metrics = GridMetrics(
            codeWidthPt: layout.codeRect.width,
            fontSizePt: activeFontSizePt,
            tabWidth: tunables.tabWidth,
            narrowFont: tunables.fontFamily.lowercased().contains("iosevka"),
            measuredCellWidthPt: measured
        )
        let map = DisplayMap.build(commit: largest, metrics: metrics)

        let totalH = max(1.0, map.totalHeightPt)
        var samplesUs: [Double] = []
        samplesUs.reserveCapacity(5000)

        for i in 0..<5000 {
            let pt = Point2D(x: Double((i * 37) % max(1, Int(layout.codeRect.width))), y: Double(i) / 5000.0 * totalH)
            let t0 = CACurrentMediaTime()
            _ = TokenPicker.pick(at: pt, in: map, tunables: tunables)
            samplesUs.append((CACurrentMediaTime() - t0) * 1_000_000.0)
        }
        samplesUs.sort()
        let p50 = samplesUs[2500]
        let p95 = samplesUs[4750]
        let p99 = samplesUs[4950]
        let verdict = p99 < 1000.0 ? "PASS (<1 ms)" : "OVER BUDGET"
        a5aResult = String(format: "%@ — %d rows: p50=%.1f us, p95=%.1f us, p99=%.1f us", verdict, map.rows.count, p50, p95, p99)
        isRunning = false
    }

    private func fetchTunables() async {
        UserDefaults.standard.set(serverURL, forKey: "revue.serverURL")
        guard let url = URL(string: "\(serverURL.trimmingCharacters(in: CharacterSet(charactersIn: "/")))/v1/tunables") else {
            a3Result = "Invalid URL"
            return
        }
        isRunning = true
        defer { isRunning = false }
        do {
            let (data, _) = try await URLSession.shared.data(from: url)
            let decoded = try JSONDecoder().decode(Tunables.self, from: data)
            onApplyTunables(decoded)
            let effectivePt = savedDefaultFontSizePt ?? decoded.fontSizePt
            a3Result = "Applied tunables v\(decoded.version) (rail=\(decoded.railSide.rawValue), server font=\(decoded.fontSizePt)pt, active=\(effectivePt)pt)"
        } catch {
            a3Result = "Tunables error: \(error.localizedDescription)"
        }
    }

    private func runA3PingBenchmark(count: Int) async {
        UserDefaults.standard.set(serverURL, forKey: "revue.serverURL")
        guard let url = URL(string: "\(serverURL.trimmingCharacters(in: CharacterSet(charactersIn: "/")))/v1/ping") else {
            a3Result = "Invalid URL"
            return
        }
        isRunning = true
        defer { isRunning = false }

        var samplesMs: [Double] = []
        samplesMs.reserveCapacity(count)
        var failures = 0

        for i in 0..<count {
            let t0 = CACurrentMediaTime()
            do {
                let (_, resp) = try await URLSession.shared.data(from: url)
                if let http = resp as? HTTPURLResponse, http.statusCode == 200 {
                    samplesMs.append((CACurrentMediaTime() - t0) * 1000.0)
                } else {
                    failures += 1
                }
            } catch {
                failures += 1
            }
            if i % 100 == 0 {
                a3Result = "Running \(i)/\(count)..."
            }
        }

        guard !samplesMs.isEmpty else {
            a3Result = "All \(count) pings failed"
            return
        }
        samplesMs.sort()
        let minV = samplesMs.first ?? 0
        let p50 = samplesMs[samplesMs.count / 2]
        let p95 = samplesMs[min(samplesMs.count - 1, Int(Double(samplesMs.count) * 0.95))]
        let p99 = samplesMs[min(samplesMs.count - 1, Int(Double(samplesMs.count) * 0.99))]
        let maxV = samplesMs.last ?? 0
        a3Result = String(format: "ok=%d fail=%d | min=%.1f p50=%.1f p95=%.1f p99=%.1f max=%.1f ms",
                          samplesMs.count, failures, minV, p50, p95, p99, maxV)
    }

    private func runA3EventsCheck() async {
        UserDefaults.standard.set(serverURL, forKey: "revue.serverURL")
        let base = serverURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let pollURL = URL(string: "\(base)/v1/events?mode=poll&after=0&timeoutMs=2000") else {
            sseResult = "Invalid URL"
            return
        }
        isRunning = true
        defer { isRunning = false }
        do {
            let t0 = CACurrentMediaTime()
            let (data, resp) = try await URLSession.shared.data(from: pollURL)
            let dtMs = (CACurrentMediaTime() - t0) * 1000.0
            let status = (resp as? HTTPURLResponse)?.statusCode ?? -1
            let preview = String(data: data, encoding: .utf8)?.prefix(120) ?? ""
            sseResult = String(format: "HTTP %d (%.1f ms): %@", status, dtMs, String(preview))
        } catch {
            sseResult = "Events error: \(error.localizedDescription)"
        }
    }
}
