import RevueCore
import SwiftUI
import UIKit

private struct DiveFrame: Sendable {
    let title: String
    let filePath: String
    let sha: String
    let fileContent: FileContent
    let savedScrollY: Double
}

private enum CompareSubMode: Equatable, Sendable {
    case netDiff
    case perCommit(showUnchanged: Bool)
    case rangeDiff
}

private struct ActiveComparison: Sendable {
    var response: ReviewCompareResponse
    var subMode: CompareSubMode
    var entryIndex: Int
    var directOnly: Bool

    var visibleEntries: [CompareEntry] {
        switch subMode {
        case let .perCommit(showUnchanged):
            if showUnchanged { return response.entries }
            let changed = response.entries.filter { $0.status != "unchanged" }
            return changed.isEmpty ? response.entries : changed
        default:
            return []
        }
    }

    var currentEntry: CompareEntry? {
        let list = visibleEntries
        guard entryIndex >= 0 && entryIndex < list.count else { return nil }
        return list[entryIndex]
    }
}

/// Full-screen Stage 2 native iPadOS reader:
/// - Recycled opaque Core Text CodeCanvasView
/// - Left-hand thumb rail default (Home, Prev, Back, Next, rest pad, Map)
/// - Live LSP Peek (hover + definition snippet), `Go` dive stack, `Refs` stepping, Whole-file toggle
/// - Dedicated code-free Yes/No tap decision card + Two-tap Push Confirm
/// - Deferred system edge gestures + auto-hidden home indicator (A17)
@MainActor
final class ReviewShellViewController: UIViewController, CodeCanvasDelegate {
    private let target: SelectedReviewTarget
    private let api: RevueAPIClient
    private let onDismissToInbox: (() -> Void)?

    private var liveReviewID: String?
    private var liveDetail: ReviewDetail?
    private var fixture: ReviewFixture?
    private var preferences: ReaderPreferences
    private var serverTunables: Tunables = .default
    private var tunables: Tunables
    private var state: ReviewState
    private var displayMap: DisplayMap?
    private var layoutMetrics: LayoutMetrics

    // Stage 2 navigation & live LSP state
    private var diveStack: [DiveFrame] = []
    private var savedDiffScrollY: Double = 0
    private var activeComparison: ActiveComparison?
    private var compareTask: Task<Void, Never>?
    private var compareRequestToken: Int = 0
    private var currentPeek: PeekResponse?
    private var isLoadingPeek = false
    private var peekTask: Task<Void, Never>?
    private var currentRefs: ReferencesResponse?
    private var currentRefIndex: Int = 0
    private var showingRefsInPane = false
    private var lastPeekContentKey: String = ""
    private var lastPeekRenderSignature: String = ""

    // Chrome containers
    private let topBar = UIView()
    private let inboxButton = UIButton(type: .system)
    private let scopeLabel = UILabel()
    private let textSizeButton = UIButton(type: .system)
    private let diagButton = UIButton(type: .system)

    private let railView = UIView()
    private let mapButton = UIButton(type: .system)
    private let homeButton = UIButton(type: .system)
    private let prevButton = UIButton(type: .system)
    private let backButton = UIButton(type: .system)
    private let nextButton = UIButton(type: .system)
    private let restPadView = UILabel()

    private let codeCanvas = CodeCanvasView()

    private let stripView = UIView()
    private let stripStack = UIStackView()

    private let peekPane = UIView()
    private let peekHeadButton = UIButton(type: .system)
    private let peekSourceLabel = UILabel()
    private let peekBodyText = UITextView()

    private let decisionCard = UIView()
    private let decisionTitleLabel = UILabel()
    private let decisionStatsLabel = UILabel()
    private let yesButton = UIButton(type: .system)
    private let noButton = UIButton(type: .system)
    private let backToCodeButton = UIButton(type: .system)

    private let pushCard = UIView()
    private let pushTitleLabel = UILabel()
    private let pushStartButton = UIButton(type: .system)
    private let pushConfirmButton = UIButton(type: .system)
    private let pushStatusLabel = UILabel()

    private let loadingOverlay = UIActivityIndicatorView(style: .large)

    // A17 Edge Gesture Audit overlay
    private var edgeAuditEnabled = false
    private let edgeAuditBanner = UILabel()
    private var edgeTouchLog: [String] = []

    private var railKeyDownAt: [ObjectIdentifier: CFTimeInterval] = [:]

    init(target: SelectedReviewTarget = .bundledBTCD, serverURL: String? = nil, onDismissToInbox: (() -> Void)? = nil) {
        let loadedPreferences = ReaderPreferencesStore.load()
        let initialTunables = loadedPreferences.applying(to: .default)
        self.target = target
        self.api = RevueAPIClient(baseURLString: serverURL)
        self.onDismissToInbox = onDismissToInbox
        self.preferences = loadedPreferences
        self.tunables = initialTunables
        self.state = ReviewState(commitCount: 1, tunables: initialTunables)
        self.layoutMetrics = LayoutMetrics.compute(sceneWidth: 756, sceneHeight: 1158, tunables: initialTunables)
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        let loadedPreferences = ReaderPreferencesStore.load()
        let initialTunables = loadedPreferences.applying(to: .default)
        self.target = .bundledBTCD
        self.api = RevueAPIClient()
        self.onDismissToInbox = nil
        self.preferences = loadedPreferences
        self.tunables = initialTunables
        self.state = ReviewState(commitCount: 1, tunables: initialTunables)
        self.layoutMetrics = LayoutMetrics.compute(sceneWidth: 756, sceneHeight: 1158, tunables: initialTunables)
        super.init(nibName: nil, bundle: nil)
    }

    // MARK: - iPadOS 27 System Edge Gesture Deferral (A17)
    override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge { .all }
    override var prefersHomeIndicatorAutoHidden: Bool { true }

    override func viewDidLoad() {
        super.viewDidLoad()
        buildUI()
        switch target {
        case .bundledBTCD:
            loadBundledFixture()
            rebuildDisplayMap()
            refreshAllUI()
        case let .live(summary):
            liveReviewID = summary.id
            scopeLabel.text = "Loading \(summary.repoName) @ \(summary.branch)..."
            loadingOverlay.startAnimating()
            Task { await loadLiveReview(id: summary.id) }
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let w = Double(view.bounds.width)
        let h = Double(view.bounds.height)
        guard w > 100 && h > 100 else { return }

        let newLayout = LayoutMetrics.compute(sceneWidth: w, sceneHeight: h, tunables: tunables)
        let widthChanged = abs(newLayout.codeRect.width - layoutMetrics.codeRect.width) > 0.5
        layoutMetrics = newLayout

        applyLayoutFrames()
        if widthChanged || displayMap == nil {
            if widthChanged && state.pane != .closed {
                state.pane = .closed
                triggerLivePeekIfNeeded()
            }
            rebuildDisplayMap()
        }
        refreshAllUI()
    }

    private func loadLiveReview(id: String) async {
        defer { loadingOverlay.stopAnimating() }
        // Also pull live tunables if reachable, preserving saved local text size preferences
        if let remoteTunables = try? await api.fetchTunables() {
            serverTunables = remoteTunables
            preferences = ReaderPreferencesStore.load()
            tunables = preferences.applying(to: remoteTunables)
            let w = Double(view.bounds.width)
            let h = Double(view.bounds.height)
            if w > 100 && h > 100 {
                layoutMetrics = LayoutMetrics.compute(sceneWidth: w, sceneHeight: h, tunables: tunables)
                applyLayoutFrames()
            }
            applyThemeToChrome()
        }
        do {
            let detail = try await api.loadReview(id: id)
            liveDetail = detail
            fixture = detail.asFixture
            var newState = ReviewState(commitCount: max(1, detail.commits.count), tunables: tunables)
            for (i, c) in detail.commits.enumerated() {
                if let d = CommitDecision(rawValue: c.decision) {
                    newState.decisions[i] = d
                }
            }
            // Start on first undecided commit if one exists
            if let firstPending = detail.commits.firstIndex(where: { $0.decision == "undecided" }) {
                newState.commitIndex = firstPending
            }
            state = newState
            rebuildDisplayMap()
            view.setNeedsLayout()
            refreshAllUI()

            if let configuredCmp = detail.compareRef, !configuredCmp.isEmpty {
                await activateComparison(against: configuredCmp, directOnly: false, silentFallback: true)
            }
        } catch {
            scopeLabel.text = "Failed to load review: \(error.localizedDescription)"
            loadBundledFixture()
            rebuildDisplayMap()
            refreshAllUI()
        }
    }

    private func loadBundledFixture() {
        if let url = Bundle.main.url(forResource: "btcd-12-commits", withExtension: "json"),
           let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode(ReviewFixture.self, from: data),
           !decoded.commits.isEmpty {
            fixture = decoded
            state = ReviewState(commitCount: decoded.commits.count, tunables: tunables)
            return
        }
        let fallbackLine = DiffLine(kind: "add", oldNo: nil, newNo: 1, text: "func HelloRevue() { /* missing bundled fixture */ }", spans: nil)
        let fallbackCommit = Commit(
            sha: "0000000", shortSha: "0000000",
            subject: "Fallback fixture",
            body: "", author: "revue", authoredAt: "2026-12-06",
            files: [DiffFile(path: "main.go", oldPath: nil, change: "added", language: "go", notes: nil, added: 1, deleted: 0,
                             hunks: [DiffHunk(oldStart: 0, oldCount: 0, newStart: 1, newCount: 1, section: nil, lines: [fallbackLine])])]
        )
        fixture = ReviewFixture(schemaVersion: 1, repoName: "fallback", baseSha: "0", headSha: "0", commits: [fallbackCommit])
        state = ReviewState(commitCount: 1, tunables: tunables)
    }

    private func buildUI() {
        let pal = ThemePalette.forName(tunables.theme)
        view.backgroundColor = pal.background

        // Top bar (Inbox + scope row + Stage 1 Lab)
        topBar.backgroundColor = pal.chromeBackground
        inboxButton.setTitle("Inbox", for: .normal)
        inboxButton.titleLabel?.font = UIFont.systemFont(ofSize: 13, weight: .semibold)
        inboxButton.tintColor = pal.typeColor
        inboxButton.accessibilityIdentifier = "revue.inboxButton"
        inboxButton.addTarget(self, action: #selector(tapInbox), for: .touchUpInside)
        topBar.addSubview(inboxButton)

        scopeLabel.font = UIFont.monospacedSystemFont(ofSize: 13, weight: .medium)
        scopeLabel.textColor = pal.textPrimary
        scopeLabel.lineBreakMode = .byTruncatingMiddle
        scopeLabel.accessibilityIdentifier = "revue.scopeLabel"
        topBar.addSubview(scopeLabel)

        textSizeButton.setTitle("\(state.fontSizePt)pt", for: .normal)
        textSizeButton.titleLabel?.font = UIFont.monospacedSystemFont(ofSize: 13, weight: .semibold)
        textSizeButton.tintColor = pal.textMuted
        textSizeButton.accessibilityIdentifier = "revue.textSizeButton"
        textSizeButton.addTarget(self, action: #selector(openTextSizePopover), for: .touchUpInside)
        topBar.addSubview(textSizeButton)

        diagButton.setTitle("Lab", for: .normal)
        diagButton.titleLabel?.font = UIFont.systemFont(ofSize: 13, weight: .semibold)
        diagButton.tintColor = pal.textMuted
        diagButton.accessibilityIdentifier = "revue.stage1LabButton"
        diagButton.addTarget(self, action: #selector(openStage1Lab), for: .touchUpInside)
        topBar.addSubview(diagButton)
        view.addSubview(topBar)

        // Code canvas
        codeCanvas.canvasDelegate = self
        view.addSubview(codeCanvas)

        // Left-hand thumb rail (default)
        railView.backgroundColor = pal.chromeBackground
        railView.accessibilityIdentifier = "revue.rail"
        view.addSubview(railView)

        configureRailButton(mapButton, title: "Map", id: "revue.rail.map", action: #selector(tapMap(_:)))
        configureRailButton(homeButton, title: "Home", id: "revue.rail.home", action: #selector(tapHome(_:)))
        configureRailButton(prevButton, title: "Prev", id: "revue.rail.prev", action: #selector(tapPrev(_:)))
        configureRailButton(backButton, title: "Back", id: "revue.rail.back", action: #selector(tapBack(_:)))
        configureRailButton(nextButton, title: "Next", id: "revue.rail.next", action: #selector(tapNext(_:)))
        nextButton.backgroundColor = pal.typeColor.withAlphaComponent(0.22)

        restPadView.text = "rest"
        restPadView.textAlignment = .center
        restPadView.font = UIFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        restPadView.textColor = pal.textMuted
        restPadView.layer.cornerRadius = 10
        restPadView.layer.borderWidth = 1
        restPadView.layer.borderColor = pal.border.withAlphaComponent(0.5).cgColor
        railView.addSubview(restPadView)

        // Bottom verb strip
        stripView.backgroundColor = pal.chromeBackground
        stripView.accessibilityIdentifier = "revue.strip"
        stripStack.axis = .horizontal
        stripStack.spacing = 8
        stripStack.distribution = .fillEqually
        stripView.addSubview(stripStack)
        view.addSubview(stripView)

        // On-demand peek pane (header is tappable -> dives like `Go`, interaction.md §4)
        peekPane.backgroundColor = pal.paneBackground
        peekPane.layer.cornerRadius = 10
        peekPane.layer.borderWidth = 1.5
        peekPane.layer.borderColor = pal.pickHighlightStroke.cgColor
        peekPane.isHidden = true
        peekPane.accessibilityIdentifier = "revue.peekPane"

        peekHeadButton.contentHorizontalAlignment = .left
        peekHeadButton.titleLabel?.font = UIFont.monospacedSystemFont(ofSize: 17, weight: .bold)
        peekHeadButton.setTitleColor(pal.textPrimary, for: .normal)
        peekHeadButton.titleLabel?.lineBreakMode = .byTruncatingTail
        peekHeadButton.accessibilityIdentifier = "revue.peekHead"
        peekHeadButton.addTarget(self, action: #selector(tapGoDive), for: .touchUpInside)
        peekPane.addSubview(peekHeadButton)

        peekSourceLabel.font = UIFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        peekSourceLabel.textColor = pal.typeColor
        peekSourceLabel.lineBreakMode = .byTruncatingMiddle
        peekPane.addSubview(peekSourceLabel)

        peekBodyText.backgroundColor = .clear
        peekBodyText.isEditable = false
        peekBodyText.isSelectable = false
        peekBodyText.font = UIFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        peekBodyText.textColor = pal.textPrimary
        peekBodyText.textContainerInset = UIEdgeInsets(top: 4, left: 0, bottom: 4, right: 0)
        peekBodyText.textContainer.lineFragmentPadding = 0
        peekPane.addSubview(peekBodyText)
        view.addSubview(peekPane)

        buildDecisionCard(palette: pal)
        view.addSubview(decisionCard)

        buildPushCard(palette: pal)
        view.addSubview(pushCard)

        loadingOverlay.color = pal.typeColor
        loadingOverlay.hidesWhenStopped = true
        view.addSubview(loadingOverlay)

        edgeAuditBanner.backgroundColor = UIColor.systemOrange.withAlphaComponent(0.92)
        edgeAuditBanner.textColor = .black
        edgeAuditBanner.font = UIFont.monospacedSystemFont(ofSize: 12, weight: .bold)
        edgeAuditBanner.textAlignment = .center
        edgeAuditBanner.isHidden = true
        view.addSubview(edgeAuditBanner)
    }

    private func configureRailButton(_ btn: UIButton, title: String, id: String, action: Selector) {
        let pal = ThemePalette.forName(tunables.theme)
        btn.setTitle(title, for: .normal)
        btn.setTitleColor(pal.textPrimary, for: .normal)
        btn.titleLabel?.font = UIFont.systemFont(ofSize: 13, weight: .semibold)
        btn.titleLabel?.numberOfLines = 2
        btn.titleLabel?.textAlignment = .center
        btn.backgroundColor = pal.railButtonBackground
        btn.layer.cornerRadius = 10
        btn.accessibilityIdentifier = id
        btn.addTarget(self, action: #selector(railKeyTouchDown(_:)), for: .touchDown)
        btn.addTarget(self, action: #selector(railKeyTouchCancel(_:)), for: [.touchUpOutside, .touchCancel])
        btn.addTarget(self, action: action, for: .touchUpInside)
        railView.addSubview(btn)
    }

    private func buildDecisionCard(palette pal: ThemePalette) {
        decisionCard.backgroundColor = pal.background
        decisionCard.isHidden = true
        decisionCard.accessibilityIdentifier = "revue.decisionCard"

        decisionTitleLabel.font = UIFont.monospacedSystemFont(ofSize: 18, weight: .bold)
        decisionTitleLabel.textColor = pal.textPrimary
        decisionTitleLabel.numberOfLines = 3
        decisionCard.addSubview(decisionTitleLabel)

        decisionStatsLabel.font = UIFont.monospacedSystemFont(ofSize: 14, weight: .regular)
        decisionStatsLabel.textColor = pal.textMuted
        decisionStatsLabel.numberOfLines = 4
        decisionCard.addSubview(decisionStatsLabel)

        noButton.setTitle("No (Reject)", for: .normal)
        noButton.setTitleColor(.white, for: .normal)
        noButton.titleLabel?.font = UIFont.systemFont(ofSize: 20, weight: .bold)
        noButton.backgroundColor = UIColor.systemRed.withAlphaComponent(0.85)
        noButton.layer.cornerRadius = 14
        noButton.accessibilityIdentifier = "revue.decision.no"
        noButton.addTarget(self, action: #selector(tapDecisionNo), for: .touchUpInside)
        decisionCard.addSubview(noButton)

        yesButton.setTitle("Yes (Approve)", for: .normal)
        yesButton.setTitleColor(.white, for: .normal)
        yesButton.titleLabel?.font = UIFont.systemFont(ofSize: 20, weight: .bold)
        yesButton.backgroundColor = UIColor.systemGreen.withAlphaComponent(0.85)
        yesButton.layer.cornerRadius = 14
        yesButton.accessibilityIdentifier = "revue.decision.yes"
        yesButton.addTarget(self, action: #selector(tapDecisionYes), for: .touchUpInside)
        decisionCard.addSubview(yesButton)

        backToCodeButton.setTitle("Return to Code", for: .normal)
        backToCodeButton.titleLabel?.font = UIFont.systemFont(ofSize: 15, weight: .medium)
        backToCodeButton.tintColor = pal.typeColor
        backToCodeButton.accessibilityIdentifier = "revue.decision.returnToCode"
        backToCodeButton.addTarget(self, action: #selector(tapReturnToCode), for: .touchUpInside)
        decisionCard.addSubview(backToCodeButton)
    }

    private func buildPushCard(palette pal: ThemePalette) {
        pushCard.backgroundColor = pal.background
        pushCard.isHidden = true
        pushCard.accessibilityIdentifier = "revue.pushCard"

        pushTitleLabel.font = UIFont.monospacedSystemFont(ofSize: 18, weight: .bold)
        pushTitleLabel.textColor = pal.textPrimary
        pushTitleLabel.numberOfLines = 5
        pushCard.addSubview(pushTitleLabel)

        pushStartButton.setTitle("1. Push Branch", for: .normal)
        pushStartButton.setTitleColor(.white, for: .normal)
        pushStartButton.titleLabel?.font = UIFont.systemFont(ofSize: 18, weight: .bold)
        pushStartButton.backgroundColor = UIColor.systemBlue
        pushStartButton.layer.cornerRadius = 14
        pushStartButton.addTarget(self, action: #selector(tapPushStart), for: .touchUpInside)
        pushCard.addSubview(pushStartButton)

        pushConfirmButton.setTitle("2. Confirm Push (600ms, >=200pt)", for: .normal)
        pushConfirmButton.setTitleColor(.white, for: .normal)
        pushConfirmButton.titleLabel?.font = UIFont.systemFont(ofSize: 18, weight: .bold)
        pushConfirmButton.backgroundColor = UIColor.systemOrange
        pushConfirmButton.layer.cornerRadius = 14
        pushConfirmButton.isHidden = true
        pushConfirmButton.addTarget(self, action: #selector(tapPushConfirm), for: .touchUpInside)
        pushCard.addSubview(pushConfirmButton)

        pushStatusLabel.font = UIFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        pushStatusLabel.textColor = pal.textMuted
        pushStatusLabel.numberOfLines = 4
        pushCard.addSubview(pushStatusLabel)
    }

    private func applyLayoutFrames() {
        let m = layoutMetrics
        let topChromeH = CGFloat(m.statusHeight + m.scopeHeight)

        railView.frame = CGRect(x: m.railRect.x, y: m.railRect.y, width: m.railRect.width, height: m.railRect.height)

        let mainX = (tunables.railSide == .left) ? CGFloat(m.railRect.maxX) : 0
        let mainW = CGFloat(m.sceneWidth - m.railRect.width - tunables.edgeInsetPt)
        topBar.frame = CGRect(x: mainX, y: 0, width: mainW, height: topChromeH)
        let inboxW: CGFloat = (onDismissToInbox != nil) ? 56 : 0
        let diagW: CGFloat = 46
        let textSizeW: CGFloat = 60
        inboxButton.frame = CGRect(x: 6, y: CGFloat(m.statusHeight), width: inboxW, height: CGFloat(m.scopeHeight))
        inboxButton.isHidden = (onDismissToInbox == nil)
        scopeLabel.frame = CGRect(x: inboxW + 10, y: CGFloat(m.statusHeight), width: max(80, mainW - inboxW - textSizeW - diagW - 22), height: CGFloat(m.scopeHeight))
        textSizeButton.frame = CGRect(x: mainW - diagW - textSizeW - 10, y: CGFloat(m.statusHeight), width: textSizeW, height: CGFloat(m.scopeHeight))
        diagButton.frame = CGRect(x: mainW - diagW - 6, y: CGFloat(m.statusHeight), width: diagW, height: CGFloat(m.scopeHeight))

        codeCanvas.frame = CGRect(
            x: CGFloat(m.gutterRect.x),
            y: CGFloat(m.codeRect.y),
            width: CGFloat(m.gutterRect.width + m.codeRect.width),
            height: CGFloat(m.codeRect.height)
        )
        loadingOverlay.center = codeCanvas.center

        stripView.frame = CGRect(x: m.stripRect.x, y: m.stripRect.y, width: m.stripRect.width, height: m.stripRect.height)
        stripStack.frame = stripView.bounds.insetBy(dx: 8, dy: 6)

        // Rail cluster
        let keyW: CGFloat = max(48, railView.bounds.width - 8)
        let keyX: CGFloat = (railView.bounds.width - keyW) * 0.5
        let gap: CGFloat = 8
        var y = railView.bounds.height - CGFloat(tunables.railBottomEmptyPt)

        y -= 60
        restPadView.frame = CGRect(x: keyX, y: y, width: keyW, height: 60)
        y -= (gap + 84)
        nextButton.frame = CGRect(x: keyX, y: y, width: keyW, height: 84)
        y -= (gap + 60)
        backButton.frame = CGRect(x: keyX, y: y, width: keyW, height: 60)
        y -= (gap + 60)
        prevButton.frame = CGRect(x: keyX, y: y, width: keyW, height: 60)
        y -= (gap + 60)
        homeButton.frame = CGRect(x: keyX, y: y, width: keyW, height: 60)

        let mapTop = max(CGFloat(m.statusHeight) + 8, 40)
        let mapH = max(60, y - gap - mapTop)
        mapButton.frame = CGRect(x: keyX, y: mapTop, width: keyW, height: min(140, mapH))

        // Decision card
        decisionCard.frame = codeCanvas.frame
        let pad: CGFloat = 28
        let cw = decisionCard.bounds.width - pad * 2
        decisionTitleLabel.frame = CGRect(x: pad, y: 48, width: cw, height: 76)
        decisionStatsLabel.frame = CGRect(x: pad, y: 132, width: cw, height: 96)
        let btnW = min(220, (cw - 80) * 0.5)
        noButton.frame = CGRect(x: pad, y: 280, width: btnW, height: 110)
        yesButton.frame = CGRect(x: decisionCard.bounds.width - pad - btnW, y: 280, width: btnW, height: 110)
        backToCodeButton.frame = CGRect(x: pad, y: 430, width: cw, height: 48)

        // Push card
        pushCard.frame = codeCanvas.frame
        pushTitleLabel.frame = CGRect(x: pad, y: 48, width: cw, height: 130)
        pushStartButton.frame = CGRect(x: pad, y: 200, width: min(320, cw), height: 76)
        pushConfirmButton.frame = CGRect(x: pad, y: 490, width: min(360, cw), height: 76)
        pushStatusLabel.frame = CGRect(x: pad, y: 586, width: cw, height: 96)

        edgeAuditBanner.frame = CGRect(x: mainX, y: topChromeH, width: mainW, height: 28)
    }

    private func currentMetrics() -> GridMetrics {
        let narrow = tunables.fontFamily.lowercased().contains("iosevka")
        let measured = CodeCanvasView.measuredCellWidth(
            fontName: tunables.fontFamily,
            size: CGFloat(state.fontSizePt)
        )
        return GridMetrics(
            codeWidthPt: layoutMetrics.codeRect.width,
            fontSizePt: state.fontSizePt,
            tabWidth: tunables.tabWidth,
            narrowFont: narrow,
            measuredCellWidthPt: measured
        )
    }

    private func activeDisplayCommit() -> Commit? {
        if let cmp = activeComparison {
            switch cmp.subMode {
            case .netDiff:
                return cmp.response.netDiff
            case .perCommit:
                return cmp.currentEntry?.commit
            case .rangeDiff:
                return nil
            }
        }
        guard let fixture, !fixture.commits.isEmpty else { return nil }
        return fixture.commits[min(state.commitIndex, fixture.commits.count - 1)]
    }

    private func branchCommitIndex(forSHA sha: String) -> Int? {
        guard !sha.isEmpty, let fixture else { return nil }
        return fixture.commits.firstIndex(where: { $0.sha == sha })
    }

    private func isCurrentViewDecidable() -> Bool {
        guard diveStack.isEmpty else { return false }
        if let cmp = activeComparison {
            guard case .perCommit = cmp.subMode,
                  let entry = cmp.currentEntry,
                  entry.decidable,
                  branchCommitIndex(forSHA: entry.commit.sha) != nil else {
                return false
            }
            return true
        }
        return fixture != nil
    }

    private func rebuildDisplayMap() {
        let metrics = currentMetrics()
        if let topDive = diveStack.last {
            displayMap = DisplayMap.buildWholeFile(file: topDive.fileContent, metrics: metrics)
            return
        }
        if let cmp = activeComparison {
            switch cmp.subMode {
            case .netDiff:
                let key = "compare:net:\(cmp.response.againstSha):\(cmp.response.headSha):\(cmp.response.netDiffMethod):\(cmp.directOnly)"
                displayMap = DisplayMap.build(
                    commit: cmp.response.netDiff,
                    metrics: metrics,
                    cacheKey: key,
                    collapsedFiles: state.collapsedFiles(forScope: key)
                )
            case .perCommit:
                if let entry = cmp.currentEntry {
                    let key = "compare:entry:\(cmp.response.againstSha):\(entry.status):\(entry.commit.sha):\(entry.interdiffMode ?? "")"
                    displayMap = DisplayMap.build(
                        commit: entry.commit,
                        metrics: metrics,
                        cacheKey: key,
                        collapsedFiles: state.collapsedFiles(forScope: key)
                    )
                } else {
                    let key = "compare:empty:\(cmp.response.againstSha):\(cmp.response.headSha)"
                    displayMap = DisplayMap.build(
                        commit: cmp.response.netDiff,
                        metrics: metrics,
                        cacheKey: key,
                        collapsedFiles: state.collapsedFiles(forScope: key)
                    )
                }
            case .rangeDiff:
                let moved = cmp.response.baseMovedCommits > 0 ? " • base moved +\(cmp.response.baseMovedCommits)" : ""
                let subtitle = "\(cmp.response.againstRef) (\(cmp.response.againstShortSha)) -> \(cmp.response.headShortSha) • \(cmp.response.relation)\(moved)"
                let key = "compare:range:\(cmp.response.againstSha):\(cmp.response.headSha)"
                displayMap = DisplayMap.buildRangeDiff(
                    title: "git range-diff vs \(cmp.response.againstRef)",
                    subtitle: subtitle,
                    text: cmp.response.rangeDiffText ?? "",
                    metrics: metrics,
                    cacheKey: key,
                    collapsedFiles: state.collapsedFiles(forScope: key)
                )
            }
            return
        }
        guard let fixture, state.commitIndex < fixture.commits.count else { return }
        let commit = fixture.commits[state.commitIndex]
        displayMap = DisplayMap.build(
            commit: commit,
            metrics: metrics,
            collapsedFiles: state.collapsedFiles(forScope: commit.sha)
        )
    }

    private func refreshAllUI(targetScrollY: Double? = nil) {
        guard let fixture, let map = displayMap else { return }
        let fallbackCommit = fixture.commits[min(state.commitIndex, fixture.commits.count - 1)]
        let currentCommit = activeDisplayCommit() ?? fallbackCommit

        if let dive = diveStack.last {
            scopeLabel.text = "dive (\(diveStack.count)) • \(dive.filePath) @ \(String(dive.sha.prefix(8)))"
            stripView.backgroundColor = UIColor(red: 0.25, green: 0.19, blue: 0.08, alpha: 1.0) // amber tint off diff
        } else if let cmp = activeComparison {
            stripView.backgroundColor = UIColor(red: 0.14, green: 0.16, blue: 0.28, alpha: 1.0) // cool indigo tint in compare mode
            let r = cmp.response
            let targetLabel = formatCompareTargetLabel(r)
            switch cmp.subMode {
            case .netDiff:
                let moved = r.baseMovedCommits > 0 ? " • +\(r.baseMovedCommits) base" : ""
                scopeLabel.text = "DIFF vs \(targetLabel) • +\(r.summary.netAdded) -\(r.summary.netDeleted) (\(r.summary.netFiles)f)\(moved)"
            case .perCommit:
                let list = cmp.visibleEntries
                if let entry = cmp.currentEntry {
                    let decMark: String
                    if let idx = branchCommitIndex(forSHA: entry.commit.sha) {
                        switch state.decisions[idx] ?? .undecided {
                        case .yes: decMark = " [YES]"
                        case .no: decMark = " [NO]"
                        case .undecided: decMark = ""
                        }
                    } else {
                        decMark = ""
                    }
                    scopeLabel.text = "vs \(r.againstShortSha) • \(cmp.entryIndex + 1)/\(list.count) [\(entry.status.uppercased())]\(decMark) • \(entry.commit.shortSha) • \(entry.commit.subject)"
                } else {
                    scopeLabel.text = "vs \(targetLabel) • no changed commits"
                }
            case .rangeDiff:
                scopeLabel.text = "RANGE-DIFF vs \(targetLabel) • \(r.summary.reworked) reworked, \(r.summary.new) new, \(r.summary.unchanged) same"
            }
        } else {
            stripView.backgroundColor = ThemePalette.forName(tunables.theme).chromeBackground
            let decisionMark: String
            switch state.decisions[state.commitIndex] ?? .undecided {
            case .yes: decisionMark = " [YES]"
            case .no: decisionMark = " [NO]"
            case .undecided: decisionMark = ""
            }
            scopeLabel.text = "commit \(state.commitIndex + 1)/\(fixture.commits.count)\(decisionMark) • \(currentCommit.shortSha) • \(currentCommit.subject)"
        }
        updateTextSizeButtonAppearance()

        // Next button label
        let maxScroll = max(0, map.totalHeightPt - layoutMetrics.codeRect.height)
        if state.screen != .code {
            nextButton.setTitle("—", for: .normal)
        } else if !diveStack.isEmpty {
            nextButton.setTitle("Page\nDown", for: .normal)
        } else if state.scrollY >= maxScroll - 2.0 {
            nextButton.setTitle(isCurrentViewDecidable() ? "Decide" : "End", for: .normal)
        } else {
            let remainingRows = max(1, Int(ceil((maxScroll - state.scrollY) / map.metrics.rowHeightPt)))
            nextButton.setTitle("Next\n(\(remainingRows)r)", for: .normal)
        }

        let pickedToken: RenderToken?
        if case let .token(pick) = state.pane {
            pickedToken = pick.primary
        } else {
            pickedToken = nil
        }
        codeCanvas.configure(
            map: map,
            tunables: tunables,
            gutterWidth: CGFloat(layoutMetrics.gutterRect.width),
            readingLineY: CGFloat(layoutMetrics.readingLineY),
            pickedToken: pickedToken,
            stickyHeadersEnabled: diveStack.isEmpty && tunables.readingLineMode != .top,
            targetScrollOffsetY: targetScrollY.map { CGFloat($0) }
        )

        switch state.screen {
        case .code:
            decisionCard.isHidden = true
            pushCard.isHidden = true
            updatePeekPane()
        case .decisionCard:
            peekPane.isHidden = true
            pushCard.isHidden = true
            decisionCard.isHidden = false
            let added = currentCommit.files.reduce(0) { $0 + $1.added }
            let deleted = currentCommit.files.reduce(0) { $0 + $1.deleted }
            if let cmp = activeComparison, let entry = cmp.currentEntry {
                decisionTitleLabel.text = "Interdiff [\(entry.status.uppercased())]: \(entry.commit.subject)"
                decisionStatsLabel.text = "\(entry.commit.shortSha) vs \(cmp.response.againstShortSha) • \(entry.commit.files.count) files (+\(added) / -\(deleted))\nTap Yes or No below (armed after \(tunables.decisionArmDelayMs) ms)."
            } else {
                decisionTitleLabel.text = "Commit \(state.commitIndex + 1) of \(fixture.commits.count): \(currentCommit.subject)"
                decisionStatsLabel.text = "\(currentCommit.shortSha) • \(currentCommit.files.count) files (+\(added) / -\(deleted))\nTap Yes or No below (armed after \(tunables.decisionArmDelayMs) ms)."
            }
        case let .pushCard(pressedAt, _):
            peekPane.isHidden = true
            decisionCard.isHidden = true
            pushCard.isHidden = false
            let host = liveDetail?.push?.host ?? "github.com"
            let branch = liveDetail?.branch ?? "branch"
            let rewriteWarning = (liveDetail?.push?.rewrites == true) ? "\nWARNING: force pushes over remote branch" : ""
            pushTitleLabel.text = "All \(fixture.commits.count) commits approved!\nRepo: \(fixture.repoName) (\(branch))\nHead: \(fixture.headSha.prefix(12))\nHost: \(host)\(rewriteWarning)"
            pushConfirmButton.isHidden = (pressedAt == nil)
        }

        rebuildStripSlots()
    }

    private func setPeekHeader(_ attributedTitle: NSAttributedString) {
        peekHeadButton.setAttributedTitle(attributedTitle, for: .normal)
        peekHeadButton.accessibilityLabel = attributedTitle.string
    }

    private func setPeekBody(_ document: PeekDocument, contentKey: String) {
        let pal = ThemePalette.forName(tunables.theme)
        let peekFontSize = max(13.0, min(16.0, CGFloat(state.fontSizePt)))
        let renderSig = "\(contentKey)|\(tunables.theme)|\(tunables.fontFamily)|\(Int(peekFontSize))|\(tunables.tabWidth)"
        guard renderSig != lastPeekRenderSignature else { return }

        let contentChanged = (contentKey != lastPeekContentKey)
        let priorOffset = peekBodyText.contentOffset
        peekBodyText.attributedText = PeekAttributedBuilder.build(
            document: document,
            palette: pal,
            fontFamily: tunables.fontFamily,
            fontSize: peekFontSize
        )
        lastPeekRenderSignature = renderSig
        if contentChanged {
            lastPeekContentKey = contentKey
            peekBodyText.setContentOffset(.zero, animated: false)
        } else {
            peekBodyText.setContentOffset(priorOffset, animated: false)
        }
    }

    private func updatePeekPane() {
        guard let map = displayMap else {
            peekPane.isHidden = true
            lastPeekContentKey = ""
            lastPeekRenderSignature = ""
            return
        }
        let commit = activeDisplayCommit()
        let pal = ThemePalette.forName(tunables.theme)

        switch state.pane {
        case .closed:
            peekPane.isHidden = true
            lastPeekContentKey = ""
            lastPeekRenderSignature = ""

        case let .token(pick):
            peekPane.isHidden = false
            let tok = pick.primary
            let filePath = commit.map { activeFilePath(for: tok, in: $0) } ?? (diveStack.last?.filePath ?? "")

            if showingRefsInPane, let refs = currentRefs, let sites = refs.sites, !sites.isEmpty {
                let idx = max(0, min(sites.count - 1, currentRefIndex))
                let site = sites[idx]
                let tag = site.inChange ? "in change" : "repo"
                setPeekHeader(PeekAttributedBuilder.referenceHeaderTitle(
                    index: idx,
                    total: sites.count,
                    path: site.path,
                    line: site.line,
                    palette: pal,
                    fontFamily: tunables.fontFamily
                ))
                let goHint = !site.path.hasPrefix("/") ? " • tap header to Go" : ""
                peekSourceLabel.text = "\(refs.source) • \(tag) • \(refs.latencyMs) ms\(goHint)"
                let doc = PeekDocument.build(
                    referenceSite: site,
                    language: currentPeek?.language ?? "",
                    tabWidth: tunables.tabWidth
                )
                setPeekBody(doc, contentKey: "ref:\(tok.id):\(idx):\(site.path):\(site.line)")
            } else {
                setPeekHeader(PeekAttributedBuilder.tokenHeaderTitle(
                    token: tok,
                    palette: pal,
                    fontFamily: tunables.fontFamily
                ))
                if isLoadingPeek {
                    peekSourceLabel.text = "Asking live LSP • \(filePath):\(tok.lineNo)..."
                    setPeekBody(PeekDocument.plain("", style: .muted), contentKey: "loading:\(tok.id)")
                } else if let peek = currentPeek, peek.found {
                    let goHint = (peek.definition?.inRepo == true) ? " • tap header to Go" : ""
                    peekSourceLabel.text = "\(peek.source) • \(peek.latencyMs) ms\(goHint)"
                    let doc = PeekDocument.build(peek: peek, tabWidth: tunables.tabWidth)
                    let defKey = peek.definition.map { "\($0.path):\($0.line)" } ?? ""
                    setPeekBody(doc, contentKey: "peek:\(tok.id):\(peek.source):\(defKey)")
                } else if liveReviewID != nil && tok.answerable {
                    let src = currentPeek?.source ?? "no answer"
                    peekSourceLabel.text = "\(src) • \(filePath):\(tok.lineNo)"
                    setPeekBody(
                        PeekDocument.plain("No definition or hover returned at this position.", style: .muted),
                        contentKey: "empty:\(tok.id):\(src)"
                    )
                } else if tok.answerable {
                    peekSourceLabel.text = "Bundled fixture • \(filePath):\(tok.lineNo) (open live branch for gopls/rust-analyzer)"
                    setPeekBody(
                        PeekDocument.plain("Token: \(tok.text)\nPick->paint: \(String(format: "%.2f ms", codeCanvas.lastPickToPaintMs))", style: .muted),
                        contentKey: "fixture:\(tok.id)"
                    )
                } else {
                    peekSourceLabel.text = "no answer, text only • \(filePath):\(tok.lineNo)"
                    setPeekBody(PeekDocument.plain("Use Copy.", style: .muted), contentKey: "copy:\(tok.id)")
                }
            }
            positionPeekPane(avoidingContentY: pick.primaryGlyphRect.minY, rowHeight: map.metrics.rowHeightPt)

        case let .line(rowIndex, lineNo):
            peekPane.isHidden = false
            setPeekHeader(PeekAttributedBuilder.plainHeaderTitle(
                "Line \(lineNo)",
                palette: pal,
                fontFamily: tunables.fontFamily
            ))
            peekSourceLabel.text = "Picked from gutter"
            let doc: PeekDocument
            if rowIndex < map.rows.count {
                doc = PeekDocument.build(displayRow: map.rows[rowIndex])
            } else {
                doc = PeekDocument.plain("", style: .plain)
            }
            setPeekBody(doc, contentKey: "line:\(rowIndex):\(lineNo)")
            positionPeekPane(avoidingContentY: map.rowTopY(rowIndex), rowHeight: map.metrics.rowHeightPt)
        }
    }

    private func positionPeekPane(avoidingContentY contentY: Double, rowHeight: Double) {
        let localY = CGFloat(contentY) - codeCanvas.contentOffset.y
        let paneH: CGFloat = min(280, codeCanvas.bounds.height * 0.44)
        let safeMargin = CGFloat(rowHeight * 2.2)
        let paneX = codeCanvas.frame.minX + 10
        let paneW = codeCanvas.frame.width - 20

        let paneY: CGFloat
        if localY >= CGFloat(layoutMetrics.readingLineY) - 8 {
            paneY = max(codeCanvas.frame.minY + 8, codeCanvas.frame.minY + CGFloat(layoutMetrics.readingLineY) - paneH - 12)
        } else if localY > codeCanvas.bounds.height * 0.5 {
            paneY = codeCanvas.frame.minY + 8
        } else {
            let below = codeCanvas.frame.minY + localY + safeMargin
            paneY = min(codeCanvas.frame.maxY - paneH - 8, below)
        }

        peekPane.frame = CGRect(x: paneX, y: paneY, width: paneW, height: paneH)
        let innerW = paneW - 24
        peekHeadButton.frame = CGRect(x: 12, y: 8, width: innerW, height: 28)
        peekSourceLabel.frame = CGRect(x: 12, y: 36, width: innerW, height: 18)
        peekBodyText.frame = CGRect(x: 12, y: 56, width: innerW, height: max(40, paneH - 64))
    }

    private func rebuildStripSlots() {
        for v in stripStack.arrangedSubviews {
            stripStack.removeArrangedSubview(v)
            v.removeFromSuperview()
        }

        var slots: [(title: String, id: String, selector: Selector)] = []
        switch state.pane {
        case .closed:
            if !diveStack.isEmpty {
                slots = [
                    ("Diff", "revue.strip.returnDiff", #selector(tapHome(_:))),
                    ("Back", "revue.strip.back", #selector(tapBack(_:))),
                    ("Theme", "revue.strip.theme", #selector(tapToggleTheme)),
                ]
            } else if let cmp = activeComparison {
                let changedCount = cmp.response.summary.changedCommitCount
                let commitsTitle = changedCount > 0 ? "Commits \(changedCount)" : "Commits"
                switch cmp.subMode {
                case .netDiff:
                    slots = [
                        ("File", "revue.strip.wholeFile", #selector(tapOpenWholeFile)),
                        (commitsTitle, "revue.strip.compareCommits", #selector(tapComparePerCommit)),
                        ("Range", "revue.strip.compareRange", #selector(tapCompareRangeDiff)),
                        ("Target", "revue.strip.compareTarget", #selector(tapOpenComparePicker)),
                        ("Full", "revue.strip.compareExit", #selector(tapExitCompare)),
                    ]
                case .perCommit:
                    slots = [
                        ("File", "revue.strip.wholeFile", #selector(tapOpenWholeFile)),
                        ("Net", "revue.strip.compareNet", #selector(tapCompareNetDiff)),
                        ("Prev Cmt", "revue.strip.prevCommit", #selector(tapPrevCommit)),
                        ("Next Cmt", "revue.strip.nextCommit", #selector(tapNextCommit)),
                        ("Target", "revue.strip.compareTarget", #selector(tapOpenComparePicker)),
                        ("Full", "revue.strip.compareExit", #selector(tapExitCompare)),
                    ]
                    if state.lastDecidedCommit != nil {
                        slots.append(("Undo", "revue.strip.undo", #selector(tapUndo)))
                    }
                case .rangeDiff:
                    slots = [
                        ("Net", "revue.strip.compareNet", #selector(tapCompareNetDiff)),
                        (commitsTitle, "revue.strip.compareCommits", #selector(tapComparePerCommit)),
                        ("Target", "revue.strip.compareTarget", #selector(tapOpenComparePicker)),
                        ("Full", "revue.strip.compareExit", #selector(tapExitCompare)),
                    ]
                }
            } else {
                slots = [
                    ("File", "revue.strip.wholeFile", #selector(tapOpenWholeFile)),
                    ("Diff vs", "revue.strip.compare", #selector(tapOpenComparePicker)),
                    ("Prev Cmt", "revue.strip.prevCommit", #selector(tapPrevCommit)),
                    ("Next Cmt", "revue.strip.nextCommit", #selector(tapNextCommit)),
                    ("Rail", "revue.strip.flipRail", #selector(tapFlipRail)),
                    ("Theme", "revue.strip.theme", #selector(tapToggleTheme)),
                    ("Undo", "revue.strip.undo", #selector(tapUndo)),
                ]
            }
        case let .token(pick):
            if showingRefsInPane, let refs = currentRefs, (refs.sites?.isEmpty == false) {
                slots = [
                    ("Prev Ref", "revue.strip.prevRef", #selector(tapPrevRef)),
                    ("Next Ref", "revue.strip.nextRef", #selector(tapNextRef)),
                    ("Go Site", "revue.strip.goRef", #selector(tapGoCurrentRef)),
                    ("Def", "revue.strip.backToDef", #selector(tapShowDefInPane)),
                    ("Close", "revue.strip.close", #selector(tapBack(_:))),
                ]
            } else {
                if currentPeek?.definition?.inRepo == true {
                    slots.append(("Go", "revue.strip.go", #selector(tapGoDive)))
                }
                if liveReviewID != nil && pick.primary.answerable {
                    let refsTitle = currentRefs.map { "Refs \($0.count)" } ?? "Refs"
                    slots.append((refsTitle, "revue.strip.refs", #selector(tapRefs)))
                }
                slots.append(("Copy", "revue.strip.copy", #selector(tapCopy)))
                if let alt = pick.secondary {
                    slots.append(("or: \(alt.text)", "revue.strip.orChip", #selector(tapOrChip)))
                }
                slots.append(("Close", "revue.strip.close", #selector(tapBack(_:))))
            }
        case let .line(rowIndex, _):
            if diveStack.isEmpty,
               let map = displayMap,
               let fi = map.fileIndex(forRowIndex: rowIndex),
               map.collapsibleFileIndices.contains(fi) {
                let title = map.collapsedFiles.contains(fi) ? "Expand" : "Collapse"
                slots.append((title, "revue.strip.toggleCollapseFile", #selector(tapToggleCurrentLineFileCollapse)))
            }
            if let commit = activeDisplayCommit(), !commit.files.isEmpty, !activeCommitSHA().isEmpty {
                slots.append(("File", "revue.strip.wholeFile", #selector(tapOpenWholeFile)))
            }
            slots.append(("Copy", "revue.strip.copy", #selector(tapCopy)))
            slots.append(("Close", "revue.strip.close", #selector(tapBack(_:))))
        }

        let pal = ThemePalette.forName(tunables.theme)
        for slot in slots {
            let btn = UIButton(type: .system)
            btn.setTitle(slot.title, for: .normal)
            btn.setTitleColor(pal.textPrimary, for: .normal)
            btn.titleLabel?.font = UIFont.systemFont(ofSize: 13, weight: .semibold)
            btn.backgroundColor = pal.railButtonBackground
            btn.layer.cornerRadius = 10
            btn.accessibilityIdentifier = slot.id
            btn.addTarget(self, action: slot.selector, for: .touchUpInside)
            stripStack.addArrangedSubview(btn)
        }
    }

    private func activeFilePath(for tok: RenderToken, in commit: Commit) -> String {
        if let dive = diveStack.last {
            return dive.filePath
        }
        return (tok.fileIndex < commit.files.count) ? commit.files[tok.fileIndex].path : ""
    }

    private func activeCommitSHA() -> String {
        if let dive = diveStack.last {
            return dive.sha
        }
        if let cmp = activeComparison {
            switch cmp.subMode {
            case .netDiff:
                return cmp.response.headSha
            case .perCommit:
                guard let entry = cmp.currentEntry, entry.decidable else { return "" }
                return entry.commit.sha
            case .rangeDiff:
                return ""
            }
        }
        guard let fixture, state.commitIndex < fixture.commits.count else { return "" }
        return fixture.commits[state.commitIndex].sha
    }

    private func triggerLivePeekIfNeeded() {
        peekTask?.cancel()
        currentPeek = nil
        currentRefs = nil
        showingRefsInPane = false

        guard let reviewID = liveReviewID,
              let commit = activeDisplayCommit(),
              case let .token(pick) = state.pane,
              pick.primary.answerable,
              pick.primary.lineNo > 0 else {
            isLoadingPeek = false
            return
        }

        let filePath = activeFilePath(for: pick.primary, in: commit)
        let sha = activeCommitSHA()
        guard !sha.isEmpty, !filePath.isEmpty else {
            isLoadingPeek = false
            return
        }
        let lineNo = pick.primary.lineNo
        let charCol = pick.primary.sourceCharStart
        let expectedTokID = pick.primary.id

        isLoadingPeek = true
        peekTask = Task { [weak self] in
            guard let self else { return }
            do {
                let res = try await self.api.askPeek(reviewId: reviewID, sha: sha, path: filePath, line: lineNo, character: charCol)
                guard !Task.isCancelled else { return }
                if case let .token(cur) = self.state.pane, cur.primary.id == expectedTokID {
                    self.isLoadingPeek = false
                    self.currentPeek = res
                    self.refreshAllUI()
                }
            } catch {
                guard !Task.isCancelled else { return }
                self.isLoadingPeek = false
                self.currentPeek = PeekResponse(found: false, source: "LSP error: \(error.localizedDescription)", language: "", hover: nil, definition: nil, latencyMs: 0)
                self.refreshAllUI()
            }
        }
    }

    private func diveInto(path: String, line: Int) {
        guard let reviewID = liveReviewID else { return }
        let sha = activeCommitSHA()
        guard !sha.isEmpty else { return }
        let priorScroll = Double(codeCanvas.contentOffset.y)
        if diveStack.isEmpty {
            savedDiffScrollY = priorScroll
        }

        loadingOverlay.startAnimating()
        Task { [weak self] in
            guard let self else { return }
            defer { self.loadingOverlay.stopAnimating() }
            do {
                let fc = try await self.api.readFile(reviewId: reviewID, sha: sha, path: path)
                self.diveStack.append(DiveFrame(title: path, filePath: path, sha: sha, fileContent: fc, savedScrollY: priorScroll))
                self.state.pane = .closed
                self.state.screen = .code
                self.rebuildDisplayMap()
                if let map = self.displayMap, let rowIdx = map.rowIndex(forLineNo: line) {
                    let targetY = max(0, map.rowTopY(rowIdx) - self.layoutMetrics.readingLineY)
                    self.state.scrollY = targetY
                    self.codeCanvas.setContentOffset(CGPoint(x: 0, y: CGFloat(targetY)), animated: false)
                } else {
                    self.state.scrollY = 0
                    self.codeCanvas.setContentOffset(.zero, animated: false)
                }
                self.refreshAllUI()
            } catch {
                let alert = UIAlertController(title: "Cannot open file", message: error.localizedDescription, preferredStyle: .alert)
                alert.addAction(UIAlertAction(title: "OK", style: .default))
                self.present(alert, animated: true)
            }
        }
    }

    private func dispatch(_ event: ReducerEvent) {
        guard let map = displayMap else { return }
        let prevCommit = state.commitIndex
        let prevPane = state.pane
        let oldScrollY = Double(codeCanvas.contentOffset.y)
        let isPinchEvent: Bool
        if case .pinchFontSize = event {
            isPinchEvent = true
        } else {
            isPinchEvent = false
        }

        // Special handling for Back / Home / Next while inside a `Go` dive stack or Compare Mode
        if case let .tapRailKey(key, pressMs, _) = event, pressMs <= tunables.restThresholdMs {
            if key == .back && state.screen == .code && state.pane == .closed && !diveStack.isEmpty {
                let popped = diveStack.removeLast()
                rebuildDisplayMap()
                let restoreY = diveStack.isEmpty ? savedDiffScrollY : popped.savedScrollY
                state.scrollY = restoreY
                refreshAllUI(targetScrollY: restoreY)
                return
            }
            if key == .home && !diveStack.isEmpty {
                diveStack.removeAll()
                state.pane = .closed
                state.screen = .code
                rebuildDisplayMap()
                state.scrollY = savedDiffScrollY
                refreshAllUI(targetScrollY: savedDiffScrollY)
                return
            }
            if key == .next && !diveStack.isEmpty && state.screen == .code {
                state.pane = .closed
                let maxScroll = max(0, map.totalHeightPt - layoutMetrics.codeRect.height)
                let step = max(120.0, layoutMetrics.codeRect.height - map.metrics.rowHeightPt * 2.0)
                let nextY = min(maxScroll, state.scrollY + step)
                state.scrollY = nextY
                codeCanvas.setContentOffset(CGPoint(x: 0, y: CGFloat(nextY)), animated: false)
                refreshAllUI()
                return
            }
            if key == .next && diveStack.isEmpty && state.screen == .code && activeComparison != nil {
                let maxScroll = max(0, map.totalHeightPt - layoutMetrics.codeRect.height)
                if state.scrollY >= maxScroll - 2.0 {
                    if !isCurrentViewDecidable() {
                        state.pane = .closed
                        refreshAllUI()
                        return
                    }
                    if let entry = activeComparison?.currentEntry,
                       let realIdx = branchCommitIndex(forSHA: entry.commit.sha) {
                        state.commitIndex = realIdx
                    }
                }
            }
        }

        let effect = GestureReducer.reduce(
            state: &state,
            event: event,
            map: map,
            layout: layoutMetrics,
            tunables: tunables
        )
        if activeComparison == nil && state.commitIndex != prevCommit {
            diveStack.removeAll()
            rebuildDisplayMap()
            codeCanvas.setContentOffset(.zero, animated: false)
        }
        if state.pane != prevPane {
            triggerLivePeekIfNeeded()
        }

        switch effect {
        case .none:
            break
        case let .scrollToY(y):
            codeCanvas.setContentOffset(CGPoint(x: 0, y: CGFloat(y)), animated: false)
        case let .fontSizeChanged(newSize):
            let anchor = map.readingLineAnchor(scrollY: oldScrollY, readingLineY: layoutMetrics.readingLineY)
            rebuildDisplayMap()
            let restoredY: Double?
            if let newMap = displayMap, let anchor {
                let y = newMap.scrollY(
                    forAnchor: anchor,
                    readingLineY: layoutMetrics.readingLineY,
                    viewportHeight: layoutMetrics.codeRect.height
                )
                state.scrollY = y
                restoredY = y
            } else {
                restoredY = nil
            }
            if isPinchEvent && preferences.autoSaveFontSize {
                saveDefaultFontSizePreference(newSize)
            }
            refreshAllUI(targetScrollY: restoredY)
            return
        case let .fileCollapseChanged(anchorFileIndex, _):
            rebuildDisplayMap()
            let restoredY: Double
            if let newMap = displayMap {
                restoredY = DisplayMap.scrollYAfterCollapseChange(
                    oldMap: map,
                    newMap: newMap,
                    oldScrollY: oldScrollY,
                    viewportHeight: layoutMetrics.codeRect.height,
                    anchorFileIndex: anchorFileIndex
                )
            } else {
                restoredY = oldScrollY
            }
            state.scrollY = restoredY
            refreshAllUI(targetScrollY: restoredY)
            return
        case let .decisionRecorded(idx, dec):
            persistDecision(commitIndex: idx, decision: dec.rawValue)
            if var cmp = activeComparison, case .perCommit = cmp.subMode, !state.allCommitsApproved {
                if cmp.entryIndex + 1 < cmp.visibleEntries.count {
                    cmp.entryIndex += 1
                    activeComparison = cmp
                    diveStack.removeAll()
                    state.scrollY = 0
                    state.pane = .closed
                    state.screen = .code
                    rebuildDisplayMap()
                    codeCanvas.setContentOffset(.zero, animated: false)
                } else {
                    state.scrollY = 0
                    state.pane = .closed
                    state.screen = .code
                    codeCanvas.setContentOffset(.zero, animated: false)
                }
            }
        case let .decisionUndone(idx):
            persistDecision(commitIndex: idx, decision: "undo")
            if var cmp = activeComparison,
               case .perCommit = cmp.subMode,
               let fixture,
               idx >= 0 && idx < fixture.commits.count {
                let undoneSHA = fixture.commits[idx].sha
                if let entryIdx = cmp.visibleEntries.firstIndex(where: { $0.commit.sha == undoneSHA }) {
                    cmp.entryIndex = entryIdx
                    activeComparison = cmp
                    diveStack.removeAll()
                    state.scrollY = 0
                    state.pane = .closed
                    state.screen = .code
                    rebuildDisplayMap()
                    codeCanvas.setContentOffset(.zero, animated: false)
                }
            }
        case .pushConfirmed:
            executePush()
        case .openMap:
            openCommitPicker()
        }
        refreshAllUI()
    }

    private func persistDecision(commitIndex: Int, decision: String) {
        guard let reviewID = liveReviewID, let fixture, commitIndex < fixture.commits.count else { return }
        let sha = fixture.commits[commitIndex].sha
        let opId = UUID().uuidString
        Task {
            try? await api.decide(reviewId: reviewID, opId: opId, sha: sha, decision: decision)
        }
    }

    private func executePush() {
        guard let reviewID = liveReviewID, let head = liveDetail?.headSha else {
            let alert = UIAlertController(title: "Push Confirmed (Offline Fixture)", message: "Two-tap safety check passed (>=600 ms, >=200 pt).", preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "OK", style: .default))
            present(alert, animated: true)
            return
        }
        pushStatusLabel.text = "Pushing \(head.prefix(12))..."
        Task { [weak self] in
            guard let self else { return }
            do {
                let out = try await self.api.push(reviewId: reviewID, expectedHeadSha: head)
                let alert = UIAlertController(title: "Branch Pushed", message: out.isEmpty ? "git push --force-with-lease succeeded." : out, preferredStyle: .alert)
                alert.addAction(UIAlertAction(title: "Done", style: .default))
                self.present(alert, animated: true)
            } catch {
                let alert = UIAlertController(title: "Push Refused", message: error.localizedDescription, preferredStyle: .alert)
                alert.addAction(UIAlertAction(title: "OK", style: .default))
                self.present(alert, animated: true)
            }
        }
    }

    // MARK: - CodeCanvasDelegate
    func codeCanvas(_ canvas: CodeCanvasView, didTapCodeAt contentPoint: Point2D, pressDurationMs: Int) {
        dispatch(.tapCode(point: contentPoint, pressDurationMs: pressDurationMs))
    }

    func codeCanvas(_ canvas: CodeCanvasView, didTapGutterRow rowIndex: Int, lineNo: Int, pressDurationMs: Int) {
        dispatch(.tapGutter(rowIndex: rowIndex, lineNo: lineNo, pressDurationMs: pressDurationMs))
    }

    func codeCanvas(_ canvas: CodeCanvasView, didTapFileHeader fileIndex: Int, pressDurationMs: Int) {
        dispatch(.tapFileHeader(fileIndex: fileIndex, pressDurationMs: pressDurationMs))
    }

    func codeCanvas(_ canvas: CodeCanvasView, didStartLoupeAt contentPoint: Point2D) {
        dispatch(.stillPressLoupe(point: contentPoint))
        codeCanvas.updateLoupe(token: state.loupeToken, atContentPoint: contentPoint)
    }

    func codeCanvas(_ canvas: CodeCanvasView, didMoveLoupeTo contentPoint: Point2D) {
        dispatch(.loupeMove(point: contentPoint))
        codeCanvas.updateLoupe(token: state.loupeToken, atContentPoint: contentPoint)
    }

    func codeCanvas(_ canvas: CodeCanvasView, didEndLoupeAt contentPoint: Point2D) {
        dispatch(.loupeEnd(point: contentPoint))
        codeCanvas.updateLoupe(token: nil, atContentPoint: nil)
    }

    func codeCanvasDidCancelLoupe(_ canvas: CodeCanvasView) {
        dispatch(.loupeCancel)
        codeCanvas.updateLoupe(token: nil, atContentPoint: nil)
    }

    func codeCanvas(_ canvas: CodeCanvasView, didPinchStep deltaSteps: Int) {
        dispatch(.pinchFontSize(deltaSteps: deltaSteps))
    }

    func codeCanvas(_ canvas: CodeCanvasView, didScrollTo offsetY: Double) {
        state.scrollY = max(0, offsetY)
        codeCanvas.updateReadingLine(y: CGFloat(layoutMetrics.readingLineY))
    }

    // MARK: - Actions
    private func nowMs() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000.0) }
    private func consumeRailPressMs(for sender: UIButton) -> Int {
        guard let downAt = railKeyDownAt.removeValue(forKey: ObjectIdentifier(sender)) else {
            return 0
        }
        return max(0, Int((CACurrentMediaTime() - downAt) * 1000.0))
    }

    @objc private func tapInbox() { onDismissToInbox?() }
    @objc private func railKeyTouchDown(_ sender: UIButton) { railKeyDownAt[ObjectIdentifier(sender)] = CACurrentMediaTime() }
    @objc private func railKeyTouchCancel(_ sender: UIButton) { railKeyDownAt.removeValue(forKey: ObjectIdentifier(sender)) }
    @objc private func tapMap(_ sender: UIButton) { dispatch(.tapRailKey(.map, pressDurationMs: consumeRailPressMs(for: sender), nowMs: nowMs())) }
    @objc private func tapHome(_ sender: UIButton) { dispatch(.tapRailKey(.home, pressDurationMs: consumeRailPressMs(for: sender), nowMs: nowMs())) }
    @objc private func tapPrev(_ sender: UIButton) { dispatch(.tapRailKey(.prev, pressDurationMs: consumeRailPressMs(for: sender), nowMs: nowMs())) }
    @objc private func tapBack(_ sender: UIButton) { dispatch(.tapRailKey(.back, pressDurationMs: consumeRailPressMs(for: sender), nowMs: nowMs())) }
    @objc private func tapNext(_ sender: UIButton) { dispatch(.tapRailKey(.next, pressDurationMs: consumeRailPressMs(for: sender), nowMs: nowMs())) }
    @objc private func tapReturnToCode() { dispatch(.tapReturnToCode) }
    @objc private func tapOrChip() { dispatch(.tapOrChip) }
    @objc private func tapUndo() { dispatch(.tapUndoDecision) }
    @objc private func tapDecisionYes() { dispatch(.tapDecisionButton(decision: .yes, nowMs: nowMs())) }
    @objc private func tapDecisionNo() { dispatch(.tapDecisionButton(decision: .no, nowMs: nowMs())) }

    @objc private func tapGoDive() {
        if showingRefsInPane {
            tapGoCurrentRef()
            return
        }
        guard let def = currentPeek?.definition, def.inRepo else { return }
        diveInto(path: def.path, line: def.line)
    }

    @objc private func tapRefs() {
        guard let reviewID = liveReviewID,
              let commit = activeDisplayCommit(),
              case let .token(pick) = state.pane else { return }
        let filePath = activeFilePath(for: pick.primary, in: commit)
        let sha = activeCommitSHA()
        guard !sha.isEmpty, !filePath.isEmpty else { return }
        let changedFiles = commit.files.map(\.path)

        isLoadingPeek = true
        refreshAllUI()
        Task { [weak self] in
            guard let self else { return }
            do {
                let res = try await self.api.askReferences(
                    reviewId: reviewID, sha: sha, path: filePath,
                    line: pick.primary.lineNo, character: pick.primary.sourceCharStart,
                    changedFiles: changedFiles
                )
                self.isLoadingPeek = false
                self.currentRefs = res
                self.currentRefIndex = 0
                self.showingRefsInPane = true
                self.refreshAllUI()
            } catch {
                self.isLoadingPeek = false
                self.refreshAllUI()
            }
        }
    }

    @objc private func tapPrevRef() {
        guard let count = currentRefs?.sites?.count, count > 0 else { return }
        currentRefIndex = (currentRefIndex - 1 + count) % count
        refreshAllUI()
    }

    @objc private func tapNextRef() {
        guard let count = currentRefs?.sites?.count, count > 0 else { return }
        currentRefIndex = (currentRefIndex + 1) % count
        refreshAllUI()
    }

    @objc private func tapGoCurrentRef() {
        guard let sites = currentRefs?.sites, !sites.isEmpty else { return }
        let site = sites[max(0, min(sites.count - 1, currentRefIndex))]
        diveInto(path: site.path, line: site.line)
    }

    @objc private func tapShowDefInPane() {
        showingRefsInPane = false
        refreshAllUI()
    }

    @objc private func tapToggleCurrentLineFileCollapse() {
        guard diveStack.isEmpty,
              case let .line(rowIndex, _) = state.pane,
              let map = displayMap,
              let fi = map.fileIndex(forRowIndex: rowIndex) else { return }
        dispatch(.tapFileHeader(fileIndex: fi, pressDurationMs: 0))
    }

    @objc private func tapOpenWholeFile() {
        guard let commit = activeDisplayCommit(), let map = displayMap, !commit.files.isEmpty else { return }
        // Pick file currently at the reading line
        let probeY = Double(codeCanvas.contentOffset.y) + layoutMetrics.readingLineY
        if let rowIdx = map.rowIndex(atY: probeY) {
            let row = map.rows[rowIdx]
            let targetFileIdx: Int
            let targetLine: Int
            switch row.kind {
            case let .fileHeader(fi): targetFileIdx = fi; targetLine = 1
            case let .hunkHeader(fi, _): targetFileIdx = fi; targetLine = 1
            case let .code(fi, _, _, _): targetFileIdx = fi; targetLine = row.newNo ?? row.oldNo ?? 1
            default: targetFileIdx = 0; targetLine = 1
            }
            if targetFileIdx < commit.files.count {
                diveInto(path: commit.files[targetFileIdx].path, line: targetLine)
            }
        }
    }

    @objc private func tapPushStart() {
        let p = Point2D(x: Double(pushStartButton.center.x), y: Double(pushStartButton.center.y))
        dispatch(.tapPushStart(point: p, nowMs: nowMs()))
    }

    @objc private func tapPushConfirm() {
        let p = Point2D(x: Double(pushConfirmButton.center.x), y: Double(pushConfirmButton.center.y))
        dispatch(.tapPushConfirm(point: p, nowMs: nowMs()))
    }

    @objc private func tapPrevCommit() {
        if var cmp = activeComparison, case .perCommit = cmp.subMode {
            if cmp.entryIndex > 0 {
                cmp.entryIndex -= 1
                activeComparison = cmp
                diveStack.removeAll()
                state.scrollY = 0
                state.pane = .closed
                state.screen = .code
                rebuildDisplayMap()
                codeCanvas.setContentOffset(.zero, animated: false)
                refreshAllUI()
            }
            return
        }
        if state.commitIndex > 0 { dispatch(.selectCommit(index: state.commitIndex - 1)) }
    }

    @objc private func tapNextCommit() {
        if var cmp = activeComparison, case .perCommit = cmp.subMode {
            if cmp.entryIndex + 1 < cmp.visibleEntries.count {
                cmp.entryIndex += 1
                activeComparison = cmp
                diveStack.removeAll()
                state.scrollY = 0
                state.pane = .closed
                state.screen = .code
                rebuildDisplayMap()
                codeCanvas.setContentOffset(.zero, animated: false)
                refreshAllUI()
            }
            return
        }
        if state.commitIndex + 1 < state.commitCount { dispatch(.selectCommit(index: state.commitIndex + 1)) }
    }

    // MARK: - Compare Against Existing Commit

    @objc private func tapOpenComparePicker() {
        guard let reviewID = liveReviewID else {
            let alert = UIAlertController(
                title: "Live Repo Required",
                message: "Open a live branch from Inbox connected to revued to diff against an existing commit, remote branch, or reflog tip.",
                preferredStyle: .alert
            )
            alert.addAction(UIAlertAction(title: "OK", style: .default))
            present(alert, animated: true)
            return
        }
        let picker = ComparePickerView(
            reviewId: reviewID,
            repoName: liveDetail?.repoName ?? fixture?.repoName ?? "repo",
            branch: liveDetail?.branch ?? "HEAD",
            api: api,
            currentAgainstRef: activeComparison?.response.againstRef,
            currentRelation: activeComparison?.response.relation,
            currentDirectOnly: activeComparison?.directOnly ?? false,
            onSelectTarget: { [weak self] againstRef, directOnly in
                guard let self else { return }
                self.compareTask?.cancel()
                self.compareTask = Task { [weak self] in
                    await self?.activateComparison(against: againstRef, directOnly: directOnly, silentFallback: false)
                }
            },
            onClearComparison: { [weak self] in
                self?.exitCompareMode()
            }
        )
        let host = UIHostingController(rootView: picker)
        host.modalPresentationStyle = .formSheet
        present(host, animated: true)
    }

    private func formatCompareTargetLabel(_ response: ReviewCompareResponse) -> String {
        let ref = response.againstRef.trimmingCharacters(in: .whitespacesAndNewlines)
        if ref.isEmpty || response.againstSha.hasPrefix(ref) {
            return response.againstShortSha
        }
        return "\(ref) (\(response.againstShortSha))"
    }

    private func activateComparison(against ref: String, directOnly: Bool, silentFallback: Bool) async {
        guard let reviewID = liveReviewID else { return }
        compareRequestToken += 1
        let myToken = compareRequestToken
        loadingOverlay.startAnimating()
        defer {
            if compareRequestToken == myToken {
                loadingOverlay.stopAnimating()
            }
        }
        do {
            let resp = try await api.compareReview(reviewId: reviewID, against: ref, direct: directOnly)
            guard !Task.isCancelled, compareRequestToken == myToken else { return }

            // If HEAD moved since the review was opened (e.g. after amending/rebasing), refresh branch detail
            // so per-commit interdiff decisions and Push readiness bind to the live branch commits.
            if resp.headSha != liveDetail?.headSha, let refreshed = try? await api.loadReview(id: reviewID) {
                guard !Task.isCancelled, compareRequestToken == myToken else { return }
                liveDetail = refreshed
                fixture = refreshed.asFixture
                let keepFontSize = state.fontSizePt
                let keepCollapsed = state.collapsedFilesByScope
                var refreshedState = ReviewState(commitCount: max(1, refreshed.commits.count), tunables: tunables)
                refreshedState.fontSizePt = keepFontSize
                refreshedState.collapsedFilesByScope = keepCollapsed
                for (i, c) in refreshed.commits.enumerated() {
                    if let d = CommitDecision(rawValue: c.decision) {
                        refreshedState.decisions[i] = d
                    }
                }
                if let firstPending = refreshed.commits.firstIndex(where: { $0.decision == "undecided" }) {
                    refreshedState.commitIndex = firstPending
                }
                state = refreshedState
            }

            // Sync any server-side decisions onto branch state
            for entry in resp.entries where entry.decidable {
                if let decStr = entry.decision,
                   let dec = CommitDecision(rawValue: decStr),
                   let idx = branchCommitIndex(forSHA: entry.commit.sha) {
                    state.decisions[idx] = dec
                }
            }
            let initialSubMode: CompareSubMode
            if resp.netDiff.files.isEmpty && resp.summary.messageOnly > 0 {
                initialSubMode = .perCommit(showUnchanged: false)
            } else {
                initialSubMode = .netDiff
            }
            activeComparison = ActiveComparison(
                response: resp,
                subMode: initialSubMode,
                entryIndex: 0,
                directOnly: directOnly
            )
            diveStack.removeAll()
            state.pane = .closed
            state.screen = .code
            state.scrollY = 0
            rebuildDisplayMap()
            codeCanvas.setContentOffset(.zero, animated: false)
            refreshAllUI()
        } catch {
            guard !Task.isCancelled else { return }
            if !silentFallback {
                let alert = UIAlertController(
                    title: "Compare Failed",
                    message: error.localizedDescription,
                    preferredStyle: .alert
                )
                alert.addAction(UIAlertAction(title: "OK", style: .default))
                present(alert, animated: true)
            }
        }
    }

    private func setCompareSubMode(_ mode: CompareSubMode, entryIndex: Int = 0) {
        guard var cmp = activeComparison else { return }
        cmp.subMode = mode
        let count = cmp.visibleEntries.count
        cmp.entryIndex = count > 0 ? max(0, min(count - 1, entryIndex)) : 0
        activeComparison = cmp
        diveStack.removeAll()
        state.pane = .closed
        state.screen = .code
        state.scrollY = 0
        rebuildDisplayMap()
        codeCanvas.setContentOffset(.zero, animated: false)
        refreshAllUI()
    }

    private func exitCompareMode() {
        compareTask?.cancel()
        activeComparison = nil
        diveStack.removeAll()
        state.pane = .closed
        state.screen = .code
        state.scrollY = 0
        rebuildDisplayMap()
        codeCanvas.setContentOffset(.zero, animated: false)
        refreshAllUI()
    }

    @objc private func tapCompareNetDiff() {
        setCompareSubMode(.netDiff)
    }

    @objc private func tapComparePerCommit() {
        guard let cmp = activeComparison else { return }
        let keepShowUnchanged: Bool
        if case let .perCommit(show) = cmp.subMode {
            keepShowUnchanged = show
        } else {
            keepShowUnchanged = false
        }
        setCompareSubMode(.perCommit(showUnchanged: keepShowUnchanged), entryIndex: 0)
    }

    @objc private func tapCompareRangeDiff() {
        setCompareSubMode(.rangeDiff)
    }

    @objc private func tapExitCompare() {
        exitCompareMode()
    }

    @objc private func tapFlipRail() {
        tunables.railSide = (tunables.railSide == .left) ? .right : .left
        view.setNeedsLayout()
    }

    @objc private func tapToggleTheme() {
        tunables.theme = (tunables.theme == "molokai") ? "light" : "molokai"
        applyThemeToChrome()
        refreshAllUI()
    }

    @objc private func tapCopy() {
        let text: String?
        switch state.pane {
        case let .token(pick): text = pick.primary.text
        case let .line(rowIdx, _): text = displayMap?.rows[rowIdx].text
        case .closed: text = nil
        }
        if let text {
            UIPasteboard.general.setItems([[UIPasteboard.typeAutomatic: text]], options: [.localOnly: true])
        }
    }

    private func applyThemeToChrome() {
        let pal = ThemePalette.forName(tunables.theme)
        view.backgroundColor = pal.background
        topBar.backgroundColor = pal.chromeBackground
        scopeLabel.textColor = pal.textPrimary
        railView.backgroundColor = pal.chromeBackground
        stripView.backgroundColor = pal.chromeBackground
        peekPane.backgroundColor = pal.paneBackground
        peekPane.layer.borderColor = pal.pickHighlightStroke.cgColor
        peekSourceLabel.textColor = pal.typeColor
        if state.pane == .closed {
            peekBodyText.textColor = pal.textPrimary
        }
        decisionCard.backgroundColor = pal.background
        decisionTitleLabel.textColor = pal.textPrimary
        decisionStatsLabel.textColor = pal.textMuted
        backToCodeButton.tintColor = pal.typeColor
        pushCard.backgroundColor = pal.background
        pushTitleLabel.textColor = pal.textPrimary
        for btn in [mapButton, homeButton, prevButton, backButton] {
            btn.backgroundColor = pal.railButtonBackground
            btn.setTitleColor(pal.textPrimary, for: .normal)
        }
        nextButton.setTitleColor(pal.textPrimary, for: .normal)
        updateTextSizeButtonAppearance()
    }

    private func updateTextSizeButtonAppearance() {
        let pal = ThemePalette.forName(tunables.theme)
        let effectiveDefault = preferences.effectiveFontSize(for: serverTunables)
        let isUnsaved = (state.fontSizePt != effectiveDefault)
        textSizeButton.setTitle(isUnsaved ? "\(state.fontSizePt)pt*" : "\(state.fontSizePt)pt", for: .normal)
        textSizeButton.tintColor = isUnsaved ? pal.typeColor : pal.textMuted
    }

    private func saveDefaultFontSizePreference(_ savedPt: Int?) {
        preferences.defaultFontSizePt = savedPt.map {
            ReaderPreferences.clampFontSize($0, min: tunables.minFontSizePt, max: tunables.maxFontSizePt)
        }
        ReaderPreferencesStore.save(preferences)
        var updated = tunables
        updated.fontSizePt = serverTunables.fontSizePt
        tunables = preferences.applying(to: updated)
    }

    @objc private func openTextSizePopover() {
        let popoverView = TextSizePopoverView(
            currentFontSizePt: state.fontSizePt,
            savedDefaultFontSizePt: preferences.defaultFontSizePt,
            autoSaveFontSize: preferences.autoSaveFontSize,
            columnsEstimate: displayMap?.metrics.columns ?? currentMetrics().columns,
            minFontSizePt: tunables.minFontSizePt,
            maxFontSizePt: tunables.maxFontSizePt,
            serverDefaultFontSizePt: serverTunables.fontSizePt,
            onPreviewFontSize: { [weak self] targetPt in
                guard let self else { return 0 }
                self.dispatch(.setFontSize(pt: targetPt))
                return self.displayMap?.metrics.columns ?? self.currentMetrics().columns
            },
            onSaveDefaultFontSize: { [weak self] savedPt in
                guard let self else { return }
                self.saveDefaultFontSizePreference(savedPt)
                self.refreshAllUI()
            },
            onSetAutoSave: { [weak self] enabled in
                guard let self else { return }
                self.preferences.autoSaveFontSize = enabled
                ReaderPreferencesStore.save(self.preferences)
                self.refreshAllUI()
            }
        )
        let host = UIHostingController(rootView: popoverView)
        host.overrideUserInterfaceStyle = (tunables.theme.lowercased() == "light") ? .light : .dark
        host.modalPresentationStyle = .popover
        host.preferredContentSize = CGSize(width: 330, height: 390)
        if let pop = host.popoverPresentationController {
            pop.sourceView = textSizeButton
            pop.sourceRect = textSizeButton.bounds
            pop.permittedArrowDirections = .up
        }
        present(host, animated: true)
    }

    private func appendFileCollapseActions(to sheet: UIAlertController) {
        guard diveStack.isEmpty,
              state.screen == .code,
              let map = displayMap,
              !map.collapsibleFileIndices.isEmpty else { return }
        let total = map.collapsibleFileIndices.count
        let collapsedCount = map.collapsedFiles.intersection(map.collapsibleFileIndices).count
        if collapsedCount < total {
            let title = (total == 1) ? "Collapse File Diff" : "Collapse All Files (\(total))"
            sheet.addAction(UIAlertAction(title: title, style: .default) { [weak self] _ in
                self?.dispatch(.setAllFilesCollapsed(collapsed: true))
            })
        }
        if collapsedCount > 0 {
            let title = (total == 1) ? "Expand File Diff" : "Expand All Files (\(collapsedCount) collapsed)"
            sheet.addAction(UIAlertAction(title: title, style: .default) { [weak self] _ in
                self?.dispatch(.setAllFilesCollapsed(collapsed: false))
            })
        }
    }

    private func openCommitPicker() {
        guard let fixture else { return }
        if let cmp = activeComparison {
            let r = cmp.response
            let sheet = UIAlertController(
                title: "Compare vs \(formatCompareTargetLabel(r))",
                message: "\(r.relation) • +\(r.summary.netAdded) -\(r.summary.netDeleted) (\(r.summary.netFiles) files)",
                preferredStyle: .actionSheet
            )
            if onDismissToInbox != nil {
                sheet.addAction(UIAlertAction(title: "← Back to Inbox", style: .default) { [weak self] _ in
                    self?.onDismissToInbox?()
                })
            }
            appendFileCollapseActions(to: sheet)
            sheet.addAction(UIAlertAction(title: "Net Diff (+\(r.summary.netAdded) -\(r.summary.netDeleted))", style: .default) { [weak self] _ in
                self?.setCompareSubMode(.netDiff)
            })
            if let rd = r.rangeDiffText, !rd.isEmpty {
                sheet.addAction(UIAlertAction(title: "git range-diff", style: .default) { [weak self] _ in
                    self?.setCompareSubMode(.rangeDiff)
                })
            }
            let showingAll: Bool
            if case let .perCommit(show) = cmp.subMode {
                showingAll = show
            } else {
                showingAll = false
            }
            if r.summary.unchanged > 0 {
                let toggleLabel = showingAll
                    ? "Hide Unchanged Commits (\(r.summary.unchanged))"
                    : "Show All Commits (+\(r.summary.unchanged) unchanged)"
                sheet.addAction(UIAlertAction(title: toggleLabel, style: .default) { [weak self] _ in
                    self?.setCompareSubMode(.perCommit(showUnchanged: !showingAll), entryIndex: 0)
                })
            }
            let entriesToList = showingAll ? r.entries : {
                let changed = r.entries.filter { $0.status != "unchanged" }
                return changed.isEmpty ? r.entries : changed
            }()
            for (idx, entry) in entriesToList.enumerated() {
                var decTag = ""
                if let realIdx = branchCommitIndex(forSHA: entry.commit.sha) {
                    let dec = state.decisions[realIdx] ?? .undecided
                    if dec != .undecided {
                        decTag = " [\(dec.rawValue)]"
                    }
                }
                let label = "\(idx + 1). [\(entry.status)]\(decTag) \(entry.commit.shortSha) \(entry.commit.subject)"
                sheet.addAction(UIAlertAction(title: label, style: .default) { [weak self] _ in
                    self?.setCompareSubMode(.perCommit(showUnchanged: showingAll), entryIndex: idx)
                })
            }
            sheet.addAction(UIAlertAction(title: "Change Target Commit...", style: .default) { [weak self] _ in
                self?.tapOpenComparePicker()
            })
            sheet.addAction(UIAlertAction(title: "Exit Compare → Full Branch", style: .destructive) { [weak self] _ in
                self?.exitCompareMode()
            })
            sheet.addAction(UIAlertAction(title: "Cancel", style: .cancel))
            if let pop = sheet.popoverPresentationController {
                pop.sourceView = mapButton
                pop.sourceRect = mapButton.bounds
            }
            present(sheet, animated: true)
            return
        }

        let sheet = UIAlertController(title: "Commits (\(fixture.repoName))", message: nil, preferredStyle: .actionSheet)
        if onDismissToInbox != nil {
            sheet.addAction(UIAlertAction(title: "← Back to Inbox", style: .default) { [weak self] _ in
                self?.onDismissToInbox?()
            })
        }
        if liveReviewID != nil {
            sheet.addAction(UIAlertAction(title: "Diff Against Existing Commit...", style: .default) { [weak self] _ in
                self?.tapOpenComparePicker()
            })
        }
        appendFileCollapseActions(to: sheet)
        for (idx, c) in fixture.commits.enumerated() {
            let mark = (state.decisions[idx] ?? .undecided).rawValue
            sheet.addAction(UIAlertAction(title: "\(idx + 1). [\(mark)] \(c.shortSha) \(c.subject)", style: .default) { [weak self] _ in
                self?.dispatch(.selectCommit(index: idx))
            })
        }
        sheet.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        if let pop = sheet.popoverPresentationController {
            pop.sourceView = mapButton
            pop.sourceRect = mapButton.bounds
        }
        present(sheet, animated: true)
    }

    @objc private func openStage1Lab() {
        let diag = Stage1DiagnosticsView(
            fixture: fixture,
            tunables: tunables,
            activeFontSizePt: state.fontSizePt,
            savedDefaultFontSizePt: preferences.defaultFontSizePt,
            sceneBounds: view.bounds,
            safeAreaInsets: view.safeAreaInsets,
            displayScale: traitCollection.displayScale,
            edgeAuditEnabled: edgeAuditEnabled,
            edgeTouchLog: edgeTouchLog,
            onApplyTunables: { [weak self] updated in
                guard let self else { return }
                self.serverTunables = updated
                let effective = self.preferences.applying(to: updated)
                self.tunables = effective
                self.state.fontSizePt = effective.fontSizePt
                self.applyThemeToChrome()
                self.view.setNeedsLayout()
                self.rebuildDisplayMap()
                self.refreshAllUI()
            },
            onToggleEdgeAudit: { [weak self] enabled in
                guard let self else { return }
                self.edgeAuditEnabled = enabled
                self.edgeAuditBanner.isHidden = !enabled
                self.edgeAuditBanner.text = "A17 Edge Audit ON — swipe/tap every edge; touches logged: \(self.edgeTouchLog.count)"
            }
        )
        let host = UIHostingController(rootView: diag)
        host.modalPresentationStyle = .formSheet
        present(host, animated: true)
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        if edgeAuditEnabled, let pt = touches.first?.location(in: view) {
            let edge: String
            if pt.x < 24 { edge = "LEFT" }
            else if pt.x > view.bounds.width - 24 { edge = "RIGHT" }
            else if pt.y < 36 { edge = "TOP" }
            else if pt.y > view.bounds.height - 36 { edge = "BOTTOM" }
            else { edge = "INNER" }
            let entry = String(format: "%@ (%.0f, %.0f)", edge, pt.x, pt.y)
            edgeTouchLog.append(entry)
            edgeAuditBanner.text = "A17 Edge Audit: \(entry) [total \(edgeTouchLog.count)]"
        }
        super.touchesBegan(touches, with: event)
    }
}
