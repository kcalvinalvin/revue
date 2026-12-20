import RevueCore
import SwiftUI
import UIKit

// MARK: - Native Core Text Code Viewer Host

@MainActor
final class FileCodeCanvasViewController: UIViewController, CodeCanvasDelegate {
    private let codeCanvas = CodeCanvasView()

    private var file: FSFileContent
    private var fontSizePt: Int
    private var themeName: String
    private var findHighlightedLineNo: Int?
    private var tappedLineNo: Int?
    private var lastScrollRequestToken: Int = 0
    private var isTabActive: Bool
    private var onPinchFontDelta: (@MainActor (Int) -> Void)?

    private var displayMap: DisplayMap?
    private var pickedToken: RenderToken?
    private var lastLayoutSize: CGSize = .zero
    private var lastBuiltSignature: String = ""

    private var activeHighlightedLineNo: Int? {
        findHighlightedLineNo ?? tappedLineNo
    }

    init(
        file: FSFileContent,
        fontSizePt: Int,
        themeName: String,
        highlightedLineNo: Int?,
        scrollRequestToken: Int,
        isTabActive: Bool = true,
        onPinchFontDelta: (@MainActor (Int) -> Void)?
    ) {
        self.file = file
        self.fontSizePt = fontSizePt
        self.themeName = themeName
        self.findHighlightedLineNo = highlightedLineNo
        self.lastScrollRequestToken = scrollRequestToken
        self.isTabActive = isTabActive
        self.onPinchFontDelta = onPinchFontDelta
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        let palette = ThemePalette.forName(themeName)
        view.backgroundColor = palette.background
        view.isHidden = !isTabActive
        view.isUserInteractionEnabled = isTabActive

        codeCanvas.canvasDelegate = self
        codeCanvas.frame = view.bounds
        codeCanvas.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(codeCanvas)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let size = view.bounds.size
        guard size.width > 80 && size.height > 80 else { return }
        if codeCanvas.frame != view.bounds {
            codeCanvas.frame = view.bounds
        }
        let widthChanged = abs(size.width - lastLayoutSize.width) > 0.5
        let heightChanged = abs(size.height - lastLayoutSize.height) > 0.5
        if displayMap == nil || widthChanged || heightChanged {
            lastLayoutSize = size
            rebuildAndConfigure(preserveScroll: displayMap != nil, jumpToHighlightedLine: false)
        }
    }

    func update(
        file: FSFileContent,
        fontSizePt: Int,
        themeName: String,
        highlightedLineNo: Int?,
        scrollRequestToken: Int,
        isTabActive: Bool = true,
        onPinchFontDelta: (@MainActor (Int) -> Void)?
    ) {
        let pathChanged = (self.file.path != file.path)
        let linesChanged = (self.file.lines.count != file.lines.count)
            || (self.file.endLine != file.endLine)
            || (self.file.modifiedAt != file.modifiedAt)
        let fontChanged = (self.fontSizePt != fontSizePt)
        let themeChanged = (self.themeName != themeName)
        let highlightChanged = (self.findHighlightedLineNo != highlightedLineNo)
        let shouldJump = (scrollRequestToken != lastScrollRequestToken)
        let tabActiveChanged = (self.isTabActive != isTabActive)

        self.file = file
        self.fontSizePt = fontSizePt
        self.themeName = themeName
        self.findHighlightedLineNo = highlightedLineNo
        self.lastScrollRequestToken = scrollRequestToken
        self.isTabActive = isTabActive
        self.onPinchFontDelta = onPinchFontDelta

        if pathChanged {
            pickedToken = nil
            tappedLineNo = nil
        } else if shouldJump && highlightedLineNo != nil {
            tappedLineNo = nil
        }

        guard isViewLoaded else { return }

        if tabActiveChanged {
            view.isHidden = !isTabActive
            view.isUserInteractionEnabled = isTabActive
            if isTabActive {
                view.setNeedsLayout()
            }
        }

        if themeChanged {
            view.backgroundColor = ThemePalette.forName(themeName).background
        }

        if pathChanged || linesChanged || fontChanged || themeChanged || displayMap == nil {
            rebuildAndConfigure(
                preserveScroll: !pathChanged && !shouldJump,
                jumpToHighlightedLine: shouldJump
            )
        } else if highlightChanged || shouldJump {
            configureCanvasOnly(jumpToHighlightedLine: shouldJump)
        }
    }

    private func currentTunables() -> Tunables {
        var t = Tunables.default
        t.fontSizePt = ReaderPreferences.clampFontSize(fontSizePt)
        t.theme = themeName
        return t
    }

    private func currentGutterWidth() -> CGFloat {
        let digits = max(3, String(max(file.totalLines, file.lines.count)).count)
        return CGFloat(max(44, digits * 8 + 18))
    }

    private func rebuildAndConfigure(preserveScroll: Bool, jumpToHighlightedLine: Bool) {
        let width = Double(view.bounds.width)
        let height = Double(view.bounds.height)
        guard width > 80 && height > 80 else { return }

        let t = currentTunables()
        let gutterW = currentGutterWidth()
        let codeWidth = max(140.0, width - Double(gutterW) - 8.0)
        let narrow = t.fontFamily.localizedCaseInsensitiveContains("iosevka")
        let measured = CodeCanvasView.measuredCellWidth(fontName: t.fontFamily, size: CGFloat(t.fontSizePt))
        let metrics = GridMetrics(
            codeWidthPt: codeWidth,
            fontSizePt: t.fontSizePt,
            tabWidth: t.tabWidth,
            narrowFont: narrow,
            measuredCellWidthPt: measured
        )

        let priorMap = displayMap
        let priorScrollY = Double(codeCanvas.contentOffset.y)
        let anchorY = min(160.0, height * 0.25)
        let priorAnchor = preserveScroll ? priorMap?.readingLineAnchor(scrollY: priorScrollY, readingLineY: anchorY) : nil

        let signature = "\(file.path)|\(file.modifiedAt)|\(file.lines.count)|\(file.endLine ?? 0)|\(Int(codeWidth.rounded()))|\(t.fontSizePt)|\(t.theme)"
        if signature != lastBuiltSignature || displayMap == nil {
            displayMap = DisplayMap.buildWholeFile(file: file.asFileContent, metrics: metrics)
            lastBuiltSignature = signature
        }

        var targetOffsetY: CGFloat? = nil
        if jumpToHighlightedLine, let targetLine = activeHighlightedLineNo, let map = displayMap,
           let rowIdx = map.rowIndex(forLineNo: targetLine) {
            let rowY = map.rowTopY(rowIdx)
            targetOffsetY = CGFloat(max(0.0, rowY - height * 0.28))
        } else if let anchor = priorAnchor, let map = displayMap {
            targetOffsetY = CGFloat(map.scrollY(forAnchor: anchor, readingLineY: anchorY, viewportHeight: height))
        } else if !preserveScroll {
            targetOffsetY = 0
        }

        configureCanvas(targetScrollOffsetY: targetOffsetY)
    }

    private func configureCanvasOnly(jumpToHighlightedLine: Bool) {
        var targetOffsetY: CGFloat? = nil
        if jumpToHighlightedLine, let targetLine = activeHighlightedLineNo, let map = displayMap,
           let rowIdx = map.rowIndex(forLineNo: targetLine) {
            let height = Double(view.bounds.height)
            let rowY = map.rowTopY(rowIdx)
            targetOffsetY = CGFloat(max(0.0, rowY - height * 0.28))
        }
        configureCanvas(targetScrollOffsetY: targetOffsetY)
    }

    private func configureCanvas(targetScrollOffsetY: CGFloat?) {
        guard let map = displayMap else { return }
        let t = currentTunables()
        let selectedRow: Int? = activeHighlightedLineNo.flatMap { map.rowIndex(forLineNo: $0) }
        codeCanvas.configure(
            map: map,
            tunables: t,
            gutterWidth: currentGutterWidth(),
            readingLineY: 120,
            pickedToken: pickedToken,
            commentedRows: [],
            questionedRows: [],
            selectedRowIndex: selectedRow,
            stickyHeadersEnabled: false,
            showReadingLine: false,
            targetScrollOffsetY: targetScrollOffsetY
        )
    }

    // MARK: - CodeCanvasDelegate

    func codeCanvas(_ canvas: CodeCanvasView, didTapCodeAt contentPoint: Point2D, pressDurationMs: Int) {
        guard let map = displayMap else { return }
        let t = currentTunables()
        if let hit = TokenPicker.pick(at: contentPoint, in: map, tunables: t, currentlyPicked: pickedToken) {
            if pickedToken?.id == hit.primary.id {
                pickedToken = nil
            } else {
                pickedToken = hit.primary
            }
        } else {
            pickedToken = nil
        }
        configureCanvas(targetScrollOffsetY: nil)
    }

    func codeCanvas(_ canvas: CodeCanvasView, didTapGutterRow rowIndex: Int, lineNo: Int, pressDurationMs: Int) {
        if tappedLineNo == lineNo {
            tappedLineNo = nil
        } else {
            tappedLineNo = lineNo
        }
        configureCanvas(targetScrollOffsetY: nil)
    }

    func codeCanvas(_ canvas: CodeCanvasView, didTapFileHeader fileIndex: Int, pressDurationMs: Int) {}
    func codeCanvas(_ canvas: CodeCanvasView, didTapHunkContext target: ContextGapTarget, pressDurationMs: Int) {}

    func codeCanvas(_ canvas: CodeCanvasView, didStartLoupeAt contentPoint: Point2D) {
        updateLoupe(at: contentPoint)
    }

    func codeCanvas(_ canvas: CodeCanvasView, didMoveLoupeTo contentPoint: Point2D) {
        updateLoupe(at: contentPoint)
    }

    func codeCanvas(_ canvas: CodeCanvasView, didEndLoupeAt contentPoint: Point2D) {
        codeCanvas.updateLoupe(token: nil, atContentPoint: nil)
        guard let map = displayMap else { return }
        let t = currentTunables()
        if let hit = TokenPicker.pick(at: contentPoint, in: map, tunables: t, currentlyPicked: nil) {
            pickedToken = hit.primary
            configureCanvas(targetScrollOffsetY: nil)
        }
    }

    func codeCanvasDidCancelLoupe(_ canvas: CodeCanvasView) {
        codeCanvas.updateLoupe(token: nil, atContentPoint: nil)
    }

    func codeCanvas(_ canvas: CodeCanvasView, didPinchStep deltaSteps: Int) {
        onPinchFontDelta?(deltaSteps)
    }

    func codeCanvas(_ canvas: CodeCanvasView, didScrollTo offsetY: Double) {}

    private func updateLoupe(at contentPoint: Point2D) {
        guard let map = displayMap else { return }
        let hit = TokenPicker.pick(at: contentPoint, in: map, tunables: currentTunables(), currentlyPicked: nil)
        codeCanvas.updateLoupe(token: hit?.primary, atContentPoint: contentPoint)
    }
}

@MainActor
private struct FileCodeCanvasRepresentable: UIViewControllerRepresentable {
    let file: FSFileContent
    let fontSizePt: Int
    let themeName: String
    let highlightedLineNo: Int?
    let scrollRequestToken: Int
    let isTabActive: Bool
    let onPinchFontDelta: @MainActor (Int) -> Void

    func makeUIViewController(context: Context) -> FileCodeCanvasViewController {
        FileCodeCanvasViewController(
            file: file,
            fontSizePt: fontSizePt,
            themeName: themeName,
            highlightedLineNo: highlightedLineNo,
            scrollRequestToken: scrollRequestToken,
            isTabActive: isTabActive,
            onPinchFontDelta: onPinchFontDelta
        )
    }

    func updateUIViewController(_ uiViewController: FileCodeCanvasViewController, context: Context) {
        uiViewController.update(
            file: file,
            fontSizePt: fontSizePt,
            themeName: themeName,
            highlightedLineNo: highlightedLineNo,
            scrollRequestToken: scrollRequestToken,
            isTabActive: isTabActive,
            onPinchFontDelta: onPinchFontDelta
        )
    }
}

// MARK: - Native Markdown Reader

@MainActor
private struct MarkdownDocumentView: View {
    private let blocks: [MarkdownBlock]
    let fontSizePt: Int

    init(rawText: String, fontSizePt: Int) {
        self.blocks = FileBrowserHelper.markdownBlocks(from: rawText)
        self.fontSizePt = fontSizePt
    }

    private var bodyFontSize: CGFloat {
        CGFloat(max(13, min(20, fontSizePt + 1)))
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                ForEach(blocks) { block in
                    markdownBlockView(block)
                }
            }
            .textSelection(.enabled)
            .padding(.horizontal, 24)
            .padding(.vertical, 20)
            .frame(maxWidth: 780, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .center)
        }
        .background(T3QueuePalette.canvasBackground)
    }

    @ViewBuilder
    private func markdownBlockView(_ block: MarkdownBlock) -> some View {
        switch block.kind {
        case let .heading(level, text):
            headingView(level: level, text: text)
        case let .codeFence(language, code):
            codeFenceView(language: language, code: code)
        case let .bulletItem(text):
            HStack(alignment: .top, spacing: 8) {
                Text("•")
                    .font(.system(size: bodyFontSize, weight: .bold))
                    .foregroundStyle(T3QueuePalette.accentBlue)
                    .padding(.top, 1)
                inlineMarkdownText(text)
                    .font(.system(size: bodyFontSize))
                    .foregroundStyle(T3QueuePalette.textPrimary)
                    .lineSpacing(4)
            }
            .padding(.leading, 8)
        case let .numberedItem(prefix, text):
            HStack(alignment: .top, spacing: 8) {
                Text(prefix)
                    .font(.system(size: bodyFontSize - 1, weight: .semibold, design: .monospaced))
                    .foregroundStyle(T3QueuePalette.accentBlue)
                    .padding(.top, 1)
                inlineMarkdownText(text)
                    .font(.system(size: bodyFontSize))
                    .foregroundStyle(T3QueuePalette.textPrimary)
                    .lineSpacing(4)
            }
            .padding(.leading, 6)
        case let .blockquote(text):
            HStack(alignment: .top, spacing: 10) {
                RoundedRectangle(cornerRadius: 2)
                    .fill(T3QueuePalette.accentBlue.opacity(0.7))
                    .frame(width: 3)
                inlineMarkdownText(text)
                    .font(.system(size: bodyFontSize))
                    .foregroundStyle(T3QueuePalette.textSecondary)
                    .lineSpacing(4)
            }
            .padding(.vertical, 4)
            .padding(.horizontal, 10)
            .background(T3QueuePalette.secondarySurface)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        case .thematicBreak:
            Rectangle()
                .fill(T3QueuePalette.border)
                .frame(height: 1)
                .padding(.vertical, 6)
        case let .paragraph(text):
            inlineMarkdownText(text)
                .font(.system(size: bodyFontSize))
                .foregroundStyle(T3QueuePalette.textPrimary)
                .lineSpacing(4.5)
        }
    }

    private func headingView(level: Int, text: String) -> some View {
        let size: CGFloat
        switch level {
        case 1: size = bodyFontSize + 9
        case 2: size = bodyFontSize + 6
        case 3: size = bodyFontSize + 3.5
        default: size = bodyFontSize + 1.5
        }
        return VStack(alignment: .leading, spacing: 6) {
            inlineMarkdownText(text)
                .font(.system(size: size, weight: .bold))
                .foregroundStyle(T3QueuePalette.textPrimary)
            if level <= 2 {
                Rectangle()
                    .fill(T3QueuePalette.hairline)
                    .frame(height: 1)
            }
        }
        .padding(.top, level == 1 ? 6 : 10)
    }

    private func codeFenceView(language: String, code: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(language.isEmpty ? "code" : language)
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(T3QueuePalette.textSecondary)
                Spacer()
                Button {
                    UIPasteboard.general.string = code
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "doc.on.doc")
                            .font(.system(size: 10.5))
                        Text("Copy")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .foregroundStyle(T3QueuePalette.textSecondary)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Color.white.opacity(0.04))

            ScrollView(.horizontal, showsIndicators: true) {
                Text(code)
                    .font(.system(size: CGFloat(max(11, min(16, fontSizePt))), design: .monospaced))
                    .foregroundStyle(Color(uiColor: ThemePalette.molokai.textPrimary))
                    .padding(12)
            }
        }
        .background(Color(uiColor: ThemePalette.molokai.background))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(T3QueuePalette.border, lineWidth: 1)
        )
    }

    private func inlineMarkdownText(_ raw: String) -> Text {
        var opts = AttributedString.MarkdownParsingOptions()
        opts.interpretedSyntax = .inlineOnlyPreservingWhitespace
        if let attr = try? AttributedString(markdown: raw, options: opts) {
            return Text(attr)
        }
        return Text(raw)
    }
}

// MARK: - Remote Image Viewer

@MainActor
private struct RemoteImageViewer: View {
    let api: RevueAPIClient
    let file: FSFileContent

    @State private var image: UIImage? = nil
    @State private var isLoading = false
    @State private var errorMessage: String? = nil
    @State private var scale: CGFloat = 1.0
    @State private var baseScale: CGFloat = 1.0

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                T3QueuePalette.canvasBackground

                if isLoading && image == nil {
                    VStack(spacing: 10) {
                        ProgressView()
                        Text("Loading image...")
                            .font(.system(size: 13))
                            .foregroundStyle(T3QueuePalette.textSecondary)
                    }
                } else if let errorMessage {
                    VStack(spacing: 10) {
                        Image(systemName: "photo.badge.exclamationmark")
                            .font(.system(size: 28))
                            .foregroundStyle(T3QueuePalette.queuedAmber)
                        Text(errorMessage)
                            .font(.system(size: 12.5, design: .monospaced))
                            .foregroundStyle(T3QueuePalette.textSecondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 24)
                        Button("Retry") {
                            Task { await loadImage() }
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(T3QueuePalette.accentBlue)
                    }
                } else if let image {
                    ScrollView([.horizontal, .vertical], showsIndicators: true) {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFit()
                            .scaleEffect(scale)
                            .padding(20)
                            .onTapGesture(count: 2) {
                                withAnimation(.easeInOut(duration: 0.18)) {
                                    scale = scale > 1.2 ? 1.0 : 2.2
                                    baseScale = scale
                                }
                            }
                    }
                    .gesture(
                        MagnifyGesture()
                            .onChanged { value in
                                scale = max(0.5, min(5.0, baseScale * value.magnification))
                            }
                            .onEnded { _ in
                                baseScale = scale
                            }
                    )
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            imageFooterBar
        }
        .task(id: "\(api.baseURLString):\(file.path):\(file.modifiedAt)") {
            await loadImage()
        }
    }

    private var imageFooterBar: some View {
        HStack(spacing: 12) {
            Text(file.mimeType)
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundStyle(T3QueuePalette.textSecondary)
            Text("·")
                .foregroundStyle(T3QueuePalette.textTertiary)
            Text(FileBrowserHelper.formatByteSize(file.sizeBytes))
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundStyle(T3QueuePalette.textSecondary)
            if let image {
                Text("·")
                    .foregroundStyle(T3QueuePalette.textTertiary)
                Text("\(Int(image.size.width * image.scale)) × \(Int(image.size.height * image.scale)) px")
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(T3QueuePalette.textSecondary)
            }
            Spacer()
            if abs(scale - 1.0) > 0.05 {
                Button("Reset Zoom") {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        scale = 1.0
                        baseScale = 1.0
                    }
                }
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(T3QueuePalette.accentBlue)
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(T3QueuePalette.secondarySurface)
        .overlay(alignment: .top) {
            Rectangle()
                .fill(T3QueuePalette.hairline)
                .frame(height: 0.5)
        }
    }

    private func loadImage() async {
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }
        do {
            let data = try await api.readFSRawFile(path: file.path)
            if let decoded = UIImage(data: data) {
                image = decoded
                scale = 1.0
                baseScale = 1.0
            } else {
                errorMessage = "Unable to decode image data."
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

// MARK: - Complete File Reader Pane

@MainActor
struct FileReaderPane: View {
    private enum MarkdownViewMode: String {
        case preview
        case code
    }

    let api: RevueAPIClient
    let file: FSFileContent
    let isTabActive: Bool
    let isLoadingFile: Bool
    let isLoadingMoreLines: Bool
    let isSidebarVisible: Bool
    let isReviewActionBusy: Bool
    var queueBadgeCount: Int = 0
    var companionMode: CompanionThreadMode = .hidden
    var canLandscapeSplit: Bool = false
    var isCompactFlipToggle: Bool = false
    var hasUnsentThreadDraft: Bool = false

    let onToggleSidebar: @MainActor () -> Void
    var onSelectWorkspaceTab: (@MainActor (RevueWorkspaceTab) -> Void)? = nil
    var onFlipToCode: (@MainActor () -> Void)? = nil
    var onFlipToThreads: (@MainActor () -> Void)? = nil
    var onToggleLandscapeSplit: (@MainActor () -> Void)? = nil
    var onOpenNewThreadHere: (@MainActor () -> Void)? = nil
    let onRefresh: @MainActor () -> Void
    let onLoadMoreLines: @MainActor () -> Void
    let onRevealContainingFolder: @MainActor () -> Void
    let onOpenGitProjectReview: @MainActor (GitProjectInfo) -> Void
    let onPickGitProjectBranch: @MainActor (GitProjectInfo) -> Void

    @State private var markdownMode: MarkdownViewMode = .preview
    @State private var fontSizePt: Int = ReaderPreferencesStore.load().effectiveFontSize()
    @State private var themeName: String = ReaderPreferencesStore.load().preferredTheme ?? Tunables.default.theme
    @State private var isFindVisible: Bool = false
    @State private var findQuery: String = ""
    @State private var findMatchIndex: Int = 0
    @State private var highlightedLineNo: Int? = nil
    @State private var scrollRequestToken: Int = 0
    @State private var copiedToastVisible: Bool = false

    @FocusState private var isFindFocused: Bool

    private var canPreviewMarkdown: Bool {
        file.isMarkdown && (file.rawText?.isEmpty == false)
    }

    private var isShowingCodeCanvas: Bool {
        !file.isBinary && !file.isImage && (!canPreviewMarkdown || markdownMode == .code)
    }

    private var findMatches: [Int] {
        guard isShowingCodeCanvas else { return [] }
        return FileBrowserHelper.matchingLineNumbers(in: file.lines, query: findQuery)
    }

    var body: some View {
        VStack(spacing: 0) {
            topHeaderBar

            if isFindVisible && isShowingCodeCanvas {
                findBar
            }

            if file.truncated && !file.isBinary {
                truncatedBanner
            }

            contentArea
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(T3QueuePalette.canvasBackground.ignoresSafeArea())
        .onChange(of: file.path) { _, _ in
            markdownMode = canPreviewMarkdown ? .preview : .code
            findQuery = ""
            findMatchIndex = 0
            highlightedLineNo = nil
            isFindVisible = false
        }
        .onChange(of: findQuery) { _, _ in
            findMatchIndex = 0
            jumpToCurrentFindMatch()
        }
        .onChange(of: isTabActive) { _, active in
            if active {
                syncSavedPreferences()
            } else {
                isFindFocused = false
            }
        }
        .onAppear {
            syncSavedPreferences()
            markdownMode = canPreviewMarkdown ? .preview : .code
        }
    }

    // MARK: - Top Header Bar

    private var topHeaderBar: some View {
        HStack(spacing: 8) {
            T3SidebarToggleButton(
                isSidebarVisible: isSidebarVisible,
                showActiveHighlight: true,
                activeTab: .files,
                queueBadgeCount: queueBadgeCount,
                accessibilityLabel: isSidebarVisible ? "Hide Files Sidebar" : "Show Files Sidebar",
                onToggleSidebar: onToggleSidebar,
                onSelectWorkspaceTab: onSelectWorkspaceTab
            )
            .accessibilityIdentifier("revue.files.readerSidebarButton")

            if let onFlipToCode, let onFlipToThreads {
                T3WorkspaceFlipToggle(
                    activeTab: .files,
                    codeTab: .files,
                    isLandscapeSplit: companionMode.isSplit,
                    canLandscapeSplit: canLandscapeSplit,
                    compact: isCompactFlipToggle,
                    threadsBadgeCount: queueBadgeCount,
                    hasLinkedThread: false,
                    hasUnsentThreadDraft: hasUnsentThreadDraft,
                    onSelectCode: onFlipToCode,
                    onSelectThreads: onFlipToThreads,
                    onNewThread: onOpenNewThreadHere,
                    onToggleLandscapeSplit: onToggleLandscapeSplit
                )
            }

            VStack(alignment: .leading, spacing: 1.5) {
                HStack(spacing: 6) {
                    Text(file.name)
                        .font(.system(size: 14.5, weight: .semibold))
                        .foregroundStyle(T3QueuePalette.textPrimary)
                        .lineLimit(1)

                    if !file.language.isEmpty {
                        Text(file.language)
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .foregroundStyle(T3QueuePalette.textSecondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(T3QueuePalette.elevatedSurface)
                            .clipShape(Capsule())
                    }
                }

                Text(subtitleLine)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(T3QueuePalette.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if let project = file.gitProject, project.canOpenReview {
                reviewProjectButton(project)
            }

            if canPreviewMarkdown {
                markdownModeToggle
            }

            if isShowingCodeCanvas {
                T3CircleIconButton(
                    systemImage: isFindVisible ? "xmark" : "magnifyingglass",
                    size: 34,
                    isActive: isFindVisible
                ) {
                    withAnimation(.easeInOut(duration: 0.15)) {
                        isFindVisible.toggle()
                        if isFindVisible {
                            isFindFocused = true
                        } else {
                            findQuery = ""
                            highlightedLineNo = nil
                            isFindFocused = false
                        }
                    }
                }
                .accessibilityLabel("Find in File")
            }

            if canLandscapeSplit, let onToggleLandscapeSplit {
                T3LandscapeSplitButton(
                    isSplit: companionMode.isSplit,
                    onTap: onToggleLandscapeSplit
                )
            }

            if !file.isBinary && !file.isImage {
                typographyMenu
            }

            moreActionsMenu
        }
        .padding(.horizontal, 12)
        .frame(height: 52)
        .background(T3QueuePalette.canvasBackground)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(T3QueuePalette.hairline)
                .frame(height: 0.5)
        }
    }

    private var subtitleLine: String {
        var parts: [String] = []
        if !file.relativePath.isEmpty {
            parts.append(file.relativePath)
        }
        parts.append(FileBrowserHelper.formatByteSize(file.sizeBytes))
        if !file.isBinary && file.totalLines > 0 {
            parts.append("\(file.totalLines) lines")
        }
        return parts.joined(separator: " · ")
    }

    private func reviewProjectButton(_ project: GitProjectInfo) -> some View {
        Button {
            onOpenGitProjectReview(project)
        } label: {
            HStack(spacing: 5) {
                if isReviewActionBusy {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(.white)
                } else {
                    Image(systemName: "doc.text.magnifyingglass")
                        .font(.system(size: 11, weight: .semibold))
                }
                Text("Review")
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 11)
            .padding(.vertical, 6.5)
            .background(T3QueuePalette.accentBlue)
            .clipShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(isReviewActionBusy)
        .accessibilityIdentifier("revue.files.readerReviewProjectButton")
    }

    private var markdownModeToggle: some View {
        HStack(spacing: 2) {
            modePillButton(title: "Preview", mode: .preview)
            modePillButton(title: "Code", mode: .code)
        }
        .padding(2.5)
        .background(T3QueuePalette.elevatedSurface)
        .clipShape(Capsule())
        .overlay(
            Capsule()
                .stroke(T3QueuePalette.border, lineWidth: 1)
        )
    }

    private func modePillButton(title: String, mode: MarkdownViewMode) -> some View {
        let active = (markdownMode == mode)
        return Button {
            markdownMode = mode
        } label: {
            Text(title)
                .font(.system(size: 11.5, weight: active ? .semibold : .medium))
                .foregroundStyle(active ? T3QueuePalette.textPrimary : T3QueuePalette.textSecondary)
                .padding(.horizontal, 9)
                .padding(.vertical, 4.5)
                .background(active ? Color.white.opacity(0.12) : Color.clear)
                .clipShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    private var typographyMenu: some View {
        Menu {
            Section("Text Size (\(fontSizePt) pt)") {
                Button {
                    adjustFontSize(delta: 1)
                } label: {
                    Label("Larger Text", systemImage: "plus.magnifyingglass")
                }
                Button {
                    adjustFontSize(delta: -1)
                } label: {
                    Label("Smaller Text", systemImage: "minus.magnifyingglass")
                }
                Divider()
                ForEach([11, 13, 15, 17], id: \.self) { preset in
                    Button {
                        setFontSize(preset)
                    } label: {
                        if fontSizePt == preset {
                            Label("\(preset) pt", systemImage: "checkmark")
                        } else {
                            Text("\(preset) pt")
                        }
                    }
                }
            }
            Section("Theme") {
                Button {
                    setTheme("molokai")
                } label: {
                    if themeName != "light" {
                        Label("Molokai (Dark)", systemImage: "checkmark")
                    } else {
                        Text("Molokai (Dark)")
                    }
                }
                Button {
                    setTheme("light")
                } label: {
                    if themeName == "light" {
                        Label("Light", systemImage: "checkmark")
                    } else {
                        Text("Light")
                    }
                }
            }
        } label: {
            Text("Aa")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(T3QueuePalette.textPrimary)
                .frame(width: 34, height: 34)
                .background(T3QueuePalette.elevatedSurface)
                .clipShape(Circle())
                .overlay(
                    Circle()
                        .stroke(T3QueuePalette.border, lineWidth: 1)
                )
        }
    }

    private var moreActionsMenu: some View {
        Menu {
            Button {
                onRefresh()
            } label: {
                Label("Reload File", systemImage: "arrow.clockwise")
            }

            Button {
                onRevealContainingFolder()
            } label: {
                Label("Open Containing Folder", systemImage: "folder")
            }

            Button {
                UIPasteboard.general.string = file.path
                copiedToastVisible = true
                Task {
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                    copiedToastVisible = false
                }
            } label: {
                Label("Copy Server Path", systemImage: "doc.on.doc")
            }

            if let project = file.gitProject, project.canOpenReview {
                Divider()
                Button {
                    onOpenGitProjectReview(project)
                } label: {
                    Label("Open \(project.repoName) in Reviews", systemImage: "doc.text.magnifyingglass")
                }
                Button {
                    onPickGitProjectBranch(project)
                } label: {
                    Label("Pick Branch & Base...", systemImage: "arrow.triangle.branch")
                }
            }
        } label: {
            Image(systemName: copiedToastVisible ? "checkmark" : "ellipsis")
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(copiedToastVisible ? T3QueuePalette.readyGreen : T3QueuePalette.textPrimary)
                .frame(width: 34, height: 34)
                .background(T3QueuePalette.elevatedSurface)
                .clipShape(Circle())
                .overlay(
                    Circle()
                        .stroke(T3QueuePalette.border, lineWidth: 1)
                )
        }
    }

    // MARK: - Inline Find Bar

    private var findBar: some View {
        let count = findMatches.count
        return HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12))
                .foregroundStyle(T3QueuePalette.textTertiary)

            TextField("Find in \(file.name)...", text: $findQuery)
                .focused($isFindFocused)
                .font(.system(size: 13, design: .monospaced))
                .foregroundStyle(T3QueuePalette.textPrimary)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .onSubmit {
                    stepFindMatch(delta: 1)
                }

            if !findQuery.isEmpty {
                Text(count > 0 ? "\(findMatchIndex + 1)/\(count)" : "0 matches")
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(count > 0 ? T3QueuePalette.accentBlue : T3QueuePalette.textSecondary)

                Button {
                    stepFindMatch(delta: -1)
                } label: {
                    Image(systemName: "chevron.up")
                        .font(.system(size: 12, weight: .semibold))
                        .frame(width: 28, height: 26)
                }
                .disabled(count == 0)

                Button {
                    stepFindMatch(delta: 1)
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 12, weight: .semibold))
                        .frame(width: 28, height: 26)
                }
                .disabled(count == 0)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(T3QueuePalette.secondarySurface)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(T3QueuePalette.hairline)
                .frame(height: 0.5)
        }
    }

    private var truncatedBanner: some View {
        let shownEnd = file.endLine ?? file.lines.count
        let canLoadMore = shownEnd < file.totalLines
        let bannerText = canLoadMore
            ? "Showing lines 1–\(shownEnd) of \(file.totalLines) (\(FileBrowserHelper.formatByteSize(file.sizeBytes)))"
            : "Preview truncated at size limit (\(shownEnd) lines loaded · \(FileBrowserHelper.formatByteSize(file.sizeBytes)))"
        return HStack(spacing: 10) {
            Image(systemName: "info.circle.fill")
                .font(.system(size: 12))
                .foregroundStyle(T3QueuePalette.queuedAmber)
            Text(bannerText)
                .font(.system(size: 12))
                .foregroundStyle(T3QueuePalette.textSecondary)
                .lineLimit(1)
            Spacer()
            if canLoadMore {
                Button {
                    onLoadMoreLines()
                } label: {
                    if isLoadingMoreLines {
                        ProgressView()
                            .controlSize(.mini)
                    } else {
                        Text("Load More")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(T3QueuePalette.accentBlue)
                    }
                }
                .buttonStyle(.plain)
                .disabled(isLoadingMoreLines)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(T3QueuePalette.queuedAmber.opacity(0.09))
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(T3QueuePalette.hairline)
                .frame(height: 0.5)
        }
    }

    // MARK: - Content Area

    @ViewBuilder
    private var contentArea: some View {
        if isLoadingFile && file.lines.isEmpty && !file.isBinary {
            VStack(spacing: 10) {
                ProgressView()
                Text("Loading \(file.name)...")
                    .font(.system(size: 13))
                    .foregroundStyle(T3QueuePalette.textSecondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if file.isImage {
            RemoteImageViewer(api: api, file: file)
        } else if file.isBinary {
            binaryFilePlaceholder
        } else if canPreviewMarkdown && markdownMode == .preview, let raw = file.rawText {
            MarkdownDocumentView(rawText: raw, fontSizePt: fontSizePt)
        } else if file.lines.isEmpty {
            VStack(spacing: 8) {
                Image(systemName: "doc")
                    .font(.system(size: 28))
                    .foregroundStyle(T3QueuePalette.textTertiary)
                Text("Empty file")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(T3QueuePalette.textSecondary)
                Text(file.relativePath.isEmpty ? file.path : file.relativePath)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(T3QueuePalette.textTertiary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            FileCodeCanvasRepresentable(
                file: file,
                fontSizePt: fontSizePt,
                themeName: themeName,
                highlightedLineNo: highlightedLineNo,
                scrollRequestToken: scrollRequestToken,
                isTabActive: isTabActive,
                onPinchFontDelta: { delta in
                    adjustFontSize(delta: delta)
                }
            )
            .ignoresSafeArea(.container, edges: .bottom)
        }
    }

    private var binaryFilePlaceholder: some View {
        VStack(spacing: 14) {
            Image(systemName: "doc.zipper")
                .font(.system(size: 36))
                .foregroundStyle(T3QueuePalette.textSecondary)
            Text(file.name)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(T3QueuePalette.textPrimary)
            Text("Binary file preview is not supported in the code canvas.")
                .font(.system(size: 13.5))
                .foregroundStyle(T3QueuePalette.textSecondary)

            VStack(alignment: .leading, spacing: 6) {
                metadataRow("Path", file.relativePath.isEmpty ? file.path : file.relativePath)
                metadataRow("Type", file.mimeType)
                metadataRow("Size", FileBrowserHelper.formatByteSize(file.sizeBytes))
            }
            .padding(14)
            .background(T3QueuePalette.secondarySurface)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(T3QueuePalette.border, lineWidth: 1)
            )
            .frame(maxWidth: 420)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func metadataRow(_ label: String, _ value: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text(label)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(T3QueuePalette.textSecondary)
                .frame(width: 48, alignment: .leading)
            Text(value)
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(T3QueuePalette.textPrimary)
                .lineLimit(2)
                .truncationMode(.middle)
        }
    }

    // MARK: - Helpers

    private func stepFindMatch(delta: Int) {
        let matches = findMatches
        guard !matches.isEmpty else { return }
        let count = matches.count
        findMatchIndex = (findMatchIndex + delta + count) % count
        jumpToCurrentFindMatch()
    }

    private func jumpToCurrentFindMatch() {
        let matches = findMatches
        guard !matches.isEmpty else {
            highlightedLineNo = nil
            return
        }
        let clamped = max(0, min(matches.count - 1, findMatchIndex))
        findMatchIndex = clamped
        highlightedLineNo = matches[clamped]
        scrollRequestToken += 1
    }

    private func adjustFontSize(delta: Int) {
        setFontSize(fontSizePt + delta)
    }

    private func setFontSize(_ newSize: Int) {
        let clamped = ReaderPreferences.clampFontSize(newSize)
        guard clamped != fontSizePt else { return }
        fontSizePt = clamped
        var prefs = ReaderPreferencesStore.load()
        if prefs.autoSaveFontSize {
            prefs.defaultFontSizePt = clamped
            ReaderPreferencesStore.save(prefs)
        }
    }

    private func syncSavedPreferences() {
        let prefs = ReaderPreferencesStore.load()
        fontSizePt = prefs.effectiveFontSize()
        themeName = prefs.preferredTheme ?? Tunables.default.theme
    }

    private func setTheme(_ newTheme: String) {
        themeName = newTheme
        var prefs = ReaderPreferencesStore.load()
        prefs.preferredTheme = newTheme
        ReaderPreferencesStore.save(prefs)
    }
}
