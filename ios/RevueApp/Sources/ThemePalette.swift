import UIKit

struct ThemePalette: Sendable {
    let background: UIColor
    let chromeBackground: UIColor
    let railButtonBackground: UIColor
    let paneBackground: UIColor
    let border: UIColor
    let textPrimary: UIColor
    let textMuted: UIColor
    let gutterText: UIColor
    let addBackground: UIColor
    let delBackground: UIColor
    let headerBackground: UIColor
    let collapsedHeaderBackground: UIColor
    let hunkBackground: UIColor
    let readingLineColor: UIColor
    let pickHighlightFill: UIColor
    let pickHighlightStroke: UIColor
    let siblingOutlineStroke: UIColor

    // Syntax colors
    let keyword: UIColor
    let typeColor: UIColor
    let funcColor: UIColor
    let identColor: UIColor
    let stringColor: UIColor
    let numberColor: UIColor
    let commentColor: UIColor
    let operatorColor: UIColor
    let punctColor: UIColor
    let bidiEscapeColor: UIColor
    let nonASCIITint: UIColor

    func color(forSpanKind kind: String, nonASCII: Bool) -> UIColor {
        if kind == "bidi_escape" { return bidiEscapeColor }
        if nonASCII { return nonASCIITint }
        switch kind {
        case "keyword": return keyword
        case "type": return typeColor
        case "func": return funcColor
        case "ident": return identColor
        case "string": return stringColor
        case "number": return numberColor
        case "comment": return commentColor
        case "operator": return operatorColor
        case "punct": return punctColor
        default: return textPrimary
        }
    }

    static func forName(_ name: String) -> ThemePalette {
        name.lowercased() == "light" ? .light : .molokai
    }

    static let molokai = ThemePalette(
        background: UIColor(red: 0.11, green: 0.12, blue: 0.11, alpha: 1.0),
        chromeBackground: UIColor(red: 0.08, green: 0.09, blue: 0.08, alpha: 1.0),
        railButtonBackground: UIColor(red: 0.16, green: 0.17, blue: 0.16, alpha: 1.0),
        paneBackground: UIColor(red: 0.14, green: 0.15, blue: 0.14, alpha: 1.0),
        border: UIColor(red: 0.28, green: 0.29, blue: 0.26, alpha: 1.0),
        textPrimary: UIColor(red: 0.97, green: 0.97, blue: 0.95, alpha: 1.0),
        textMuted: UIColor(red: 0.56, green: 0.56, blue: 0.50, alpha: 1.0),
        gutterText: UIColor(red: 0.48, green: 0.48, blue: 0.44, alpha: 1.0),
        addBackground: UIColor(red: 0.10, green: 0.21, blue: 0.12, alpha: 1.0),
        delBackground: UIColor(red: 0.25, green: 0.11, blue: 0.12, alpha: 1.0),
        headerBackground: UIColor(red: 0.16, green: 0.18, blue: 0.21, alpha: 1.0),
        collapsedHeaderBackground: UIColor(red: 0.13, green: 0.14, blue: 0.16, alpha: 1.0),
        hunkBackground: UIColor(red: 0.14, green: 0.15, blue: 0.18, alpha: 1.0),
        readingLineColor: UIColor(red: 0.90, green: 0.86, blue: 0.45, alpha: 0.35),
        pickHighlightFill: UIColor(red: 0.40, green: 0.85, blue: 0.94, alpha: 0.25),
        pickHighlightStroke: UIColor(red: 0.40, green: 0.85, blue: 0.94, alpha: 0.95),
        siblingOutlineStroke: UIColor(red: 0.90, green: 0.86, blue: 0.45, alpha: 0.65),
        keyword: UIColor(red: 0.98, green: 0.15, blue: 0.45, alpha: 1.0),
        typeColor: UIColor(red: 0.40, green: 0.85, blue: 0.94, alpha: 1.0),
        funcColor: UIColor(red: 0.65, green: 0.89, blue: 0.18, alpha: 1.0),
        identColor: UIColor(red: 0.97, green: 0.97, blue: 0.95, alpha: 1.0),
        stringColor: UIColor(red: 0.90, green: 0.86, blue: 0.45, alpha: 1.0),
        numberColor: UIColor(red: 0.68, green: 0.51, blue: 1.00, alpha: 1.0),
        commentColor: UIColor(red: 0.46, green: 0.44, blue: 0.37, alpha: 1.0),
        operatorColor: UIColor(red: 0.98, green: 0.15, blue: 0.45, alpha: 1.0),
        punctColor: UIColor(red: 0.80, green: 0.80, blue: 0.76, alpha: 1.0),
        bidiEscapeColor: UIColor(red: 1.0, green: 0.25, blue: 0.25, alpha: 1.0),
        nonASCIITint: UIColor(red: 1.0, green: 0.65, blue: 0.15, alpha: 1.0)
    )

    static let light = ThemePalette(
        background: UIColor(red: 0.99, green: 0.99, blue: 0.98, alpha: 1.0),
        chromeBackground: UIColor(red: 0.94, green: 0.94, blue: 0.93, alpha: 1.0),
        railButtonBackground: UIColor(red: 0.88, green: 0.88, blue: 0.86, alpha: 1.0),
        paneBackground: UIColor(red: 0.96, green: 0.96, blue: 0.94, alpha: 1.0),
        border: UIColor(red: 0.78, green: 0.78, blue: 0.75, alpha: 1.0),
        textPrimary: UIColor(red: 0.12, green: 0.12, blue: 0.12, alpha: 1.0),
        textMuted: UIColor(red: 0.45, green: 0.45, blue: 0.42, alpha: 1.0),
        gutterText: UIColor(red: 0.50, green: 0.50, blue: 0.48, alpha: 1.0),
        addBackground: UIColor(red: 0.89, green: 0.97, blue: 0.90, alpha: 1.0),
        delBackground: UIColor(red: 0.98, green: 0.90, blue: 0.90, alpha: 1.0),
        headerBackground: UIColor(red: 0.90, green: 0.92, blue: 0.96, alpha: 1.0),
        collapsedHeaderBackground: UIColor(red: 0.94, green: 0.95, blue: 0.97, alpha: 1.0),
        hunkBackground: UIColor(red: 0.93, green: 0.94, blue: 0.97, alpha: 1.0),
        readingLineColor: UIColor(red: 0.12, green: 0.45, blue: 0.85, alpha: 0.35),
        pickHighlightFill: UIColor(red: 0.10, green: 0.45, blue: 0.90, alpha: 0.18),
        pickHighlightStroke: UIColor(red: 0.10, green: 0.45, blue: 0.90, alpha: 0.90),
        siblingOutlineStroke: UIColor(red: 0.75, green: 0.50, blue: 0.05, alpha: 0.70),
        keyword: UIColor(red: 0.72, green: 0.08, blue: 0.36, alpha: 1.0),
        typeColor: UIColor(red: 0.04, green: 0.42, blue: 0.62, alpha: 1.0),
        funcColor: UIColor(red: 0.22, green: 0.48, blue: 0.08, alpha: 1.0),
        identColor: UIColor(red: 0.12, green: 0.12, blue: 0.12, alpha: 1.0),
        stringColor: UIColor(red: 0.62, green: 0.38, blue: 0.02, alpha: 1.0),
        numberColor: UIColor(red: 0.42, green: 0.18, blue: 0.74, alpha: 1.0),
        commentColor: UIColor(red: 0.46, green: 0.48, blue: 0.46, alpha: 1.0),
        operatorColor: UIColor(red: 0.72, green: 0.08, blue: 0.36, alpha: 1.0),
        punctColor: UIColor(red: 0.30, green: 0.30, blue: 0.30, alpha: 1.0),
        bidiEscapeColor: UIColor(red: 0.85, green: 0.05, blue: 0.05, alpha: 1.0),
        nonASCIITint: UIColor(red: 0.80, green: 0.40, blue: 0.0, alpha: 1.0)
    )
}
