import AppKit

/// Baseline-relative boxes in points, positive y upwards. Only text and
/// rules reach AppKit. NSImage's drawing handler keeps glyphs sharp at any
/// display scale without retaining a bitmap of the entire expression.
struct ChatMathLayout {
    private struct Mark {
        var x: CGFloat
        var y: CGFloat
        var text: String?
        var font: NSFont?
        var size: CGSize
        var scale: CGFloat = 1
    }

    private var marks: [Mark] = []
    private(set) var width: CGFloat = 0
    private(set) var ascent: CGFloat = 0
    private(set) var descent: CGFloat = 0
    var height: CGFloat { ascent + descent }

    private init() {}

    init?(_ expression: ChatLaTeX, size: CGFloat, display: Bool) {
        guard size.isFinite, (8...64).contains(size) else { return nil }
        self = Self.make(expression, size, display)
        guard !marks.isEmpty, width > 0, width <= 32_768, height <= 1800, width * height <= 2_000_000 else { return nil }
        for index in marks.indices { marks[index].x += 2 }
        width = ceil(width) + 4
        ascent = ceil(ascent) + 1
        descent = ceil(descent) + 1
    }

    func image(color: NSColor) -> NSImage {
        let image = NSImage(size: CGSize(width: width, height: height), flipped: false) { [self] _ in
            for mark in marks {
                let origin = CGPoint(x: mark.x, y: mark.y + descent)
                if let text = mark.text, let font = mark.font {
                    NSGraphicsContext.saveGraphicsState()
                    let transform = NSAffineTransform()
                    transform.translateX(by: origin.x, yBy: origin.y)
                    transform.scaleX(by: 1, yBy: mark.scale)
                    transform.concat()
                    (text as NSString).draw(at: CGPoint(x: 0, y: font.descender),
                                            withAttributes: [.font: font, .foregroundColor: color])
                    NSGraphicsContext.restoreGraphicsState()
                } else {
                    color.setFill()
                    NSBezierPath(rect: CGRect(origin: origin, size: mark.size)).fill()
                }
            }
            return true
        }
        image.cacheMode = .never
        return image
    }

    private mutating func place(_ child: Self, _ x: CGFloat, _ y: CGFloat) {
        marks.append(contentsOf: child.marks.map { mark in
            var translated = mark
            translated.x += x
            translated.y += y
            return translated
        })
        width = max(width, x + child.width)
        ascent = max(ascent, y + child.ascent)
        descent = max(descent, child.descent - y)
    }

    private mutating func rule(x: CGFloat, y: CGFloat, length: CGFloat, em: CGFloat) {
        marks.append(Mark(x: x, y: y, size: CGSize(width: length, height: max(0.85, em * 0.055))))
        width = max(width, x + length)
    }

    private static func glyph(_ text: String, _ size: CGFloat, italic: Bool = false, stretch: CGFloat = 1) -> Self {
        let font = NSFont(name: italic ? "Times-Italic" : "Times-Roman", size: size) ?? .systemFont(ofSize: size)
        var box = Self()
        let advance = (text as NSString).size(withAttributes: [.font: font]).width
        box.marks = [Mark(x: 0, y: 0, text: text, font: font, size: .zero, scale: stretch)]
        box.width = advance + (italic ? size * 0.045 : 0)
        box.ascent = font.ascender * stretch
        box.descent = -font.descender * stretch
        return box
    }

    private static func make(_ node: ChatLaTeX, _ em: CGFloat, _ display: Bool) -> Self {
        var box = Self()
        let axis = em * 0.25
        let small = max(8, em * 0.72)
        switch node {
        case .space: box.width = em * 0.25
        case .token(let text, let face):
            let scale: CGFloat = face == .large ? (display ? 1.8 : 1.28) : 1
            let content = glyph(text, em * scale, italic: face == .variable)
            let gap = face == .binary ? em * 0.15 : 0
            box.place(content, gap, face == .large ? axis - (content.ascent - content.descent) / 2 : 0)
            box.width += gap
        case .row(let children):
            for child in children {
                box.place(make(child, em, display), box.width, 0)
            }
        case .fraction(let numerator, let denominator):
            let top = make(numerator, display ? em : small, false)
            let bottom = make(denominator, display ? em : small, false)
            let width = max(top.width, bottom.width) + em * 0.32
            box.place(top, (width - top.width) / 2, axis + em * 0.17 + top.descent)
            box.place(bottom, (width - bottom.width) / 2, axis - em * 0.14 - bottom.ascent)
            box.rule(x: 0, y: axis, length: width, em: em)
        case .radical(let value):
            let content = make(value, em, display)
            let root = glyph("√", em, stretch: max(1, content.height / em * 1.2))
            box.place(root, 0, root.descent - content.descent)
            box.place(content, root.width, 0)
            box.rule(x: root.width - 1, y: content.ascent + 0.04 * em, length: content.width + 1, em: em)
            box.ascent = max(box.ascent, content.ascent + 0.13 * em)
        case .scripts(let base, let lower, let upper):
            let main = make(base, em, display)
            let sub = lower.map { make($0, small, false) } ?? Self()
            let sup = upper.map { make($0, small, false) } ?? Self()
            if display, case .token(let symbol, _) = base, ["∑", "∏", "lim"].contains(symbol) {
                let width = max(main.width, sub.width, sup.width)
                box.place(main, (width - main.width) / 2, 0)
                if lower != nil { box.place(sub, (width - sub.width) / 2, -main.descent - sub.ascent) }
                if upper != nil { box.place(sup, (width - sup.width) / 2, main.ascent + sup.descent) }
            } else {
                box.place(main, 0, 0)
                if lower != nil {
                    box.place(sub, main.width, -max(main.descent + 0.07 * em, sub.ascent - 0.16 * em))
                }
                if upper != nil {
                    box.place(sup, main.width, max(main.ascent * 0.56, sup.descent + 0.25 * em))
                }
            }
        case .grid(let name, let rows):
            let aligned = name.hasPrefix("align")
            let grid = rows.map { row in row.map { make($0, em, aligned) } }
            let columns = grid.map(\.count).max() ?? 0
            var widths = Array(repeating: CGFloat.zero, count: columns)
            var table = Self()
            var y: CGFloat = 0
            for row in grid {
                for (i, cell) in row.enumerated() { widths[i] = max(widths[i], cell.width) }
            }
            for row in grid {
                var x: CGFloat = 0
                y -= row.map(\.ascent).max() ?? 0
                for (i, cell) in row.enumerated() {
                    let extra = widths[i] - cell.width
                    let offset = aligned ? (i.isMultiple(of: 2) ? extra : 0) : extra / 2
                    table.place(cell, x + offset, y)
                    x += widths[i] + (aligned && i.isMultiple(of: 2) ? 0 : em * 0.85)
                }
                y -= (row.map(\.descent).max() ?? 0) + em * 0.32
            }
            let pair = ["pmatrix": ("(", ")"), "bmatrix": ("[", "]"), "vmatrix": ("|", "|"), "cases": ("{", "")][name]
            func delimiter(_ mark: String) -> Self { glyph(mark, em, stretch: max(1, table.height / em * 1.13)) }
            if let pair {
                let left = delimiter(pair.0)
                box.place(left, 0, axis - (left.ascent - left.descent) / 2)
                box.width += em * 0.2
            }
            box.place(table, box.width, axis + table.height / 2)
            if let pair, !pair.1.isEmpty {
                let right = delimiter(pair.1)
                box.place(right, box.width + em * 0.2, axis - (right.ascent - right.descent) / 2)
            }
        }
        return box
    }
}
