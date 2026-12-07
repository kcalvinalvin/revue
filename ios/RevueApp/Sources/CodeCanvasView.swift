import CoreText
import RevueCore
import UIKit

@MainActor
protocol CodeCanvasDelegate: AnyObject {
    func codeCanvas(_ canvas: CodeCanvasView, didTapCodeAt contentPoint: Point2D, pressDurationMs: Int)
    func codeCanvas(_ canvas: CodeCanvasView, didTapGutterRow rowIndex: Int, lineNo: Int, pressDurationMs: Int)
    func codeCanvas(_ canvas: CodeCanvasView, didStartLoupeAt contentPoint: Point2D)
    func codeCanvas(_ canvas: CodeCanvasView, didMoveLoupeTo contentPoint: Point2D)
    func codeCanvas(_ canvas: CodeCanvasView, didEndLoupeAt contentPoint: Point2D)
    func codeCanvas(_ canvas: CodeCanvasView, didPinchStep deltaSteps: Int)
    func codeCanvas(_ canvas: CodeCanvasView, didScrollTo offsetY: Double)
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
            bg = palette.headerBackground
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

        // Gutter background separator
        ctx.setFillColor(palette.chromeBackground.withAlphaComponent(0.35).cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: gutterWidth, height: bounds.height))

        // Flip text matrix for Core Text in UIKit top-left coordinates.
        ctx.saveGState()
        ctx.textMatrix = .identity
        ctx.translateBy(x: 0, y: bounds.height)
        ctx.scaleBy(x: 1, y: -1)

        let baselineY = max(4, (bounds.height - CTFontGetSize(font)) * 0.5 + 2)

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

        // Draw picked token highlight & sibling outlines behind text
        if !row.tokens.isEmpty {
            for tok in row.tokens {
                let x = gutterWidth + CGFloat(tok.startCol) * cellWidth
                let w = CGFloat(max(1, tok.endCol - tok.startCol)) * cellWidth
                let rect = CGRect(x: x - 1, y: 2, width: w + 2, height: bounds.height - 4)
                if tok.id == pickedTokenID {
                    ctx.setFillColor(palette.pickHighlightFill.cgColor)
                    ctx.fill(rect)
                    ctx.setStrokeColor(palette.pickHighlightStroke.cgColor)
                    ctx.setLineWidth(1.5)
                    ctx.stroke(rect)
                } else if let sib = siblingTokenText, tok.answerable && tok.text == sib {
                    ctx.setStrokeColor(palette.siblingOutlineStroke.cgColor)
                    ctx.setLineWidth(1.0)
                    ctx.stroke(rect)
                }
            }
        }

        // Build attributed string with forced LTR writing direction (SPEC.md §2 painter trust)
        let attributed = NSMutableAttributedString(string: row.text)
        let fullRange = NSRange(location: 0, length: attributed.length)
        let paragraph = NSMutableParagraphStyle()
        paragraph.baseWritingDirection = .leftToRight

        let baseColor: UIColor
        switch row.kind {
        case .commitHeader, .fileHeader: baseColor = palette.typeColor
        case .hunkHeader: baseColor = palette.textMuted
        default: baseColor = palette.textPrimary
        }

        attributed.addAttributes([
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): baseColor.cgColor,
            .paragraphStyle: paragraph,
        ], range: fullRange)

        // Apply syntax token colors on UTF-16 ranges derived from row.text
        if !row.tokens.isEmpty {
            let chars = Array(row.text)
            for tok in row.tokens {
                guard tok.startCol >= 0, tok.endCol <= chars.count, tok.startCol < tok.endCol else { continue }
                let prefixUTF16 = String(chars[0..<tok.startCol]).utf16.count
                let lenUTF16 = String(chars[tok.startCol..<tok.endCol]).utf16.count
                let nsRange = NSRange(location: prefixUTF16, length: lenUTF16)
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
        ctx.textPosition = CGPoint(x: gutterWidth, y: baselineY)
        CTLineDraw(ctLine, ctx)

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

    private var activeLayers: [Int: CodeRowLayer] = [:]
    private var recyclePool: [CodeRowLayer] = []
    private let rowsContainer = UIView()
    private let readingLineLayer = CALayer()
    private let loupeView = UILabel()

    private var ctFont: CTFont = CodeCanvasView.resolveFont(name: "Iosevka Fixed", size: 15)
    private var ctGutterFont: CTFont = CodeCanvasView.resolveFont(name: "Iosevka Fixed", size: 11)

    // Touch tracking for press-duration rest rule & loupe
    private var touchDownTimestamp: CFTimeInterval = 0
    private var touchDownPoint: CGPoint = .zero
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
        layer.addSublayer(readingLineLayer)

        loupeView.isHidden = true
        loupeView.textAlignment = .center
        loupeView.layer.cornerRadius = 8
        loupeView.layer.masksToBounds = true
        loupeView.layer.borderWidth = 1.5
        loupeView.layer.borderColor = palette.pickHighlightStroke.cgColor
        loupeView.backgroundColor = palette.paneBackground
        loupeView.textColor = palette.textPrimary
        loupeView.font = UIFont.monospacedSystemFont(ofSize: 20, weight: .medium)
        addSubview(loupeView)

        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        tap.delegate = self
        addGestureRecognizer(tap)

        let loupe = UILongPressGestureRecognizer(target: self, action: #selector(handleLoupe(_:)))
        loupe.minimumPressDuration = Double(tunables.loupeDelayMs) / 1000.0
        loupe.allowableMovement = 14
        loupe.delegate = self
        addGestureRecognizer(loupe)

        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(handlePinch(_:)))
        pinch.delegate = self
        addGestureRecognizer(pinch)
    }

    func configure(
        map: DisplayMap,
        tunables: Tunables,
        gutterWidth: CGFloat,
        readingLineY: CGFloat,
        pickedToken: RenderToken?
    ) {
        let t0 = CACurrentMediaTime()
        let prevCommit = displayMap?.commitSHA
        let prevFontSize = displayMap?.metrics.fontSizePt
        let prevFontFamily = self.tunables.fontFamily
        let prevTheme = self.tunables.theme
        let prevCellWidth = displayMap?.metrics.cellWidthPt
        let prevGutterWidth = self.gutterWidth

        self.displayMap = map
        self.tunables = tunables
        self.gutterWidth = gutterWidth
        self.palette = ThemePalette.forName(tunables.theme)
        self.backgroundColor = palette.background
        self.readingLineLayer.backgroundColor = palette.readingLineColor.cgColor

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
        let highlightChanged = (newPickedID != pickedTokenID) || (newSiblingText != siblingTokenText)
        self.pickedTokenID = newPickedID
        self.siblingTokenText = newSiblingText

        let totalHeight = CGFloat(map.totalHeightPt)
        contentSize = CGSize(width: bounds.width, height: max(bounds.height, totalHeight + 160))
        rowsContainer.frame = CGRect(x: 0, y: 0, width: bounds.width, height: contentSize.height)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        readingLineLayer.frame = CGRect(x: gutterWidth, y: contentOffset.y + readingLineY, width: max(0, bounds.width - gutterWidth), height: 1.5)
        CATransaction.commit()

        if prevCommit != map.commitSHA
            || fontChanged
            || themeChanged
            || prevCellWidth != map.metrics.cellWidthPt
            || prevGutterWidth != gutterWidth {
            clearAllRowLayers()
        } else if highlightChanged {
            for (_, layer) in activeLayers {
                layer.pickedTokenID = pickedTokenID
                layer.siblingTokenText = siblingTokenText
                layer.setNeedsDisplay()
            }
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
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        readingLineLayer.frame = CGRect(x: gutterWidth, y: contentOffset.y + y, width: max(0, bounds.width - gutterWidth), height: 1.5)
        CATransaction.commit()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        layoutVisibleRows()
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        layoutVisibleRows()
        canvasDelegate?.codeCanvas(self, didScrollTo: Double(contentOffset.y))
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
                if existing.frame != frame {
                    existing.frame = frame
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
            rowsContainer.layer.addSublayer(layer)
            layer.setNeedsDisplay()
            activeLayers[idx] = layer
        }

        CATransaction.commit()
    }

    // Track touch-down time for rest-rule press duration measurement
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        if let first = touches.first {
            touchDownTimestamp = CACurrentMediaTime()
            touchDownPoint = first.location(in: self)
        }
        super.touchesBegan(touches, with: event)
    }

    @objc private func handleTap(_ gr: UITapGestureRecognizer) {
        guard gr.state == .ended, let map = displayMap else { return }
        let loc = gr.location(in: self)
        let pressMs = max(0, Int((CACurrentMediaTime() - touchDownTimestamp) * 1000.0))

        if loc.x < gutterWidth {
            if let rowIdx = map.rowIndex(atY: Double(loc.y)) {
                let row = map.rows[rowIdx]
                let lineNo = row.newNo ?? row.oldNo ?? 0
                canvasDelegate?.codeCanvas(self, didTapGutterRow: rowIdx, lineNo: lineNo, pressDurationMs: pressMs)
            }
            return
        }

        let codePoint = Point2D(x: Double(loc.x - gutterWidth), y: Double(loc.y))
        canvasDelegate?.codeCanvas(self, didTapCodeAt: codePoint, pressDurationMs: pressMs)
    }

    @objc private func handleLoupe(_ gr: UILongPressGestureRecognizer) {
        let loc = gr.location(in: self)
        let codePoint = Point2D(x: max(0, Double(loc.x - gutterWidth)), y: Double(loc.y))
        switch gr.state {
        case .began:
            loupeActive = true
            canvasDelegate?.codeCanvas(self, didStartLoupeAt: codePoint)
        case .changed:
            if loupeActive {
                canvasDelegate?.codeCanvas(self, didMoveLoupeTo: codePoint)
            }
        case .ended, .cancelled, .failed:
            if loupeActive {
                loupeActive = false
                canvasDelegate?.codeCanvas(self, didEndLoupeAt: codePoint)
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

    nonisolated static func measuredCellWidth(fontName: String, size: CGFloat) -> Double {
        let font = resolveFont(name: fontName, size: size)
        let sample = NSAttributedString(string: "0000000000", attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
        ])
        let line = CTLineCreateWithAttributedString(sample)
        let width = CTLineGetTypographicBounds(line, nil, nil, nil)
        if width > 0 {
            return width / 10.0
        }
        return Double(size) * 0.6
    }
}
