import RevueCore
import SwiftUI
import UIKit

/// Root Stage 1 iPadOS view controller implementing:
/// - Left-hand thumb rail default (mirrorable via tunables)
/// - Native Core Text CodeCanvasView
/// - On-demand Peek Pane (never covers picked line or its 2 neighbors)
/// - Bottom Verb Strip (prime slots nearest left rail)
/// - Dedicated code-free Yes/No tap Decision Card + Two-Tap Push Card
/// - Deferred system edge gestures + auto-hidden home indicator (Experiment A17)
@MainActor
final class ReviewShellViewController: UIViewController, CodeCanvasDelegate {
    private var fixture: ReviewFixture?
    private var tunables: Tunables = .default
    private var state: ReviewState = ReviewState(commitCount: 1)
    private var displayMap: DisplayMap?
    private var layoutMetrics: LayoutMetrics = LayoutMetrics.compute(sceneWidth: 756, sceneHeight: 1158, tunables: .default)

    // Chrome containers
    private let topBar = UIView()
    private let scopeLabel = UILabel()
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
    private let peekHeadLabel = UILabel()
    private let peekSourceLabel = UILabel()
    private let peekBodyLabel = UILabel()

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

    // A17 Edge Gesture Audit overlay
    private var edgeAuditEnabled = false
    private let edgeAuditBanner = UILabel()
    private var edgeTouchLog: [String] = []

    // Press duration tracking for rail keys (rest rule)
    private var railKeyDownAt: CFTimeInterval = 0

    // MARK: - iPadOS 27 System Edge Gesture Deferral (A17)
    override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge { .all }
    override var prefersHomeIndicatorAutoHidden: Bool { true }

    override func viewDidLoad() {
        super.viewDidLoad()
        loadBundledFixture()
        buildUI()
        rebuildDisplayMap()
        refreshAllUI()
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
            rebuildDisplayMap()
        }
        refreshAllUI()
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
        // Fallback minimal commit if resource is absent
        let fallbackLine = DiffLine(kind: "add", oldNo: nil, newNo: 1, text: "func HelloRevue() { /* missing bundled fixture */ }", spans: nil)
        let fallbackCommit = Commit(
            sha: "0000000", shortSha: "0000000",
            subject: "Fallback fixture (bundle btcd-12-commits.json)",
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

        // Top bar (status + scope row)
        topBar.backgroundColor = pal.chromeBackground
        scopeLabel.font = UIFont.monospacedSystemFont(ofSize: 13, weight: .medium)
        scopeLabel.textColor = pal.textPrimary
        scopeLabel.lineBreakMode = .byTruncatingMiddle
        scopeLabel.accessibilityIdentifier = "revue.scopeLabel"
        topBar.addSubview(scopeLabel)

        diagButton.setTitle("Stage 1 Lab", for: .normal)
        diagButton.titleLabel?.font = UIFont.systemFont(ofSize: 13, weight: .semibold)
        diagButton.tintColor = pal.typeColor
        diagButton.accessibilityIdentifier = "revue.stage1LabButton"
        diagButton.addTarget(self, action: #selector(openStage1Lab), for: .touchUpInside)
        topBar.addSubview(diagButton)
        view.addSubview(topBar)

        // Code canvas (gutter + Core Text code)
        codeCanvas.canvasDelegate = self
        view.addSubview(codeCanvas)

        // Left-hand thumb rail (default)
        railView.backgroundColor = pal.chromeBackground
        railView.accessibilityIdentifier = "revue.rail"
        view.addSubview(railView)

        configureRailButton(mapButton, title: "Map", id: "revue.rail.map", action: #selector(tapMap))
        configureRailButton(homeButton, title: "Home", id: "revue.rail.home", action: #selector(tapHome))
        configureRailButton(prevButton, title: "Prev", id: "revue.rail.prev", action: #selector(tapPrev))
        configureRailButton(backButton, title: "Back", id: "revue.rail.back", action: #selector(tapBack))
        configureRailButton(nextButton, title: "Next", id: "revue.rail.next", action: #selector(tapNext))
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

        // On-demand peek pane
        peekPane.backgroundColor = pal.paneBackground
        peekPane.layer.cornerRadius = 10
        peekPane.layer.borderWidth = 1.5
        peekPane.layer.borderColor = pal.pickHighlightStroke.cgColor
        peekPane.isHidden = true
        peekPane.accessibilityIdentifier = "revue.peekPane"

        peekHeadLabel.font = UIFont.monospacedSystemFont(ofSize: 17, weight: .bold)
        peekHeadLabel.textColor = pal.textPrimary
        peekHeadLabel.accessibilityIdentifier = "revue.peekHead"
        peekPane.addSubview(peekHeadLabel)

        peekSourceLabel.font = UIFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        peekSourceLabel.textColor = pal.typeColor
        peekPane.addSubview(peekSourceLabel)

        peekBodyLabel.font = UIFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        peekBodyLabel.textColor = pal.textMuted
        peekBodyLabel.numberOfLines = 6
        peekPane.addSubview(peekBodyLabel)
        view.addSubview(peekPane)

        // Dedicated code-free Decision Card (two well-separated Yes / No tap buttons)
        buildDecisionCard(palette: pal)
        view.addSubview(decisionCard)

        // Two-Tap Push Card
        buildPushCard(palette: pal)
        view.addSubview(pushCard)

        // A17 Edge audit banner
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
        btn.addTarget(self, action: #selector(railKeyTouchDown), for: .touchDown)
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
        backToCodeButton.addTarget(self, action: #selector(tapBack), for: .touchUpInside)
        decisionCard.addSubview(backToCodeButton)
    }

    private func buildPushCard(palette pal: ThemePalette) {
        pushCard.backgroundColor = pal.background
        pushCard.isHidden = true
        pushCard.accessibilityIdentifier = "revue.pushCard"

        pushTitleLabel.font = UIFont.monospacedSystemFont(ofSize: 18, weight: .bold)
        pushTitleLabel.textColor = pal.textPrimary
        pushTitleLabel.numberOfLines = 4
        pushCard.addSubview(pushTitleLabel)

        pushStartButton.setTitle("1. Push (github.com)", for: .normal)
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
    }

    private func applyLayoutFrames() {
        let m = layoutMetrics
        let topChromeH = CGFloat(m.statusHeight + m.scopeHeight)

        // Rail on left (or right if mirrored)
        railView.frame = CGRect(x: m.railRect.x, y: m.railRect.y, width: m.railRect.width, height: m.railRect.height)

        // Top bar beside rail
        let mainX = (tunables.railSide == .left) ? CGFloat(m.railRect.maxX) : 0
        let mainW = CGFloat(m.sceneWidth - m.railRect.width - tunables.edgeInsetPt)
        topBar.frame = CGRect(x: mainX, y: 0, width: mainW, height: topChromeH)
        let diagW: CGFloat = 104
        scopeLabel.frame = CGRect(x: 10, y: CGFloat(m.statusHeight), width: max(80, mainW - diagW - 18), height: CGFloat(m.scopeHeight))
        diagButton.frame = CGRect(x: mainW - diagW - 6, y: CGFloat(m.statusHeight), width: diagW, height: CGFloat(m.scopeHeight))

        // Code canvas spans gutter + code columns
        codeCanvas.frame = CGRect(
            x: CGFloat(m.gutterRect.x),
            y: CGFloat(m.codeRect.y),
            width: CGFloat(m.gutterRect.width + m.codeRect.width),
            height: CGFloat(m.codeRect.height)
        )

        // Bottom strip
        stripView.frame = CGRect(x: m.stripRect.x, y: m.stripRect.y, width: m.stripRect.width, height: m.stripRect.height)
        stripStack.frame = stripView.bounds.insetBy(dx: 8, dy: 6)

        // Rail key cluster (from bottom: 150 empty, 60 rest, 84 Next, 60 Back, 60 Prev, 60 Home, Map above)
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

        // Decision & Push cards occupy the code area (leaving rail + strip accessible)
        decisionCard.frame = codeCanvas.frame
        let pad: CGFloat = 28
        let cw = decisionCard.bounds.width - pad * 2
        decisionTitleLabel.frame = CGRect(x: pad, y: 48, width: cw, height: 76)
        decisionStatsLabel.frame = CGRect(x: pad, y: 132, width: cw, height: 96)
        // Two well-separated Yes / No buttons (>= 120 pt apart horizontally)
        let btnW = min(220, (cw - 80) * 0.5)
        noButton.frame = CGRect(x: pad, y: 280, width: btnW, height: 110)
        yesButton.frame = CGRect(x: decisionCard.bounds.width - pad - btnW, y: 280, width: btnW, height: 110)
        backToCodeButton.frame = CGRect(x: pad, y: 430, width: cw, height: 48)

        pushCard.frame = codeCanvas.frame
        pushTitleLabel.frame = CGRect(x: pad, y: 48, width: cw, height: 110)
        pushStartButton.frame = CGRect(x: pad, y: 200, width: min(320, cw), height: 76)
        // Confirm button placed >= 260 pt below Push button (satisfies >= 200 pt rule)
        pushConfirmButton.frame = CGRect(x: pad, y: 490, width: min(360, cw), height: 76)

        edgeAuditBanner.frame = CGRect(x: mainX, y: topChromeH, width: mainW, height: 28)
    }

    private func rebuildDisplayMap() {
        guard let fixture, state.commitIndex < fixture.commits.count else { return }
        let commit = fixture.commits[state.commitIndex]
        let narrow = tunables.fontFamily.lowercased().contains("iosevka")
        let metrics = GridMetrics(
            codeWidthPt: layoutMetrics.codeRect.width,
            fontSizePt: state.fontSizePt,
            tabWidth: tunables.tabWidth,
            narrowFont: narrow
        )
        displayMap = DisplayMap.build(commit: commit, metrics: metrics)
    }

    private func refreshAllUI() {
        guard let fixture, let map = displayMap else { return }
        let commit = fixture.commits[state.commitIndex]
        let decisionMark: String
        switch state.decisions[state.commitIndex] ?? .undecided {
        case .yes: decisionMark = " [YES]"
        case .no: decisionMark = " [NO]"
        case .undecided: decisionMark = ""
        }
        scopeLabel.text = "commit \(state.commitIndex + 1)/\(fixture.commits.count)\(decisionMark) • \(commit.shortSha) • \(commit.subject)"

        // Next button dynamically announces what the next tap will do (interaction.md §7)
        let maxScroll = max(0, map.totalHeightPt - layoutMetrics.codeRect.height)
        if state.screen != .code {
            nextButton.setTitle("—", for: .normal)
        } else if state.scrollY >= maxScroll - 2.0 {
            nextButton.setTitle("Decide", for: .normal)
        } else {
            let remainingRows = max(1, Int(ceil((maxScroll - state.scrollY) / map.metrics.rowHeightPt)))
            nextButton.setTitle("Next\n(\(remainingRows)r)", for: .normal)
        }

        // Update canvas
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
            pickedToken: pickedToken
        )

        // Screen overlays
        switch state.screen {
        case .code:
            decisionCard.isHidden = true
            pushCard.isHidden = true
            updatePeekPane()
        case .decisionCard:
            peekPane.isHidden = true
            pushCard.isHidden = true
            decisionCard.isHidden = false
            let added = commit.files.reduce(0) { $0 + $1.added }
            let deleted = commit.files.reduce(0) { $0 + $1.deleted }
            decisionTitleLabel.text = "Commit \(state.commitIndex + 1) of \(fixture.commits.count): \(commit.subject)"
            decisionStatsLabel.text = "\(commit.shortSha) • \(commit.files.count) files (+\(added) / -\(deleted))\nTap Yes or No below (armed after \(tunables.decisionArmDelayMs) ms)."
        case let .pushCard(pressedAt, _):
            peekPane.isHidden = true
            decisionCard.isHidden = true
            pushCard.isHidden = false
            pushTitleLabel.text = "All \(fixture.commits.count) commits approved!\nRepo: \(fixture.repoName)\nHead: \(fixture.headSha.prefix(12))\nHost: github.com (allowlisted)"
            pushConfirmButton.isHidden = (pressedAt == nil)
        }

        rebuildStripSlots()
    }

    private func updatePeekPane() {
        guard let map = displayMap, let fixture else {
            peekPane.isHidden = true
            return
        }
        let commit = fixture.commits[state.commitIndex]

        switch state.pane {
        case .closed:
            peekPane.isHidden = true

        case let .token(pick):
            peekPane.isHidden = false
            let tok = pick.primary
            let filePath = (tok.fileIndex < commit.files.count) ? commit.files[tok.fileIndex].path : "?"
            peekHeadLabel.text = "\(tok.text)  (\(tok.spanKind))"
            if tok.answerable {
                peekSourceLabel.text = "Stage 1 syntax token • \(filePath):\(tok.lineNo) (live LSP in Stage 2)"
                peekBodyLabel.text = "Token ID: \(tok.id)\nPick->paint: \(String(format: "%.2f ms", codeCanvas.lastPickToPaintMs))"
            } else {
                peekSourceLabel.text = "no answer, text only • \(filePath):\(tok.lineNo)"
                peekBodyLabel.text = "Use Copy or Text search (Stage 4)."
            }
            positionPeekPane(avoidingContentY: pick.primaryGlyphRect.minY, rowHeight: map.metrics.rowHeightPt)

        case let .line(rowIndex, lineNo):
            peekPane.isHidden = false
            let text = (rowIndex < map.rows.count) ? map.rows[rowIndex].text : ""
            peekHeadLabel.text = "Line \(lineNo)"
            peekSourceLabel.text = "Picked from gutter"
            peekBodyLabel.text = text.trimmingCharacters(in: .whitespaces)
            positionPeekPane(avoidingContentY: map.rowTopY(rowIndex), rowHeight: map.metrics.rowHeightPt)
        }
    }

    /// Places the peek pane without covering the picked line or its 2 neighbors (interaction.md §3).
    private func positionPeekPane(avoidingContentY contentY: Double, rowHeight: Double) {
        let localY = CGFloat(contentY) - codeCanvas.contentOffset.y
        let paneH: CGFloat = min(190, codeCanvas.bounds.height * 0.38)
        let safeMargin = CGFloat(rowHeight * 2.2)
        let paneX = codeCanvas.frame.minX + 10
        let paneW = codeCanvas.frame.width - 20

        let paneY: CGFloat
        if localY >= CGFloat(layoutMetrics.readingLineY) - 8 {
            // Pick is in the thumb band -> place above reading line
            paneY = max(codeCanvas.frame.minY + 8, codeCanvas.frame.minY + CGFloat(layoutMetrics.readingLineY) - paneH - 12)
        } else if localY > codeCanvas.bounds.height * 0.5 {
            paneY = codeCanvas.frame.minY + 8
        } else {
            let below = codeCanvas.frame.minY + localY + safeMargin
            paneY = min(codeCanvas.frame.maxY - paneH - 8, below)
        }

        peekPane.frame = CGRect(x: paneX, y: paneY, width: paneW, height: paneH)
        let innerW = paneW - 24
        peekHeadLabel.frame = CGRect(x: 12, y: 10, width: innerW, height: 26)
        peekSourceLabel.frame = CGRect(x: 12, y: 38, width: innerW, height: 20)
        peekBodyLabel.frame = CGRect(x: 12, y: 64, width: innerW, height: paneH - 74)
    }

    private func rebuildStripSlots() {
        for v in stripStack.arrangedSubviews {
            stripStack.removeArrangedSubview(v)
            v.removeFromSuperview()
        }

        var slots: [(title: String, id: String, selector: Selector)] = []
        switch state.pane {
        case .closed:
            slots = [
                ("Prev Cmt", "revue.strip.prevCommit", #selector(tapPrevCommit)),
                ("Next Cmt", "revue.strip.nextCommit", #selector(tapNextCommit)),
                ("Flip Rail", "revue.strip.flipRail", #selector(tapFlipRail)),
                ("Theme", "revue.strip.theme", #selector(tapToggleTheme)),
                ("Undo", "revue.strip.undo", #selector(tapUndo)),
            ]
        case let .token(pick):
            slots.append(("Copy", "revue.strip.copy", #selector(tapCopy)))
            if let alt = pick.secondary {
                slots.append(("or: \(alt.text)", "revue.strip.orChip", #selector(tapOrChip)))
            }
            slots.append(("Close", "revue.strip.close", #selector(tapBack)))
            slots.append(("Undo", "revue.strip.undo", #selector(tapUndo)))
        case .line:
            slots = [
                ("Copy", "revue.strip.copy", #selector(tapCopy)),
                ("Close", "revue.strip.close", #selector(tapBack)),
                ("Undo", "revue.strip.undo", #selector(tapUndo)),
            ]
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

    private func dispatch(_ event: ReducerEvent) {
        guard let map = displayMap else { return }
        let prevCommit = state.commitIndex
        let effect = GestureReducer.reduce(
            state: &state,
            event: event,
            map: map,
            layout: layoutMetrics,
            tunables: tunables
        )
        if state.commitIndex != prevCommit {
            rebuildDisplayMap()
            codeCanvas.setContentOffset(.zero, animated: false)
        }
        switch effect {
        case .none:
            break
        case let .scrollToY(y):
            codeCanvas.setContentOffset(CGPoint(x: 0, y: CGFloat(y)), animated: false)
        case .fontSizeChanged:
            rebuildDisplayMap()
        case .decisionRecorded, .decisionUndone:
            break
        case .pushConfirmed:
            let alert = UIAlertController(title: "Push Confirmed (Stage 1 dry-run)", message: "Two-tap safety check passed (>=600 ms, >=200 pt).", preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "OK", style: .default))
            present(alert, animated: true)
        case .openMap:
            openCommitPicker()
        }
        refreshAllUI()
    }

    // MARK: - CodeCanvasDelegate
    func codeCanvas(_ canvas: CodeCanvasView, didTapCodeAt contentPoint: Point2D, pressDurationMs: Int) {
        dispatch(.tapCode(point: contentPoint, pressDurationMs: pressDurationMs))
    }

    func codeCanvas(_ canvas: CodeCanvasView, didTapGutterRow rowIndex: Int, lineNo: Int, pressDurationMs: Int) {
        dispatch(.tapGutter(rowIndex: rowIndex, lineNo: lineNo, pressDurationMs: pressDurationMs))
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

    func codeCanvas(_ canvas: CodeCanvasView, didPinchStep deltaSteps: Int) {
        dispatch(.pinchFontSize(deltaSteps: deltaSteps))
    }

    func codeCanvas(_ canvas: CodeCanvasView, didScrollTo offsetY: Double) {
        state.scrollY = max(0, offsetY)
        codeCanvas.updateReadingLine(y: CGFloat(layoutMetrics.readingLineY))
    }

    // MARK: - Actions
    private func nowMs() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000.0) }
    private func railPressMs() -> Int { max(0, Int((CACurrentMediaTime() - railKeyDownAt) * 1000.0)) }

    @objc private func railKeyTouchDown() { railKeyDownAt = CACurrentMediaTime() }
    @objc private func tapMap() { dispatch(.tapRailKey(.map, pressDurationMs: railPressMs(), nowMs: nowMs())) }
    @objc private func tapHome() { dispatch(.tapRailKey(.home, pressDurationMs: railPressMs(), nowMs: nowMs())) }
    @objc private func tapPrev() { dispatch(.tapRailKey(.prev, pressDurationMs: railPressMs(), nowMs: nowMs())) }
    @objc private func tapBack() { dispatch(.tapRailKey(.back, pressDurationMs: railPressMs(), nowMs: nowMs())) }
    @objc private func tapNext() { dispatch(.tapRailKey(.next, pressDurationMs: railPressMs(), nowMs: nowMs())) }
    @objc private func tapOrChip() { dispatch(.tapOrChip) }
    @objc private func tapUndo() { dispatch(.tapUndoDecision) }
    @objc private func tapDecisionYes() { dispatch(.tapDecisionButton(decision: .yes, nowMs: nowMs())) }
    @objc private func tapDecisionNo() { dispatch(.tapDecisionButton(decision: .no, nowMs: nowMs())) }

    @objc private func tapPushStart() {
        let p = Point2D(x: Double(pushStartButton.center.x), y: Double(pushStartButton.center.y))
        dispatch(.tapPushStart(point: p, nowMs: nowMs()))
    }

    @objc private func tapPushConfirm() {
        let p = Point2D(x: Double(pushConfirmButton.center.x), y: Double(pushConfirmButton.center.y))
        dispatch(.tapPushConfirm(point: p, nowMs: nowMs()))
    }

    @objc private func tapPrevCommit() {
        if state.commitIndex > 0 { dispatch(.selectCommit(index: state.commitIndex - 1)) }
    }

    @objc private func tapNextCommit() {
        if state.commitIndex + 1 < state.commitCount { dispatch(.selectCommit(index: state.commitIndex + 1)) }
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
            // Local-only pasteboard for sensitive-safe hygiene (SPEC.md §3)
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
        peekHeadLabel.textColor = pal.textPrimary
        peekBodyLabel.textColor = pal.textMuted
        decisionCard.backgroundColor = pal.background
        decisionTitleLabel.textColor = pal.textPrimary
        decisionStatsLabel.textColor = pal.textMuted
        pushCard.backgroundColor = pal.background
        pushTitleLabel.textColor = pal.textPrimary
        for btn in [mapButton, homeButton, prevButton, backButton] {
            btn.backgroundColor = pal.railButtonBackground
            btn.setTitleColor(pal.textPrimary, for: .normal)
        }
        nextButton.setTitleColor(pal.textPrimary, for: .normal)
    }

    private func openCommitPicker() {
        guard let fixture else { return }
        let sheet = UIAlertController(title: "Commits (\(fixture.repoName))", message: nil, preferredStyle: .actionSheet)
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
            sceneBounds: view.bounds,
            safeAreaInsets: view.safeAreaInsets,
            displayScale: traitCollection.displayScale,
            edgeAuditEnabled: edgeAuditEnabled,
            edgeTouchLog: edgeTouchLog,
            onApplyTunables: { [weak self] updated in
                guard let self else { return }
                self.tunables = updated
                self.state.fontSizePt = updated.fontSizePt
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

    // A17 edge touch logging when audit mode is enabled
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
