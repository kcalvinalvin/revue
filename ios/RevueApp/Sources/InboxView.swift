import RevueCore
import SwiftUI

enum SelectedReviewTarget: Identifiable, Sendable {
    case live(ReviewSummary)
    case bundledBTCD

    var id: String {
        switch self {
        case let .live(summary): return summary.id
        case .bundledBTCD: return "bundled-btcd-12"
        }
    }
}

struct InboxView: View {
    @State private var serverURL: String = UserDefaults.standard.string(forKey: RevueAPIClient.serverURLDefaultsKey) ?? RevueAPIClient.defaultServerURL
    @State private var reviews: [ReviewSummary] = []
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var activeTarget: SelectedReviewTarget?
    @State private var showServerConfig = false

    var body: some View {
        NavigationStack {
            List {
                if let errorMessage {
                    Section("Server Status") {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(errorMessage)
                                .font(.system(.footnote, design: .monospaced))
                                .foregroundStyle(.orange)
                            Text("Server: \(serverURL)")
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                Section("Live Branches & Local Repos (\(serverHostLabel))") {
                    if isLoading && reviews.isEmpty {
                        HStack(spacing: 12) {
                            ProgressView()
                            Text("Connecting to revued over Tailscale...")
                                .font(.system(.subheadline, design: .monospaced))
                        }
                    } else if reviews.isEmpty {
                        Text("No live reviews loaded. Pull to refresh or check revued on NixOS.")
                            .font(.system(.footnote, design: .monospaced))
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(reviews) { rev in
                            Button {
                                activeTarget = .live(rev)
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 4) {
                                        HStack(spacing: 6) {
                                            if rev.registered {
                                                Text("SENT")
                                                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                                                    .padding(.horizontal, 5)
                                                    .padding(.vertical, 2)
                                                    .background(Color.cyan.opacity(0.22))
                                                    .foregroundStyle(.cyan)
                                                    .clipShape(RoundedRectangle(cornerRadius: 4))
                                            }
                                            Text(rev.repoName)
                                                .font(.system(.headline, design: .monospaced))
                                                .foregroundStyle(.primary)
                                        }
                                        Text("\(rev.branch)  •  \(rev.shortHead)")
                                            .font(.system(.caption, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    VStack(alignment: .trailing, spacing: 3) {
                                        Text("\(rev.commitCount) commits")
                                            .font(.system(.caption, design: .monospaced))
                                            .foregroundStyle(.primary)
                                        if rev.commitCount > 0 {
                                            Text("✓\(rev.approved)  ✗\(rev.rejected)  •\(rev.pending)")
                                                .font(.system(.caption2, design: .monospaced))
                                                .foregroundStyle(.secondary)
                                        } else {
                                            Text("HEAD explore")
                                                .font(.system(.caption2, design: .monospaced))
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                }
                                .padding(.vertical, 4)
                            }
                        }
                    }
                }

                Section("Bundled Offline Fixture (Public btcd)") {
                    Button {
                        activeTarget = .bundledBTCD
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("btcd — 12-commit Stage 1/2 fixture")
                                    .font(.system(.headline, design: .monospaced))
                                    .foregroundStyle(.primary)
                                Text("05585e03..7fd50798 • 32 files • 6,703 lines")
                                    .font(.system(.caption, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 4)
                    }
                    .accessibilityIdentifier("revue.inbox.bundledBTCD")
                }
            }
            .navigationTitle("Revue")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Server") { showServerConfig = true }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Task { await refreshInbox() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                }
            }
            .refreshable {
                await refreshInbox()
            }
            .task {
                await refreshInbox()
            }
            .sheet(isPresented: $showServerConfig) {
                NavigationStack {
                    Form {
                        Section("revued Tailscale Endpoint") {
                            TextField("https://nixos.capybara-banana.ts.net:9443", text: $serverURL)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .font(.system(.body, design: .monospaced))
                        }
                    }
                    .navigationTitle("Server Settings")
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Save") {
                                UserDefaults.standard.set(serverURL, forKey: RevueAPIClient.serverURLDefaultsKey)
                                showServerConfig = false
                                Task { await refreshInbox() }
                            }
                        }
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Cancel") { showServerConfig = false }
                        }
                    }
                }
            }
            .fullScreenCover(item: $activeTarget) { target in
                ReviewReaderCover(target: target, serverURL: serverURL) {
                    activeTarget = nil
                    Task { await refreshInbox() }
                }
                .ignoresSafeArea()
            }
        }
        .preferredColorScheme(.dark)
    }

    private var serverHostLabel: String {
        URL(string: serverURL)?.host ?? serverURL
    }

    private func refreshInbox() async {
        isLoading = true
        defer { isLoading = false }
        let client = RevueAPIClient(baseURLString: serverURL)
        do {
            let list = try await client.listReviews()
            reviews = list
            errorMessage = nil
        } catch {
            errorMessage = "Offline or unreachable: \(error.localizedDescription)"
        }
    }
}

private struct ReviewReaderCover: UIViewControllerRepresentable {
    let target: SelectedReviewTarget
    let serverURL: String
    let onDismiss: () -> Void

    func makeUIViewController(context: Context) -> ReviewShellViewController {
        ReviewShellViewController(target: target, serverURL: serverURL, onDismissToInbox: onDismiss)
    }

    func updateUIViewController(_ uiViewController: ReviewShellViewController, context: Context) {}
}
