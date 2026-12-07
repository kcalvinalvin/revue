import Foundation

public struct PickResult: Equatable, Sendable {
    public let primary: RenderToken
    public let secondary: RenderToken? // The "or" chip when an answerable name snapped over a non-answerable token under the finger
    public let primaryGlyphRect: Rect2D

    public init(primary: RenderToken, secondary: RenderToken?, primaryGlyphRect: Rect2D) {
        self.primary = primary
        self.secondary = secondary
        self.primaryGlyphRect = primaryGlyphRect
    }
}

/// Pure token hit-tester implementing interaction.md §5.
public enum TokenPicker {
    /// Returns the exact glyph rect in content coordinates for a token.
    public static func glyphRect(for token: RenderToken, in map: DisplayMap) -> Rect2D {
        let top = map.rowTopY(token.rowIndex)
        let h = map.rows[token.rowIndex].heightPt
        let x = Double(token.startCol) * map.metrics.cellWidthPt
        let w = Double(max(1, token.endCol - token.startCol)) * map.metrics.cellWidthPt
        return Rect2D(x: x, y: top, width: w, height: h)
    }

    /// Expanded hit box: grown symmetrically to at least `hitBoxMinCells` wide across the full row,
    /// clamped so it never overlaps an adjacent token's glyph box on the same row.
    public static func hitBox(for tokenIndex: Int, in row: DisplayRow, map: DisplayMap, tunables: Tunables) -> Rect2D {
        let tok = row.tokens[tokenIndex]
        let g = glyphRect(for: tok, in: map)
        let minWidth = Double(max(1, tunables.hitBoxMinCells)) * map.metrics.cellWidthPt
        guard g.width < minWidth else { return g }

        let extraEachSide = (minWidth - g.width) * 0.5
        var minX = max(0, g.minX - extraEachSide)
        var maxX = g.maxX + extraEachSide

        if tokenIndex > 0 {
            let prevGlyph = glyphRect(for: row.tokens[tokenIndex - 1], in: map)
            minX = max(minX, prevGlyph.maxX)
        }
        if tokenIndex + 1 < row.tokens.count {
            let nextGlyph = glyphRect(for: row.tokens[tokenIndex + 1], in: map)
            maxX = min(maxX, nextGlyph.minX)
        }

        return Rect2D(x: minX, y: g.y, width: max(g.width, maxX - minX), height: g.height)
    }

    /// Picks a token at `point` (in code-column content coordinates) per interaction.md §5:
    /// 1. Direct glyph hit or expanded hit box finds the token directly under the finger.
    /// 2. If the token under the finger is already `currentlyPicked` AND touch is outside its glyphs,
    ///    exclude it so a corrective tap beside always picks a different token.
    /// 3. Nearest answerable name within `nameSnapRadiusPt` (24 pt) wins a near miss; if a different
    ///    token was directly under the finger, that token becomes the `"or"` chip (`secondary`).
    public static func pick(
        at point: Point2D,
        in map: DisplayMap,
        tunables: Tunables,
        currentlyPicked: RenderToken? = nil
    ) -> PickResult? {
        guard !map.rows.isEmpty else { return nil }
        let radius = tunables.nameSnapRadiusPt
        let rowRange = map.visibleRowRange(minY: point.y - radius - map.metrics.rowHeightPt,
                                           maxY: point.y + radius + map.metrics.rowHeightPt)

        var directUnderFinger: (token: RenderToken, glyph: Rect2D, exactGlyphHit: Bool, glyphDist: Double)?
        var bestAnswerable: (token: RenderToken, glyph: Rect2D, dist: Double, glyphDist: Double)?
        var bestFallbackWord: (token: RenderToken, glyph: Rect2D, dist: Double, glyphDist: Double)?

        for rIdx in rowRange {
            let row = map.rows[rIdx]
            if row.tokens.isEmpty { continue }
            for (tIdx, tok) in row.tokens.enumerated() {
                let g = glyphRect(for: tok, in: map)
                let box = hitBox(for: tIdx, in: row, map: map, tunables: tunables)
                let inGlyph = g.contains(point)
                let inBox = box.contains(point)

                // Rule 5: The picked token cannot be picked again from outside its glyphs.
                if let cur = currentlyPicked, cur.id == tok.id, !inGlyph {
                    continue
                }

                let gd = g.distance(to: point)
                if inGlyph {
                    let shouldReplace: Bool
                    if let curDirect = directUnderFinger, curDirect.exactGlyphHit {
                        if tok.answerable != curDirect.token.answerable {
                            shouldReplace = tok.answerable
                        } else {
                            shouldReplace = abs(point.x - g.midX) < abs(point.x - curDirect.glyph.midX)
                        }
                    } else {
                        shouldReplace = true
                    }
                    if shouldReplace {
                        directUnderFinger = (tok, g, true, 0)
                    }
                } else if inBox {
                    if directUnderFinger == nil || (!directUnderFinger!.exactGlyphHit && gd < directUnderFinger!.glyphDist) {
                        directUnderFinger = (tok, g, false, gd)
                    }
                }

                let d = box.distance(to: point)
                if tok.answerable && d <= radius {
                    if bestAnswerable == nil
                        || d < bestAnswerable!.dist
                        || (d == bestAnswerable!.dist && gd < bestAnswerable!.glyphDist) {
                        bestAnswerable = (tok, g, d, gd)
                    }
                }
                if isWordToken(tok) && d <= radius {
                    if bestFallbackWord == nil
                        || d < bestFallbackWord!.dist
                        || (d == bestFallbackWord!.dist && gd < bestFallbackWord!.glyphDist) {
                        bestFallbackWord = (tok, g, d, gd)
                    }
                }
            }
        }

        // Exact glyph hit on an answerable name (or on the currently picked token to close the pane)
        // always wins cleanly with no snap needed.
        if let direct = directUnderFinger, direct.exactGlyphHit {
            if let cur = currentlyPicked, cur.id == direct.token.id {
                return PickResult(primary: direct.token, secondary: nil, primaryGlyphRect: direct.glyph)
            }
            if direct.token.answerable {
                return PickResult(primary: direct.token, secondary: nil, primaryGlyphRect: direct.glyph)
            }
        }

        // Near-miss name snapping: nearest answerable name within snap radius wins.
        if let best = bestAnswerable {
            var secondary: RenderToken? = nil
            if let direct = directUnderFinger, direct.token.id != best.token.id {
                secondary = direct.token
            }
            return PickResult(primary: best.token, secondary: secondary, primaryGlyphRect: best.glyph)
        }

        // No answerable name within snap radius: token directly under finger wins.
        if let direct = directUnderFinger {
            return PickResult(primary: direct.token, secondary: nil, primaryGlyphRect: direct.glyph)
        }

        // Slight miss near a non-answerable word (within half snap radius) still picks it cleanly.
        if let fallback = bestFallbackWord, fallback.dist <= radius * 0.5 {
            return PickResult(primary: fallback.token, secondary: nil, primaryGlyphRect: fallback.glyph)
        }

        return nil
    }

    /// Loupe targeting with 6 pt hysteresis and 24 pt cancel radius (interaction.md §5.6).
    public static func loupeCandidate(
        at point: Point2D,
        in map: DisplayMap,
        tunables: Tunables,
        previous: RenderToken?
    ) -> RenderToken? {
        let cancelR = tunables.loupeCancelRadiusPt
        let rowRange = map.visibleRowRange(minY: point.y - cancelR - map.metrics.rowHeightPt,
                                           maxY: point.y + cancelR + map.metrics.rowHeightPt)

        var best: (tok: RenderToken, dist: Double, glyphDist: Double)?
        var prevDist: Double?

        for rIdx in rowRange {
            let row = map.rows[rIdx]
            for (tIdx, tok) in row.tokens.enumerated() {
                let g = glyphRect(for: tok, in: map)
                let d = hitBox(for: tIdx, in: row, map: map, tunables: tunables).distance(to: point)
                let gd = g.distance(to: point)
                if let prev = previous, prev.id == tok.id {
                    prevDist = d
                }
                if d <= cancelR {
                    if best == nil || d < best!.dist || (d == best!.dist && gd < best!.glyphDist) {
                        best = (tok, d, gd)
                    }
                }
            }
        }

        guard let candidate = best else { return nil }
        if let prev = previous, let pd = prevDist, pd <= cancelR {
            if candidate.tok.id != prev.id && (pd - candidate.dist) < tunables.loupeHysteresisPt {
                return prev
            }
        }
        return candidate.tok
    }

    private static func isWordToken(_ tok: RenderToken) -> Bool {
        tok.spanKind != "punct" && tok.spanKind != "operator"
    }
}
