import CoreText
import RevueCore
import UIKit
import UIKit.UIGestureRecognizerSubclass

@MainActor
protocol CodeCanvasDelegate: AnyObject {
    func codeCanvas(_ canvas: CodeCanvasView, didTapCodeAt contentPoint: Point2D, pressDurationMs: Int)
    func codeCanvas(_ canvas: CodeCanvasView, didTapGutterRow rowIndex: Int, lineNo: Int, pressDurationMs: Int)
    func codeCanvas(_ canvas: CodeCanvasView, didTapFileHeader fileIndex: Int, pressDurationMs: Int)
    func codeCanvas(_ canvas: CodeCanvasView, didTapHunkContext target: ContextGapTarget, pressDurationMs: Int)
    func codeCanvas(_ canvas: CodeCanvasView, didStartLoupeAt contentPoint: Point2D)
    func codeCanvas(_ canvas: CodeCanvasView, didMoveLoupeTo contentPoint: Point2D)
    func codeCanvas(_ canvas: CodeCanvasView, didEndLoupeAt contentPoint: Point2D)
    func codeCanvasDidCancelLoupe(_ canvas: CodeCanvasView)
    func codeCanvas(_ canvas: CodeCanvasView, didPinchStep deltaSteps: Int)
    func codeCanvas(_ canvas: CodeCanvasView, didScrollTo offsetY: Double)
}

/// Tap recognizer that measures exact touch-down to touch-up duration directly on its UITouch,
/// avoiding stale timestamps caused by UIScrollView touch-delivery delays.
private final class TimedTapGestureRecognizer: UITapGestureRecognizer {
    private weak var trackedTouch: UITouch?
    private var pressStartTimestamp: TimeInterval?
    private(set) var lastPressDurationMs: Int = 0

    override func reset() {
        super.reset()
        trackedTouch = nil
        pressStartTimestamp = nil
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        if trackedTouch == nil, let first = touches.first {
            trackedTouch = first
            pressStartTimestamp = first.timestamp
            lastPressDurationMs = 0
        }
        super.touchesBegan(touches, with: event)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        if let start = pressStartTimestamp,
           let touch = (trackedTouch.flatMap { tracked in touches.first(where: { $0 === tracked }) } ?? touches.first) {
            lastPressDurationMs = max(0, Int((touch.timestamp - start) * 1000.0))
        } else {
            lastPressDurationMs = 0
        }
        super.touchesEnded(touches, with: event)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        trackedTouch = nil
        pressStartTimestamp = nil
        lastPressDurationMs = 0
        super.touchesCancelled(touches, with: event)
    }
}

/// One recycled opaque CALayer drawing a single display row via Core Text.
private final class CodeRowLayer: CALayer {
    var row: DisplayRow?
    var gutterWidth: CGFloat = 44
    var cellWidth: CGFloat = 7.5
    var font: CTFont = CTFontCreateWithName("Menlo" as CFString, 15, nil)
    var gutterFont: CTFont = CTFontCreateWithName("Menlo" as CFString, 11, nil)
    var palette: ThemePalette = .molokai
    var pickedTokenID: String?
    var siblingTokenText: String?
    var hasCommentMarker: Bool = false
    var hasQuestionMarker: Bool = false
    var isSelectedLine: Bool = false
    var isStickyOverlay: Bool = false

    override init() {
        super.init()
        isOpaque = true
        needsDisplayOnBoundsChange = false
        actions = [
            "position": NSNull(),
            "bounds": NSNull(),
            "frame": NSNull(),
            "contents": NSNull(),
            "hidden": NSNull(),
        ]
    }

    override init(layer: Any) {
        super.init(layer: layer)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func draw(in ctx: CGContext) {
        guard let row else { return }

        // Background fill
        let bg: UIColor
        switch row.kind {
        case .commitHeader:
            bg = palette.headerBackground
        case .commitBody:
            bg = palette.background
        case .fileHeader:
            if case .collapsed = row.disclosure {
                bg = palette.collapsedHeaderBackground
            } else {
                bg = palette.headerBackground
            }
        case .hunkHeader:
            bg = palette.hunkBackground
        case let .code(_, _, _, diffKind):
            switch diffKind {
            case "add": bg = palette.addBackground
            case "del": bg = palette.delBackground
            default: bg = palette.background
            }
        }
        ctx.setFillColor(bg.cgColor)
        ctx.fill(bounds)

        // Subtle selection highlight when a line (commit message or gutter line) is active in the Peek pane
        if isSelectedLine {
            ctx.setFillColor(palette.pickHighlightFill.withAlphaComponent(0.16).cgColor)
            ctx.fill(bounds)
            ctx.setFillColor(palette.pickHighlightStroke.withAlphaComponent(0.85).cgColor)
            ctx.fill(CGRect(x: gutterWidth, y: 0, width: 2.0, height: bounds.height))
        }

        // Gutter background separator
        ctx.setFillColor(palette.chromeBackground.withAlphaComponent(0.35).cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: gutterWidth, height: bounds.height))

        // Crisp left-edge gutter bar marking lines with active comments, edits, or Q&A threads
        if hasCommentMarker {
            let barH = max(8.0, bounds.height * 0.68)
            let barY = (bounds.height - barH) * 0.5
            let barRect = CGRect(x: 2.0, y: barY, width: 3.5, height: barH)
            let barPath = CGPath(roundedRect: barRect, cornerWidth: 1.5, cornerHeight: 1.5, transform: nil)
            ctx.addPath(barPath)
            ctx.setFillColor(palette.pickHighlightStroke.cgColor)
            ctx.fillPath()
        }
        if hasQuestionMarker {
            if hasCommentMarker {
                let dotR: CGFloat = 2.4
                let dotRect = CGRect(x: 7.0, y: bounds.height * 0.5 - dotR, width: dotR * 2, height: dotR * 2)
                ctx.setFillColor(UIColor.systemIndigo.cgColor)
                ctx.fillEllipse(in: dotRect)
            } else {
                let barH = max(8.0, bounds.height * 0.68)
                let barY = (bounds.height - barH) * 0.5
                let barRect = CGRect(x: 2.0, y: barY, width: 3.5, height: barH)
                let barPath = CGPath(roundedRect: barRect, cornerWidth: 1.5, cornerHeight: 1.5, transform: nil)
                ctx.addPath(barPath)
                ctx.setFillColor(UIColor.systemIndigo.cgColor)
                ctx.fillPath()
            }
        }

        // Subtle bottom divider on file headers (stronger on sticky pinned headers)
        if case .fileHeader = row.kind {
            let dividerH: CGFloat = isStickyOverlay ? 1.5 : (1.0 / max(1.0, contentsScale))
            let dividerColor = isStickyOverlay ? palette.border : palette.border.withAlphaComponent(0.65)
            ctx.setFillColor(dividerColor.cgColor)
            ctx.fill(CGRect(x: 0, y: bounds.height - dividerH, width: bounds.width, height: dividerH))
        } else if case .hunkHeader = row.kind, row.contextControl != nil {
            let dividerH: CGFloat = 1.0 / max(1.0, contentsScale)
            ctx.setFillColor(palette.border.withAlphaComponent(0.38).cgColor)
            ctx.fill(CGRect(x: 0, y: 0, width: bounds.width, height: dividerH))
            ctx.fill(CGRect(x: 0, y: bounds.height - dividerH, width: bounds.width, height: dividerH))
        }

        // Crisp vector disclosure chevron in the gutter for collapsible file headers
        if row.disclosure != .none {
            let cx = gutterWidth * 0.5
            let cy = bounds.height * 0.5
            let half: CGFloat = 4.5
            ctx.saveGState()
            ctx.setLineWidth(2.0)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            switch row.disclosure {
            case .expanded:
                ctx.setStrokeColor(palette.typeColor.cgColor)
                ctx.move(to: CGPoint(x: cx - half, y: cy - half * 0.55))
                ctx.addLine(to: CGPoint(x: cx, y: cy + half * 0.55))
                ctx.addLine(to: CGPoint(x: cx + half, y: cy - half * 0.55))
                ctx.strokePath()
            case .collapsed:
                ctx.setStrokeColor(palette.typeColor.withAlphaComponent(0.9).cgColor)
                ctx.move(to: CGPoint(x: cx - half * 0.55, y: cy - half))
                ctx.addLine(to: CGPoint(x: cx + half * 0.55, y: cy))
                ctx.addLine(to: CGPoint(x: cx - half * 0.55, y: cy + half))
                ctx.strokePath()
            case .none:
                break
            }
            ctx.restoreGState()
        } else if let control = row.contextControl {
            // Crisp vector expand chevrons in the gutter for tappable hunk context headers
            let cx = gutterWidth * 0.5
            let cy = bounds.height * 0.5
            ctx.saveGState()
            if control.isLoading {
                ctx.setFillColor(palette.typeColor.withAlphaComponent(0.75).cgColor)
                let r: CGFloat = 1.6
                for dx in [-5.0, 0.0, 5.0] as [CGFloat] {
                    ctx.fillEllipse(in: CGRect(x: cx + dx - r, y: cy - r, width: r * 2, height: r * 2))
                }
            } else {
                let half: CGFloat = 4.0
                ctx.setLineWidth(1.75)
                ctx.setLineCap(.round)
                ctx.setLineJoin(.round)
                ctx.setStrokeColor(palette.typeColor.withAlphaComponent(0.88).cgColor)
                switch control.direction {
                case .up:
                    for yOff in [-2.2, 2.3] as [CGFloat] {
                        let y0 = cy + yOff
                        ctx.move(to: CGPoint(x: cx - half, y: y0 + 1.5))
                        ctx.addLine(to: CGPoint(x: cx, y: y0 - 2.0))
                        ctx.addLine(to: CGPoint(x: cx + half, y: y0 + 1.5))
                    }
                    ctx.strokePath()
                case .down:
                    for yOff in [-2.3, 2.2] as [CGFloat] {
                        let y0 = cy + yOff
                        ctx.move(to: CGPoint(x: cx - half, y: y0 - 1.5))
                        ctx.addLine(to: CGPoint(x: cx, y: y0 + 2.0))
                        ctx.addLine(to: CGPoint(x: cx + half, y: y0 - 1.5))
                    }
                    ctx.strokePath()
                case .both:
                    let yTop = cy - 2.6
                    ctx.move(to: CGPoint(x: cx - half, y: yTop + 1.4))
                    ctx.addLine(to: CGPoint(x: cx, y: yTop - 2.0))
                    ctx.addLine(to: CGPoint(x: cx + half, y: yTop + 1.4))
                    let yBot = cy + 2.6
                    ctx.move(to: CGPoint(x: cx - half, y: yBot - 1.4))
                    ctx.addLine(to: CGPoint(x: cx, y: yBot + 2.0))
                    ctx.addLine(to: CGPoint(x: cx + half, y: yBot - 1.4))
                    ctx.strokePath()
                }
            }
            ctx.restoreGState()
        }

        // Flip text matrix for Core Text in UIKit top-left coordinates.
        ctx.saveGState()
        ctx.textMatrix = .identity
        ctx.translateBy(x: 0, y: bounds.height)
        ctx.scaleBy(x: 1, y: -1)

        let ascent = CTFontGetAscent(font)
        let descent = CTFontGetDescent(font)
        let glyphSpan = ascent + descent
        let baselineY = max(descent + 1.0, (bounds.height - glyphSpan) * 0.5 + descent)

        // Draw line number in gutter
        if let lineNo = row.newNo ?? row.oldNo {
            let numStr = String(lineNo)
            let attrs: [NSAttributedString.Key: Any] = [
                NSAttributedString.Key(kCTFontAttributeName as String): gutterFont,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): palette.gutterText.cgColor,
            ]
            let attr = NSAttributedString(string: numStr, attributes: attrs)
            let line = CTLineCreateWithAttributedString(attr)
            let w = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
            ctx.textPosition = CGPoint(x: max(2, gutterWidth - w - 6), y: baselineY)
            CTLineDraw(line, ctx)
        }

        // Build attributed string with forced LTR writing direction (SPEC.md §2 painter trust)
        let attributed = NSMutableAttributedString(string: row.text)
        let fullRange = NSRange(location: 0, length: attributed.length)
        let paragraph = NSMutableParagraphStyle()
        paragraph.baseWritingDirection = .leftToRight

        let baseColor: UIColor
        switch row.kind {
        case .commitHeader:
            baseColor = palette.typeColor
        case .fileHeader:
            if case .collapsed = row.disclosure {
                baseColor = palette.typeColor.withAlphaComponent(0.78)
            } else {
                baseColor = palette.typeColor
            }
        case .hunkHeader:
            baseColor = palette.textMuted
        default:
            baseColor = palette.textPrimary
        }

        attributed.addAttributes([
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): baseColor.cgColor,
            .paragraphStyle: paragraph,
        ], range: fullRange)

        // Precompute O(N) UnicodeScalar -> UTF-16 offset table matching DisplayMap's ExpandedCell columns.
        let scalarUTF16 = CodeCanvasView.scalarUTF16Offsets(for: row.text)
        let scalarCount = scalarUTF16.count - 1

        // Apply syntax token colors on UTF-16 ranges derived from row.text.unicodeScalars
        if !row.tokens.isEmpty {
            for tok in row.tokens {
                guard tok.startCol >= 0, tok.endCol <= scalarCount, tok.startCol < tok.endCol else { continue }
                let utf16Start = scalarUTF16[tok.startCol]
                let utf16End = scalarUTF16[tok.endCol]
                let nsRange = NSRange(location: utf16Start, length: utf16End - utf16Start)
                if NSMaxRange(nsRange) <= attributed.length {
                    let color = palette.color(forSpanKind: tok.spanKind, nonASCII: tok.hasNonASCII)
                    attributed.addAttribute(
                        NSAttributedString.Key(kCTForegroundColorAttributeName as String),
                        value: color.cgColor,
                        range: nsRange
                    )
                }
            }
        }

        let ctLine = CTLineCreateWithAttributedString(attributed)

        // Right-aligned pill badge on collapsed file headers and expandable hunk context headers
        var headerRightReserved: CGFloat = 0
        let rightPill: (text: String, textColor: UIColor, borderColor: UIColor)?
        if case .fileHeader = row.kind, case let .collapsed(hiddenLines, _) = row.disclosure {
            let badgeText = hiddenLines > 0 ? "collapsed (\(hiddenLines)L)" : "collapsed"
            rightPill = (badgeText, palette.textMuted, palette.border)
        } else if case .hunkHeader = row.kind, let control = row.contextControl {
            let textColor = control.isLoading ? palette.textMuted : palette.typeColor
            let borderColor = control.isLoading ? palette.border : palette.typeColor.withAlphaComponent(0.45)
            rightPill = (control.badgeText, textColor, borderColor)
        } else {
            rightPill = nil
        }

        if let pill = rightPill {
            let badgeAttrs: [NSAttributedString.Key: Any] = [
                NSAttributedString.Key(kCTFontAttributeName as String): gutterFont,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): pill.textColor.cgColor,
            ]
            let badgeAttrStr = NSAttributedString(string: pill.text, attributes: badgeAttrs)
            let badgeCTLine = CTLineCreateWithAttributedString(badgeAttrStr)
            let badgeTextW = CGFloat(CTLineGetTypographicBounds(badgeCTLine, nil, nil, nil))
            let badgePadX: CGFloat = 8.0
            let badgeW = badgeTextW + badgePadX * 2.0
            let gAscent = CTFontGetAscent(gutterFont)
            let gDescent = CTFontGetDescent(gutterFont)
            let badgeH = min(bounds.height - 6.0, max(16.0, gAscent + gDescent + 5.0))
            let rightMargin: CGFloat = 10.0
            let badgeX = bounds.width - rightMargin - badgeW
            let badgeY = (bounds.height - badgeH) * 0.5
            if badgeX > gutterWidth + 32.0 {
                let badgeRect = CGRect(x: badgeX, y: badgeY, width: badgeW, height: badgeH)
                let cornerR = min(badgeRect.width, badgeRect.height) * 0.45
                let pillPath = CGPath(roundedRect: badgeRect, cornerWidth: cornerR, cornerHeight: cornerR, transform: nil)
                ctx.addPath(pillPath)
                ctx.setFillColor(palette.railButtonBackground.cgColor)
                ctx.fillPath()
                ctx.addPath(pillPath)
                ctx.setStrokeColor(pill.borderColor.cgColor)
                ctx.setLineWidth(1.0)
                ctx.strokePath()

                let badgeBaselineY = badgeY + (badgeH - (gAscent + gDescent)) * 0.5 + gDescent
                ctx.textPosition = CGPoint(x: badgeX + badgePadX, y: badgeBaselineY)
                CTLineDraw(badgeCTLine, ctx)
                headerRightReserved = (bounds.width - badgeX) + 8.0
            }
        }

        // Draw picked token highlight & sibling outlines behind text using exact Core Text glyph bounds.
        if !row.tokens.isEmpty && (pickedTokenID != nil || siblingTokenText != nil) {
            let boxBottom = max(1.0, baselineY - descent - 1.5)
            let boxTop = min(bounds.height - 1.0, baselineY + ascent + 1.5)
            let boxHeight = max(4.0, boxTop - boxBottom)
            let hPad: CGFloat = 1.5

            for tok in row.tokens {
                let isPicked = (tok.id == pickedTokenID)
                let isSibling = !isPicked && (siblingTokenText != nil && tok.answerable && tok.text == siblingTokenText)
                guard isPicked || isSibling else { continue }

                let rawX: CGFloat
                let rawW: CGFloat
                if tok.startCol >= 0 && tok.endCol <= scalarCount && tok.startCol < tok.endCol {
                    let x0 = CTLineGetOffsetForStringIndex(ctLine, scalarUTF16[tok.startCol], nil)
                    let x1 = CTLineGetOffsetForStringIndex(ctLine, scalarUTF16[tok.endCol], nil)
                    rawX = gutterWidth + min(x0, x1)
                    rawW = max(cellWidth, abs(x1 - x0))
                } else {
                    rawX = gutterWidth + CGFloat(tok.startCol) * cellWidth
                    rawW = CGFloat(max(1, tok.endCol - tok.startCol)) * cellWidth
                }

                let leftX = max(gutterWidth + 1.0, rawX - hPad)
                let rightX = min(bounds.width - 1.0, rawX + rawW + hPad)
                guard rightX > leftX else { continue }
                let rect = CGRect(x: leftX, y: boxBottom, width: rightX - leftX, height: boxHeight)
                let cornerR = min(3.0, min(rect.width, rect.height) * 0.45)
                let boxPath = CGPath(roundedRect: rect, cornerWidth: cornerR, cornerHeight: cornerR, transform: nil)

                if isPicked {
                    ctx.addPath(boxPath)
                    ctx.setFillColor(palette.pickHighlightFill.cgColor)
                    ctx.fillPath()
                    ctx.addPath(boxPath)
                    ctx.setStrokeColor(palette.pickHighlightStroke.cgColor)
                    ctx.setLineWidth(1.5)
                    ctx.strokePath()
                } else {
                    ctx.addPath(boxPath)
                    ctx.setStrokeColor(palette.siblingOutlineStroke.cgColor)
                    ctx.setLineWidth(1.0)
                    ctx.strokePath()
                }
            }
        }

        if case .fileHeader = row.kind {
            let availW = max(24.0, bounds.width - gutterWidth - headerRightReserved - 8.0)
            let fullW = CGFloat(CTLineGetTypographicBounds(ctLine, nil, nil, nil))
            let drawnLine: CTLine
            if fullW > availW {
                let ellipsisAttr = NSAttributedString(string: "...", attributes: [
                    NSAttributedString.Key(kCTFontAttributeName as String): font,
                    NSAttributedString.Key(kCTForegroundColorAttributeName as String): baseColor.cgColor,
                ])
                let ellipsisLine = CTLineCreateWithAttributedString(ellipsisAttr)
                drawnLine = CTLineCreateTruncatedLine(ctLine, Double(availW), .middle, ellipsisLine) ?? ctLine
            } else {
                drawnLine = ctLine
            }
            ctx.saveGState()
            ctx.clip(to: CGRect(x: gutterWidth, y: 0, width: availW, height: bounds.height))
            ctx.textPosition = CGPoint(x: gutterWidth, y: baselineY)
            CTLineDraw(drawnLine, ctx)
            ctx.restoreGState()
        } else if case .hunkHeader = row.kind {
            let availW = max(24.0, bounds.width - gutterWidth - headerRightReserved - 8.0)
            let fullW = CGFloat(CTLineGetTypographicBounds(ctLine, nil, nil, nil))
            let drawnLine: CTLine
            if fullW > availW {
                let ellipsisAttr = NSAttributedString(string: "...", attributes: [
                    NSAttributedString.Key(kCTFontAttributeName as String): font,
                    NSAttributedString.Key(kCTForegroundColorAttributeName as String): baseColor.cgColor,
                ])
                let ellipsisLine = CTLineCreateWithAttributedString(ellipsisAttr)
                drawnLine = CTLineCreateTruncatedLine(ctLine, Double(availW), .end, ellipsisLine) ?? ctLine
            } else {
                drawnLine = ctLine
            }
            ctx.saveGState()
            ctx.clip(to: CGRect(x: gutterWidth, y: 0, width: availW, height: bounds.height))
            ctx.textPosition = CGPoint(x: gutterWidth, y: baselineY)
            CTLineDraw(drawnLine, ctx)
            ctx.restoreGState()
        } else {
            ctx.textPosition = CGPoint(x: gutterWidth, y: baselineY)
            CTLineDraw(ctLine, ctx)
        }

        ctx.restoreGState()
    }
}

/// Native UIScrollView code painter with recycled opaque Core Text layers, no free zoom, and no UITextInput.
final class CodeCanvasView: UIScrollView, UIScrollViewDelegate, UIGestureRecognizerDelegate {
    weak var canvasDelegate: CodeCanvasDelegate?

    private(set) var displayMap: DisplayMap?
    private var tunables: Tunables = .default
    private var palette: ThemePalette = .molokai
    private var gutterWidth: CGFloat = 44
    private var pickedTokenID: String?
    private var siblingTokenText: String?
    private var commentedRows: Set<Int> = []
    private var questionedRows: Set<Int> = []
    private var selectedRowIndex: Int?

    private var activeLayers: [Int: CodeRowLayer] = [:]
    private var recyclePool: [CodeRowLayer] = []
    private let rowsContainer = UIView()
    private let readingLineLayer = CALayer()
    private let stickyHeaderLayer = CodeRowLayer()
    private var activeStickyHeader: StickyFileHeaderLayout?
    private var stickyHeadersEnabled: Bool = true
    private var showReadingLine: Bool = false
    private var isConfiguring: Bool = false
    private let loupeView = UILabel()

    private var ctFont: CTFont = CodeCanvasView.resolveFont(name: "Iosevka Fixed", size: 15)
    private var ctGutterFont: CTFont = CodeCanvasView.resolveFont(name: "Iosevka Fixed", size: 11)

    // Gesture recognizers & state
    private var tapGesture: TimedTapGestureRecognizer?
    private var loupeGesture: UILongPressGestureRecognizer?
    private var loupeActive = false
    private var cumulativePinchScale: CGFloat = 1.0

    // Frame drop / blank row telemetry counters (Stage 1/2 diagnostics)
    private(set) var lastPickToPaintMs: Double = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        setup()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setup() {
        delegate = self
        backgroundColor = palette.background
        scrollsToTop = false // interaction.md §3: status bar tap to top is off
        contentInsetAdjustmentBehavior = .never
        delaysContentTouches = false
        canCancelContentTouches = true
        alwaysBounceVertical = true
        alwaysBounceHorizontal = false
        showsHorizontalScrollIndicator = false
        minimumZoomScale = 1.0
        maximumZoomScale = 1.0
        bouncesZoom = false
        isDirectionalLockEnabled = true
        accessibilityIdentifier = "revue.codeCanvas"

        addSubview(rowsContainer)
        rowsContainer.isUserInteractionEnabled = false

        readingLineLayer.backgroundColor = palette.readingLineColor.cgColor
        readingLineLayer.isHidden = true
        layer.addSublayer(readingLineLayer)

        stickyHeaderLayer.isStickyOverlay = true
        stickyHeaderLayer.isHidden = true
        layer.addSublayer(stickyHeaderLayer)

        loupeView.isHidden = true
        loupeView.isUserInteractionEnabled = false
        loupeView.textAlignment = .center
        loupeView.layer.cornerRadius = 8
        loupeView.layer.masksToBounds = true
        loupeView.layer.borderWidth = 1.5
        loupeView.layer.borderColor = palette.pickHighlightStroke.cgColor
        loupeView.backgroundColor = palette.paneBackground
        loupeView.textColor = palette.textPrimary
        loupeView.font = UIFont.monospacedSystemFont(ofSize: 20, weight: .medium)
        addSubview(loupeView)

        let tap = TimedTapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        tap.delegate = self
        addGestureRecognizer(tap)
        tapGesture = tap

        let loupe = UILongPressGestureRecognizer(target: self, action: #selector(handleLoupe(_:)))
        loupe.minimumPressDuration = Double(tunables.loupeDelayMs) / 1000.0
        loupe.allowableMovement = 14
        loupe.delegate = self
        addGestureRecognizer(loupe)
        loupeGesture = loupe

        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(handlePinch(_:)))
        pinch.delegate = self
        addGestureRecognizer(pinch)
    }

    func configure(
        map: DisplayMap,
        tunables: Tunables,
        gutterWidth: CGFloat,
        readingLineY: CGFloat,
        pickedToken: RenderToken?,
        commentedRows: Set<Int> = [],
        questionedRows: Set<Int> = [],
        selectedRowIndex: Int? = nil,
        stickyHeadersEnabled: Bool = true,
        showReadingLine: Bool = false,
        targetScrollOffsetY: CGFloat? = nil
    ) {
        let t0 = CACurrentMediaTime()
        isConfiguring = true
        defer { isConfiguring = false }

        let prevCommit = displayMap?.commitSHA
        let prevMetrics = displayMap?.metrics
        let prevRowCount = displayMap?.rows.count
        let prevTotalHeight = displayMap?.totalHeightPt
        let prevCollapsed = displayMap?.collapsedFiles
        let prevFontSize = displayMap?.metrics.fontSizePt
        let prevFontFamily = self.tunables.fontFamily
        let prevTheme = self.tunables.theme
        let prevGutterWidth = self.gutterWidth
        let prevStickyEnabled = self.stickyHeadersEnabled

        self.displayMap = map
        self.tunables = tunables
        self.gutterWidth = gutterWidth
        self.stickyHeadersEnabled = stickyHeadersEnabled
        self.showReadingLine = showReadingLine
        self.palette = ThemePalette.forName(tunables.theme)
        self.backgroundColor = palette.background
        self.readingLineLayer.backgroundColor = palette.readingLineColor.cgColor
        self.readingLineLayer.isHidden = !showReadingLine
        self.loupeGesture?.minimumPressDuration = Double(max(100, tunables.loupeDelayMs)) / 1000.0

        let fontChanged = prevFontSize != map.metrics.fontSizePt || prevFontFamily != tunables.fontFamily
        let themeChanged = prevTheme != tunables.theme
        if fontChanged {
            let codeSize = CGFloat(map.metrics.fontSizePt)
            self.ctFont = Self.resolveFont(name: tunables.fontFamily, size: codeSize)
            self.ctGutterFont = Self.resolveFont(name: tunables.fontFamily, size: Self.gutterFontSize(forCodeSize: codeSize))
        }
        if themeChanged {
            loupeView.layer.borderColor = palette.pickHighlightStroke.cgColor
            loupeView.backgroundColor = palette.paneBackground
            loupeView.textColor = palette.textPrimary
        }

        let newPickedID = pickedToken?.id
        let newSiblingText = (pickedToken?.answerable == true) ? pickedToken?.text : nil
        let commentsChanged = (commentedRows != self.commentedRows)
        let questionsChanged = (questionedRows != self.questionedRows)
        let selectionChanged = (selectedRowIndex != self.selectedRowIndex)
        let highlightChanged = (newPickedID != pickedTokenID) || (newSiblingText != siblingTokenText)
        self.pickedTokenID = newPickedID
        self.siblingTokenText = newSiblingText
        self.commentedRows = commentedRows
        self.questionedRows = questionedRows
        self.selectedRowIndex = selectedRowIndex

        let totalHeight = CGFloat(map.totalHeightPt)
        let targetContentSize = CGSize(width: bounds.width, height: max(bounds.height, totalHeight + 160))
        if abs(contentSize.width - targetContentSize.width) > 0.5 || abs(contentSize.height - targetContentSize.height) > 0.5 {
            contentSize = targetContentSize
        }
        let targetRowsFrame = CGRect(x: 0, y: 0, width: bounds.width, height: contentSize.height)
        if rowsContainer.frame != targetRowsFrame {
            rowsContainer.frame = targetRowsFrame
        }

        if let targetY = targetScrollOffsetY {
            let maxOffsetY = max(0, contentSize.height - bounds.height)
            let clampedY = max(0, min(maxOffsetY, targetY))
            if abs(contentOffset.y - clampedY) > 0.5 || isDecelerating {
                setContentOffset(CGPoint(x: 0, y: clampedY), animated: false)
            }
        }

        let targetReadingFrame = CGRect(x: gutterWidth, y: contentOffset.y + readingLineY, width: max(0, bounds.width - gutterWidth), height: 1.5)
        if readingLineLayer.frame != targetReadingFrame {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            readingLineLayer.frame = targetReadingFrame
            CATransaction.commit()
        }

        if prevCommit != map.commitSHA
            || fontChanged
            || themeChanged
            || prevMetrics != map.metrics
            || prevRowCount != map.rows.count
            || prevTotalHeight != map.totalHeightPt
            || prevCollapsed != map.collapsedFiles
            || prevGutterWidth != gutterWidth {
            clearAllRowLayers()
            stickyHeaderLayer.row = nil
        } else if highlightChanged || commentsChanged || questionsChanged || selectionChanged {
            for (rowIdx, layer) in activeLayers {
                layer.pickedTokenID = pickedTokenID
                layer.siblingTokenText = siblingTokenText
                layer.hasCommentMarker = commentedRows.contains(rowIdx)
                layer.hasQuestionMarker = questionedRows.contains(rowIdx)
                layer.isSelectedLine = (selectedRowIndex == rowIdx)
                layer.setNeedsDisplay()
            }
        }
        if prevStickyEnabled != stickyHeadersEnabled {
            stickyHeaderLayer.row = nil
        }

        layoutVisibleRows()
        if highlightChanged {
            lastPickToPaintMs = (CACurrentMediaTime() - t0) * 1000.0
        }
    }

    func updateLoupe(token: RenderToken?, atContentPoint pt: Point2D?) {
        guard let token, let pt else {
            loupeView.isHidden = true
            return
        }
        loupeView.text = "  \(token.text)  "
        loupeView.sizeToFit()
        let w = max(120, loupeView.bounds.width + 16)
        let h: CGFloat = 40
        let x = max(gutterWidth + 8, min(bounds.width - w - 8, gutterWidth + CGFloat(pt.x) - w * 0.5))
        let y = max(contentOffset.y + 8, CGFloat(pt.y) - h - 42)
        loupeView.frame = CGRect(x: x, y: y, width: w, height: h)
        loupeView.isHidden = false
        bringSubviewToFront(loupeView)
    }

    func updateReadingLine(y: CGFloat) {
        guard showReadingLine else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        readingLineLayer.frame = CGRect(x: gutterWidth, y: contentOffset.y + y, width: max(0, bounds.width - gutterWidth), height: 1.5)
        CATransaction.commit()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if let map = displayMap, bounds.width > 0 {
            let targetHeight = max(bounds.height, CGFloat(map.totalHeightPt) + 160)
            if abs(contentSize.width - bounds.width) > 0.5 || abs(contentSize.height - targetHeight) > 0.5 {
                contentSize = CGSize(width: bounds.width, height: targetHeight)
            }
            let targetRowsFrame = CGRect(x: 0, y: 0, width: bounds.width, height: contentSize.height)
            if rowsContainer.frame != targetRowsFrame {
                rowsContainer.frame = targetRowsFrame
            }
        }
        layoutVisibleRows()
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        layoutVisibleRows()
        if !isConfiguring {
            canvasDelegate?.codeCanvas(self, didScrollTo: Double(contentOffset.y))
        }
    }

    private func clearAllRowLayers() {
        for (_, layer) in activeLayers {
            layer.removeFromSuperlayer()
            recyclePool.append(layer)
        }
        activeLayers.removeAll()
    }

    private func layoutVisibleRows() {
        guard let map = displayMap, bounds.height > 0 else { return }
        let overscan: Double = 220
        let minY = Double(contentOffset.y) - overscan
        let maxY = Double(contentOffset.y + bounds.height) + overscan
        let visible = map.visibleRowRange(minY: minY, maxY: maxY)

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        // Recycle out-of-range rows
        for (idx, layer) in activeLayers where !visible.contains(idx) {
            layer.removeFromSuperlayer()
            recyclePool.append(layer)
            activeLayers.removeValue(forKey: idx)
        }

        let scale = max(1.0, traitCollection.displayScale)
        for idx in visible {
            let row = map.rows[idx]
            let frame = CGRect(x: 0, y: CGFloat(map.rowTopY(idx)), width: bounds.width, height: CGFloat(row.heightPt))
            if let existing = activeLayers[idx] {
                let wantComment = commentedRows.contains(idx)
                let wantQuestion = questionedRows.contains(idx)
                let wantSelected = (selectedRowIndex == idx)
                if existing.frame != frame || existing.row != row || existing.hasCommentMarker != wantComment || existing.hasQuestionMarker != wantQuestion || existing.isSelectedLine != wantSelected {
                    existing.contentsScale = scale
                    existing.frame = frame
                    existing.row = row
                    existing.gutterWidth = gutterWidth
                    existing.cellWidth = CGFloat(map.metrics.cellWidthPt)
                    existing.font = ctFont
                    existing.gutterFont = ctGutterFont
                    existing.palette = palette
                    existing.pickedTokenID = pickedTokenID
                    existing.siblingTokenText = siblingTokenText
                    existing.hasCommentMarker = wantComment
                    existing.hasQuestionMarker = wantQuestion
                    existing.isSelectedLine = wantSelected
                    existing.setNeedsDisplay()
                }
                continue
            }
            let layer = recyclePool.popLast() ?? CodeRowLayer()
            layer.contentsScale = scale
            layer.frame = frame
            layer.row = row
            layer.gutterWidth = gutterWidth
            layer.cellWidth = CGFloat(map.metrics.cellWidthPt)
            layer.font = ctFont
            layer.gutterFont = ctGutterFont
            layer.palette = palette
            layer.pickedTokenID = pickedTokenID
            layer.siblingTokenText = siblingTokenText
            layer.hasCommentMarker = commentedRows.contains(idx)
            layer.hasQuestionMarker = questionedRows.contains(idx)
            layer.isSelectedLine = (selectedRowIndex == idx)
            layer.isStickyOverlay = false
            rowsContainer.layer.addSublayer(layer)
            layer.setNeedsDisplay()
            activeLayers[idx] = layer
        }

        updateStickyHeaderLayer(scale: scale)
        CATransaction.commit()
    }

    private func updateStickyHeaderLayer(scale: CGFloat) {
        guard stickyHeadersEnabled,
              let map = displayMap,
              bounds.width > 0,
              bounds.height > 0,
              let sticky = map.stickyFileHeader(forScrollY: Double(contentOffset.y)),
              sticky.rowIndex >= 0 && sticky.rowIndex < map.rows.count else {
            activeStickyHeader = nil
            stickyHeaderLayer.isHidden = true
            return
        }

        activeStickyHeader = sticky
        let row = map.rows[sticky.rowIndex]
        let frame = CGRect(x: 0, y: CGFloat(sticky.topY), width: bounds.width, height: CGFloat(sticky.heightPt))
        let needsRedraw = stickyHeaderLayer.isHidden
            || stickyHeaderLayer.row != row
            || abs(stickyHeaderLayer.bounds.width - frame.width) > 0.5
            || abs(stickyHeaderLayer.bounds.height - frame.height) > 0.5
            || stickyHeaderLayer.gutterWidth != gutterWidth
            || stickyHeaderLayer.contentsScale != scale

        stickyHeaderLayer.isHidden = false
        stickyHeaderLayer.frame = frame
        if needsRedraw {
            stickyHeaderLayer.contentsScale = scale
            stickyHeaderLayer.row = row
            stickyHeaderLayer.gutterWidth = gutterWidth
            stickyHeaderLayer.cellWidth = CGFloat(map.metrics.cellWidthPt)
            stickyHeaderLayer.font = ctFont
            stickyHeaderLayer.gutterFont = ctGutterFont
            stickyHeaderLayer.palette = palette
            stickyHeaderLayer.pickedTokenID = nil
            stickyHeaderLayer.siblingTokenText = nil
            stickyHeaderLayer.isStickyOverlay = true
            stickyHeaderLayer.setNeedsDisplay()
        }
    }

    /// Maps a point in CodeCanvasView's content space to DisplayMap's code-column cell space.
    /// Pure ASCII rows use direct O(1) subtraction; rows with non-ASCII / wide glyphs invert Core Text's
    /// actual layout so taps land on the exact drawn token.
    private func codePoint(forCanvasLocation loc: CGPoint) -> Point2D {
        let rawCodeX = max(0, Double(loc.x - gutterWidth))
        let y = Double(loc.y)
        guard let map = displayMap,
              let rowIdx = map.rowIndex(atY: y),
              rowIdx >= 0 && rowIdx < map.rows.count else {
            return Point2D(x: rawCodeX, y: y)
        }
        let row = map.rows[rowIdx]
        if row.text.utf8.allSatisfy({ $0 < 0x80 }) {
            return Point2D(x: rawCodeX, y: y)
        }

        let paragraph = NSMutableParagraphStyle()
        paragraph.baseWritingDirection = .leftToRight
        let attributed = NSAttributedString(string: row.text, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): ctFont,
            .paragraphStyle: paragraph,
        ])
        let ctLine = CTLineCreateWithAttributedString(attributed)
        let scalarUTF16 = Self.scalarUTF16Offsets(for: row.text)
        let totalScalars = scalarUTF16.count - 1
        let lineEndX = Double(CTLineGetOffsetForStringIndex(ctLine, scalarUTF16[totalScalars], nil))
        if totalScalars == 0 || rawCodeX >= lineEndX {
            return Point2D(x: Double(totalScalars) * map.metrics.cellWidthPt + (rawCodeX - lineEndX), y: y)
        }

        let utf16Idx = CTLineGetStringIndexForPosition(ctLine, CGPoint(x: CGFloat(rawCodeX), y: 0))
        if utf16Idx >= 0 {
            var scalarIdx = 0
            while scalarIdx + 1 < scalarUTF16.count && scalarUTF16[scalarIdx + 1] <= utf16Idx {
                scalarIdx += 1
            }
            // CTLineGetStringIndexForPosition snaps to the nearest caret boundary (so the right half
            // of scalar k reports k + 1). Step back one scalar when rawCodeX falls inside scalar k.
            if scalarIdx == totalScalars {
                scalarIdx = totalScalars - 1
            } else if scalarIdx > 0 {
                let curX0 = Double(CTLineGetOffsetForStringIndex(ctLine, scalarUTF16[scalarIdx], nil))
                let curX1 = Double(CTLineGetOffsetForStringIndex(ctLine, scalarUTF16[scalarIdx + 1], nil))
                let prevX0 = Double(CTLineGetOffsetForStringIndex(ctLine, scalarUTF16[scalarIdx - 1], nil))
                let inCur = rawCodeX >= min(curX0, curX1) && rawCodeX <= max(curX0, curX1)
                let inPrev = rawCodeX >= min(prevX0, curX0) && rawCodeX <= max(prevX0, curX0)
                if !inCur && inPrev {
                    scalarIdx -= 1
                }
            }
            let xStart = Double(CTLineGetOffsetForStringIndex(ctLine, scalarUTF16[scalarIdx], nil))
            let xEnd = Double(CTLineGetOffsetForStringIndex(ctLine, scalarUTF16[scalarIdx + 1], nil))
            let lo = min(xStart, xEnd)
            let hi = max(xStart, xEnd)
            let span = max(0.001, hi - lo)
            let frac = max(0.0, min(1.0, (rawCodeX - lo) / span))
            let mappedX = (Double(scalarIdx) + frac) * map.metrics.cellWidthPt
            return Point2D(x: mappedX, y: y)
        }

        return Point2D(x: rawCodeX, y: y)
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        if gestureRecognizer === loupeGesture {
            let loc = touch.location(in: self)
            if !stickyHeaderLayer.isHidden && stickyHeaderLayer.frame.contains(loc) {
                return false
            }
            if let map = displayMap,
               let rowIdx = map.exactRowIndex(atY: Double(loc.y)) {
                switch map.rows[rowIdx].kind {
                case .fileHeader, .hunkHeader, .commitHeader, .commitBody:
                    return false
                default:
                    break
                }
            }
        }
        return true
    }

    @objc private func handleTap(_ gr: UITapGestureRecognizer) {
        guard gr.state == .ended, let map = displayMap else { return }
        let loc = gr.location(in: self)
        let pressMs = (gr as? TimedTapGestureRecognizer)?.lastPressDurationMs ?? 0

        if let sticky = activeStickyHeader,
           !stickyHeaderLayer.isHidden,
           stickyHeaderLayer.frame.contains(loc) {
            canvasDelegate?.codeCanvas(self, didTapFileHeader: sticky.fileIndex, pressDurationMs: pressMs)
            return
        }

        if let rowIdx = map.exactRowIndex(atY: Double(loc.y)) {
            let row = map.rows[rowIdx]
            if case let .fileHeader(fileIndex) = row.kind, row.disclosure != .none {
                canvasDelegate?.codeCanvas(self, didTapFileHeader: fileIndex, pressDurationMs: pressMs)
                return
            }
            if case .hunkHeader = row.kind {
                if let control = row.contextControl {
                    canvasDelegate?.codeCanvas(self, didTapHunkContext: control.target, pressDurationMs: pressMs)
                } else {
                    let point = codePoint(forCanvasLocation: loc)
                    canvasDelegate?.codeCanvas(self, didTapCodeAt: point, pressDurationMs: pressMs)
                }
                return
            }
        }

        if loc.x < gutterWidth {
            if let rowIdx = map.exactRowIndex(atY: Double(loc.y)) {
                let row = map.rows[rowIdx]
                let lineNo = row.newNo ?? row.oldNo ?? row.commitMessageLine ?? row.tokens.first?.lineNo ?? 0
                canvasDelegate?.codeCanvas(self, didTapGutterRow: rowIdx, lineNo: lineNo, pressDurationMs: pressMs)
            }
            return
        }

        let point = codePoint(forCanvasLocation: loc)
        canvasDelegate?.codeCanvas(self, didTapCodeAt: point, pressDurationMs: pressMs)
    }

    @objc private func handleLoupe(_ gr: UILongPressGestureRecognizer) {
        let loc = gr.location(in: self)
        if gr.state == .began {
            if !stickyHeaderLayer.isHidden && stickyHeaderLayer.frame.contains(loc) {
                return
            }
            if let map = displayMap,
               let rowIdx = map.exactRowIndex(atY: Double(loc.y)) {
                switch map.rows[rowIdx].kind {
                case .fileHeader, .hunkHeader, .commitHeader, .commitBody:
                    return
                default:
                    break
                }
            }
        }
        let point = codePoint(forCanvasLocation: loc)
        switch gr.state {
        case .began:
            loupeActive = true
            canvasDelegate?.codeCanvas(self, didStartLoupeAt: point)
        case .changed:
            if loupeActive {
                canvasDelegate?.codeCanvas(self, didMoveLoupeTo: point)
            }
        case .ended:
            if loupeActive {
                loupeActive = false
                canvasDelegate?.codeCanvas(self, didEndLoupeAt: point)
            }
        case .cancelled, .failed:
            if loupeActive {
                loupeActive = false
                canvasDelegate?.codeCanvasDidCancelLoupe(self)
            }
        default:
            break
        }
    }

    @objc private func handlePinch(_ gr: UIPinchGestureRecognizer) {
        switch gr.state {
        case .began:
            cumulativePinchScale = 1.0
        case .changed:
            cumulativePinchScale *= gr.scale
            gr.scale = 1.0
            if cumulativePinchScale >= 1.15 {
                cumulativePinchScale = 1.0
                canvasDelegate?.codeCanvas(self, didPinchStep: 1)
            } else if cumulativePinchScale <= 0.87 {
                cumulativePinchScale = 1.0
                canvasDelegate?.codeCanvas(self, didPinchStep: -1)
            }
        default:
            break
        }
    }

    nonisolated static func gutterFontSize(forCodeSize codeSize: CGFloat) -> CGFloat {
        max(7, min(14, min(codeSize - 1, (codeSize * 0.73).rounded())))
    }

    nonisolated static func resolveFont(name: String, size: CGFloat) -> CTFont {
        let desc = CTFontDescriptorCreateWithNameAndSize(name as CFString, size)
        let candidate = CTFontCreateWithFontDescriptor(desc, size, nil)
        let family = CTFontCopyFamilyName(candidate) as String
        if let firstWord = name.split(separator: " ").first,
           family.localizedCaseInsensitiveContains(firstWord) {
            return candidate
        }
        return CTFontCreateUIFontForLanguage(.userFixedPitch, size, nil)
            ?? CTFontCreateWithName("Menlo" as CFString, size, nil)
    }

    nonisolated static func scalarUTF16Offsets(for text: String) -> [Int] {
        let scalars = text.unicodeScalars
        var offsets: [Int] = []
        offsets.reserveCapacity(scalars.count + 1)
        var utf16Pos = 0
        offsets.append(0)
        for sc in scalars {
            utf16Pos += sc.utf16.count
            offsets.append(utf16Pos)
        }
        return offsets
    }

    nonisolated static func measuredCellWidth(fontName: String, size: CGFloat) -> Double {
        let font = resolveFont(name: fontName, size: size)
        let sampleStr = "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ_."
        let sample = NSAttributedString(string: sampleStr, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
        ])
        let line = CTLineCreateWithAttributedString(sample)
        let endOffset = Double(CTLineGetOffsetForStringIndex(line, sampleStr.utf16.count, nil))
        if endOffset > 0 {
            return endOffset / Double(sampleStr.count)
        }
        let width = CTLineGetTypographicBounds(line, nil, nil, nil)
        if width > 0 {
            return width / Double(sampleStr.count)
        }
        return Double(size) * 0.6
    }
}
