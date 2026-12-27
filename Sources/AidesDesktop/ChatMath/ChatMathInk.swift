import AppKit
import CoreText

/// One glyph run or vector outline. Coordinates are in points above the formula
/// baseline. The retained drawing is also the sole source of the ink bounds.
struct ChatMathInk {
    enum Kind: Equatable {
        case glyph(String)
        case accent(ChatLaTeX.Accent)
        case fraction, radical, delimiter(String)
    }

    private enum Drawing {
        case run(CTLine, verticalScale: CGFloat)
        case outline(CGPath)
    }

    let kind: Kind
    private let drawing: Drawing
    private(set) var bounds: CGRect
    private(set) var origin = CGPoint.zero
    let advance: CGFloat

    init(outline: CGPath, kind: Kind) {
        self.kind = kind
        drawing = .outline(outline)
        bounds = outline.boundingBoxOfPath
        advance = bounds.maxX
    }

    init(_ text: String, font: NSFont, stretchTo height: CGFloat? = nil) throws {
        // Core Text handles fallback runs (including non-Latin text). Reject a
        // missing glyph rather than turning a mathematical symbol into tofu.
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [
            .font: font, NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true
        ]))
        guard let runs = CTLineGetGlyphRuns(line) as? [CTRun] else { throw LayoutError.missingGlyph }
        for run in runs {
            let attributes = CTRunGetAttributes(run) as NSDictionary
            guard let face = attributes[kCTFontAttributeName] as? NSFont, face.fontName != "LastResort" else {
                throw LayoutError.missingGlyph
            }
            var glyphs = [CGGlyph](repeating: 0, count: CTRunGetGlyphCount(run))
            CTRunGetGlyphs(run, CFRange(), &glyphs)
            guard !glyphs.contains(0) else { throw LayoutError.missingGlyph }
        }
        let ink = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
        let scale = height.flatMap { ink.height > 0 ? $0 / ink.height : nil } ?? 1
        kind = .glyph(text)
        drawing = .run(line, verticalScale: scale)
        bounds = ink.applying(CGAffineTransform(scaleX: 1, y: scale))
        advance = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
    }

    private enum LayoutError: Error { case missingGlyph }

    func offset(_ x: CGFloat, _ y: CGFloat) -> Self {
        var mark = self
        mark.origin.x += x
        mark.origin.y += y
        mark.bounds = bounds.offsetBy(dx: x, dy: y)
        return mark
    }

    func draw(in context: CGContext) {
        context.saveGState()
        defer { context.restoreGState() }
        context.translateBy(x: origin.x, y: origin.y)
        switch drawing {
        case .run(let line, let scale):
            context.scaleBy(x: 1, y: scale)
            context.textMatrix = .identity
            context.textPosition = .zero
            CTLineDraw(line, context)
        case .outline(let path):
            context.addPath(path)
            context.fillPath()
        }
    }

    static func font(size: CGFloat, italic: Bool) -> NSFont {
        let names = italic ? ["STIXTwoText-Italic", "STIXGeneral-Italic", "Times-Italic"]
                           : ["STIXTwoMath-Regular", "STIXGeneral-Regular", "Times-Roman"]
        for name in names {
            if let font = NSFont(name: name, size: size) { return font }
        }
        let fallback = NSFont.systemFont(ofSize: size)
        return italic ? CTFontCreateCopyWithSymbolicTraits(fallback, size, nil, .italicTrait, .italicTrait) ?? fallback
                      : fallback
    }

    static func stroke(_ points: [CGPoint], thickness: CGFloat, kind: Kind) -> Self {
        let path = CGMutablePath()
        path.addLines(between: points)
        let stroke = path.copy(strokingWithWidth: thickness, lineCap: .round, lineJoin: .round, miterLimit: 1)
        return Self(outline: stroke, kind: kind)
    }

    static func accent(_ accent: ChatLaTeX.Accent, above ink: CGRect, em: CGFloat, thickness: CGFloat) -> Self {
        let center = ink.midX
        let y = ink.maxY + 0.1 * em + thickness / 2
        let kind = Kind.accent(accent)
        switch accent {
        case .bar, .overline:
            let length = accent == .bar ? min(0.58 * em, max(0.26 * em, ink.width)) : ink.width
            let rect = CGRect(x: center - length / 2, y: y - thickness / 2, width: length, height: thickness)
            return Self(outline: CGPath(rect: rect, transform: nil), kind: kind)
        case .hat:
            let half = min(0.23 * em, max(0.12 * em, ink.width * 0.36))
            return stroke([CGPoint(x: center - half, y: y), CGPoint(x: center, y: y + 0.13 * em),
                           CGPoint(x: center + half, y: y)], thickness: thickness, kind: kind)
        case .vec:
            let half = max(0.21 * em, ink.width / 2)
            let tip = CGPoint(x: center + half, y: y + 0.095 * em)
            let back = tip.x - 0.13 * em
            return stroke([CGPoint(x: center - half, y: tip.y), tip, CGPoint(x: back, y: y),
                           tip, CGPoint(x: back, y: y + 0.19 * em)], thickness: thickness, kind: kind)
        }
    }
}
