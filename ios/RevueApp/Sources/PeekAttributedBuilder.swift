import CoreText
import RevueCore
import UIKit

/// Converts a platform-independent `PeekDocument` into a theme-colored `NSAttributedString`
/// for the iOS peek pane (`UITextView`) and header button.
@MainActor
enum PeekAttributedBuilder {
    static func build(
        document: PeekDocument,
        palette: ThemePalette,
        fontFamily: String,
        typography: PeekTypographyMetrics
    ) -> NSAttributedString {
        let bodySize = CGFloat(typography.bodyFontSizePt)
        let regularFont = resolveMonospaceFont(family: fontFamily, size: bodySize, bold: false)
        let boldFont = resolveMonospaceFont(family: fontFamily, size: bodySize, bold: true)

        let proseParagraph = NSMutableParagraphStyle()
        proseParagraph.baseWritingDirection = .leftToRight
        proseParagraph.lineSpacing = CGFloat(typography.proseLineSpacingPt)
        proseParagraph.lineBreakMode = .byWordWrapping

        let codeParagraph = NSMutableParagraphStyle()
        codeParagraph.baseWritingDirection = .leftToRight
        codeParagraph.lineSpacing = CGFloat(typography.codeLineSpacingPt)
        codeParagraph.lineBreakMode = .byCharWrapping

        let result = NSMutableAttributedString()

        for (lineIdx, line) in document.lines.enumerated() {
            let paragraph = line.isCodeLine ? codeParagraph : proseParagraph
            let lineStart = result.length

            if line.runs.isEmpty {
                // Preserve blank paragraph spacing when not the final line.
                if lineIdx + 1 < document.lines.count {
                    result.append(NSAttributedString(string: "\n", attributes: [
                        .font: regularFont,
                        .foregroundColor: palette.textPrimary,
                        .paragraphStyle: proseParagraph,
                    ]))
                }
                continue
            }

            for run in line.runs {
                var attrs: [NSAttributedString.Key: Any] = [
                    .paragraphStyle: paragraph,
                ]
                switch run.style {
                case .plain:
                    attrs[.font] = regularFont
                    attrs[.foregroundColor] = palette.textPrimary
                case .muted:
                    attrs[.font] = regularFont
                    attrs[.foregroundColor] = palette.textMuted
                case .heading:
                    attrs[.font] = boldFont
                    attrs[.foregroundColor] = palette.typeColor
                case .divider:
                    attrs[.font] = regularFont
                    attrs[.foregroundColor] = palette.border
                case .sectionHeader:
                    attrs[.font] = boldFont
                    attrs[.foregroundColor] = palette.typeColor
                case let .gutterNumber(highlighted):
                    attrs[.font] = highlighted ? boldFont : regularFont
                    attrs[.foregroundColor] = highlighted ? palette.pickHighlightStroke : palette.gutterText
                case .inlineCode:
                    attrs[.font] = regularFont
                    attrs[.foregroundColor] = palette.stringColor
                    attrs[.backgroundColor] = palette.chromeBackground.withAlphaComponent(0.7)
                case .markdownLink:
                    attrs[.font] = regularFont
                    attrs[.foregroundColor] = palette.typeColor
                case .bold:
                    attrs[.font] = boldFont
                    attrs[.foregroundColor] = palette.textPrimary
                case let .syntax(kind, nonASCII):
                    attrs[.font] = regularFont
                    attrs[.foregroundColor] = palette.color(forSpanKind: kind, nonASCII: nonASCII)
                }
                result.append(NSAttributedString(string: run.text, attributes: attrs))
            }

            if line.isHighlightedLine {
                let lineLen = result.length - lineStart
                if lineLen > 0 {
                    result.addAttribute(
                        .backgroundColor,
                        value: palette.pickHighlightFill.withAlphaComponent(0.16),
                        range: NSRange(location: lineStart, length: lineLen)
                    )
                }
            }

            if lineIdx + 1 < document.lines.count {
                result.append(NSAttributedString(string: "\n", attributes: [
                    .font: regularFont,
                    .paragraphStyle: paragraph,
                ]))
            }
        }

        return result
    }

    static func tokenHeaderTitle(
        token: RenderToken,
        palette: ThemePalette,
        fontFamily: String,
        typography: PeekTypographyMetrics
    ) -> NSAttributedString {
        let nameFont = resolveMonospaceFont(family: fontFamily, size: CGFloat(typography.headerTitleFontSizePt), bold: true)
        let kindFont = resolveMonospaceFont(family: fontFamily, size: CGFloat(typography.headerMetaFontSizePt), bold: false)
        let nameColor = palette.color(forSpanKind: token.spanKind, nonASCII: token.hasNonASCII)

        let out = NSMutableAttributedString(string: token.text, attributes: [
            .font: nameFont,
            .foregroundColor: nameColor,
        ])
        out.append(NSAttributedString(string: "  (\(token.spanKind))", attributes: [
            .font: kindFont,
            .foregroundColor: palette.textMuted,
        ]))
        return out
    }

    static func referenceHeaderTitle(
        index: Int,
        total: Int,
        path: String,
        line: Int,
        palette: ThemePalette,
        fontFamily: String,
        typography: PeekTypographyMetrics
    ) -> NSAttributedString {
        let prefixFont = resolveMonospaceFont(family: fontFamily, size: CGFloat(typography.referencePrefixFontSizePt), bold: false)
        let pathFont = resolveMonospaceFont(family: fontFamily, size: CGFloat(typography.referencePathFontSizePt), bold: true)

        let out = NSMutableAttributedString(string: "refs \(index + 1)/\(total) • ", attributes: [
            .font: prefixFont,
            .foregroundColor: palette.textMuted,
        ])
        out.append(NSAttributedString(string: "\(path):\(line)", attributes: [
            .font: pathFont,
            .foregroundColor: palette.typeColor,
        ]))
        return out
    }

    static func plainHeaderTitle(
        _ title: String,
        palette: ThemePalette,
        fontFamily: String,
        typography: PeekTypographyMetrics
    ) -> NSAttributedString {
        let font = resolveMonospaceFont(family: fontFamily, size: CGFloat(typography.headerTitleFontSizePt), bold: true)
        return NSAttributedString(string: title, attributes: [
            .font: font,
            .foregroundColor: palette.textPrimary,
        ])
    }

    static func sourceFont(
        fontFamily: String,
        typography: PeekTypographyMetrics
    ) -> UIFont {
        resolveMonospaceFont(family: fontFamily, size: CGFloat(typography.sourceFontSizePt), bold: false)
    }

    private static func resolveMonospaceFont(family: String, size: CGFloat, bold: Bool) -> UIFont {
        let resolved = CodeCanvasView.resolveFont(name: family, size: size) as UIFont
        if bold {
            if let boldDesc = resolved.fontDescriptor.withSymbolicTraits(
                resolved.fontDescriptor.symbolicTraits.union(.traitBold)
            ) {
                return UIFont(descriptor: boldDesc, size: size)
            }
            return UIFont.monospacedSystemFont(ofSize: size, weight: .semibold)
        }
        return resolved
    }
}
