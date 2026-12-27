import AppKit
import Testing
@testable import AidesDesktop

@MainActor
struct ChatMathGeometryTests {
    private func layout(_ source: String, display: Bool = true, size: CGFloat = 18.4) throws -> ChatMathLayout {
        let node = try #require(ChatLaTeX(source))
        return try #require(ChatMathLayout(node, size: size, display: display))
    }

    @Test func accentCentersMeasureTheWholeItalicInk() throws {
        for source in [#"\bar x"#, #"\hat{v}"#, #"\vec{f}"#, #"\overline{AB}"#] {
            for size: CGFloat in [12, 18.4, 33] {
                let box = try layout(source, size: size)
                let accent = try #require(box.marks.last).bounds
                let letters = box.marks.dropLast().reduce(CGRect.null) { $0.union($1.bounds) }
                #expect(abs(letters.midX - accent.midX) < 0.01)
                #expect(accent.minY > letters.maxY)
                #expect(box.ascent > accent.maxY)
                if source.contains("overline") { #expect(abs(letters.width - accent.width) < 0.01) }
            }
        }
        let box = try layout(#"\bar{x}_i^2"#)
        let bar = try #require(box.marks.first { $0.kind == .accent(.bar) })
        let upper = try #require(box.marks.first { $0.kind == .glyph("2") })
        let lower = try #require(box.marks.first { $0.kind == .glyph("i") })
        #expect(upper.bounds.minX > bar.bounds.maxX)
        #expect(upper.bounds.minY > lower.bounds.maxY)
    }

    @Test func limitsFollowTheirOwnStyleAndStayClearOfFraction() throws {
        for (source, display, stacked) in [
            (#"\sum_i^n"#, true, true), (#"\sum_i^n"#, false, false),
            (#"\prod_i^n"#, true, true), (#"\lim_i^n"#, true, true),
            (#"\int_i^n"#, true, false), (#"\int\limits_i^n"#, true, true),
            (#"\sum\nolimits_i^n"#, true, false), (#"\sum\limits_i^n"#, false, true),
            (#"\frac{\sum_i^n}{7}"#, true, false), (#"\frac{\sum\limits_i^n}{7}"#, true, true),
            (#"\frac{\displaystyle\sum_i^n}{7}"#, true, true)
        ] {
            let box = try layout(source, display: display)
            let op = try #require(box.marks.first).bounds
            let lower = try #require(box.marks.first { $0.kind == .glyph("i") }).bounds
            let upper = try #require(box.marks.first { $0.kind == .glyph("n") }).bounds
            if stacked {
                #expect(abs(op.midX - lower.midX) < 0.01)
                #expect(abs(op.midX - upper.midX) < 0.01)
                #expect(lower.maxY < op.minY && upper.minY > op.maxY)
            } else {
                #expect(lower.minX > op.maxX && upper.minX > op.maxX)
            }
            if let rule = box.marks.first(where: { $0.kind == .fraction }) {
                #expect(lower.minY > rule.bounds.maxY)
            }
        }
    }

    @Test func fractionsAndScriptsUseTheCorrectSizeAndAxis() throws {
        let small = try layout(#"\tfrac{1}{2}"#)
        let large = try layout(#"\dfrac{1}{2}"#, display: false)
        #expect(small.height < large.height)
        let displayHeight = try layout(#"\frac{1}{2}"#).height
        #expect(displayHeight == large.height)
        let box = try layout(#"\hat{v}=\frac{\vec{v}}{\lVert\vec{v}\rVert}"#)
        let axis = try #require(box.marks.first { $0.kind == .glyph("=") }).bounds.midY
        let rule = try #require(box.marks.first { $0.kind == .fraction }).bounds
        #expect(abs(rule.midY - axis) < 0.01)
        let arrows = box.marks.filter { $0.kind == .accent(.vec) }
        #expect(arrows.count == 2)
        #expect(arrows.allSatisfy { !$0.bounds.intersects(rule) })
        let levels = try layout("x^{x^{x}}").marks.map { $0.bounds.height }
        try #require(levels.count == 3)
        #expect(levels[0] > levels[1] && levels[1] > levels[2])
    }

    @Test func normAndAbsoluteValueStretchAroundNestedRadicals() throws {
        for (prefix, suffix, lines) in [(#"\lVert"#, #"\rVert"#, 4), (#"\|"#, #"\|"#, 4),
                                         (#"\left\|"#, #"\right\|"#, 4), ("|", "|", 2)] {
            let box = try layout(prefix + #"\sqrt{\sqrt{\frac{\sum\limits_{i=1}^7\vec{v}}{7}}}"# + suffix)
            let bars = box.marks.filter { if case .delimiter = $0.kind { true } else { false } }
            let roots = box.marks.filter { $0.kind == .radical }
            try #require(roots.count == 2)
            #expect(roots[0].bounds.contains(roots[1].bounds))
            #expect(bars.count == lines)
            for bar in bars {
                #expect(bar.bounds.maxY > roots[0].bounds.maxY)
                #expect(bar.bounds.minY < roots[0].bounds.minY)
                #expect(!bar.bounds.intersects(roots[0].bounds))
            }
        }
    }

    @Test func gridsUseColumnWidthsAndRowExtents() throws {
        let cases = try layout(#"\begin{cases}x,&y\\xxx,&yyyy\end{cases}"#)
        #expect(cases.marks.first?.kind == .glyph("{"))
        #expect(!cases.marks.contains { $0.kind == .glyph("}") })
        for symbol in ["x", "y"] {
            let letters = cases.marks.filter { $0.kind == .glyph(symbol) }
            try #require(letters.count >= 2)
            #expect(abs(letters[0].origin.x - letters[1].origin.x) < 0.01)
            #expect(letters[0].bounds.minY > letters[1].bounds.maxY)
        }
        let matrix = try layout(#"\begin{pmatrix}1&2\\111&3\end{pmatrix}"#)
        let digits = matrix.marks.filter { $0.kind == .glyph("1") }
        try #require(digits.count == 4)
        #expect(abs(digits[0].bounds.midX - digits[2].bounds.midX) < 0.01)
        for name in ["align", "align*", "aligned"] {
            let lines = try layout("\\begin{\(name)}a&=\\frac{1}{2}\\\\xyz&=\\int_0^1x^2\\,dx\\end{\(name)}")
            let signs = lines.marks.filter { $0.kind == .glyph("=") }
            try #require(signs.count == 2)
            #expect(abs(signs[0].bounds.midX - signs[1].bounds.midX) < 0.01)
        }
    }

    @Test func fallbackFontsAndDrawingLimits() throws {
        let box = try layout(#"\text{中文}+\sqrt{\frac{\vec{v}}{\bar{x}}}"#)
        let image = box.image(color: .black)
        #expect(image.size == CGSize(width: box.width, height: box.height))
        let data = try #require(image.tiffRepresentation)
        let bitmap = try #require(NSBitmapImageRep(data: data))
        #expect(bitmap.pixelsWide > 0 && bitmap.pixelsHigh > 0)
        let frame = CGRect(x: 0, y: -box.descent, width: box.width, height: box.height)
        #expect(box.marks.allSatisfy { frame.contains($0.bounds) })
        let missing = ChatLaTeX.token("\u{10FFFF}", .text)
        #expect(ChatMathLayout(missing, size: 18, display: true) == nil)
        let large = try #require(ChatLaTeX(#"\dfrac{1}{2}"# + String(repeating: "W", count: 460)))
        #expect(ChatMathLayout(large, size: 64, display: true) == nil)
    }

    @Test func actualPixelsRespectBaselineAndAccentGap() throws {
        let box = try layout(#"\bar{x}"#, size: 32)
        let data = try #require(box.image(color: .black).tiffRepresentation)
        let bitmap = try #require(NSBitmapImageRep(data: data))
        let scale = CGFloat(bitmap.pixelsHigh) / box.height
        func hasInk(at height: CGFloat) -> Bool {
            let row = Int((box.ascent - height) * scale)
            guard (0..<bitmap.pixelsHigh).contains(row) else { return false }
            return (0..<bitmap.pixelsWide).contains {
                (bitmap.colorAt(x: $0, y: row)?.alphaComponent ?? 0) > 0.25
            }
        }
        let letter = try #require(box.marks.first).bounds
        let bar = try #require(box.marks.last).bounds
        #expect(hasInk(at: letter.midY))
        #expect(hasInk(at: bar.midY))
        #expect(!hasInk(at: (letter.maxY + bar.minY) / 2))
    }
}
