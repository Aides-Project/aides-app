import AppKit

/// Positive y is upwards from the baseline. An expression is typeset once,
/// then redrawn at backing scale without caching formula content or bitmaps.
struct ChatMathLayout {
    private(set) var marks: [ChatMathInk] = []
    private(set) var width: CGFloat = 0
    private(set) var ascent: CGFloat = 0
    private(set) var descent: CGFloat = 0
    private var ink = CGRect.null
    var height: CGFloat { ascent + descent }

    private init() {}

    init?(_ expression: ChatLaTeX, size: CGFloat, display: Bool) {
        guard size.isFinite, (8...64).contains(size),
              let result = try? Self.make(expression, Style(size: size, level: display ? .display : .text)),
              !result.ink.isEmpty else { return nil }
        self.init()
        place(result, 1, 0)
        width = ceil(width) + 1
        ascent = ceil(ascent) + 1
        descent = ceil(descent) + 1
        guard width <= 32_768, height <= 1800, width * height <= 2_000_000 else { return nil }
    }

    func image(color: NSColor) -> NSImage {
        let image = NSImage(size: CGSize(width: width, height: height), flipped: false) { [self] _ in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            context.saveGState()
            defer { context.restoreGState() }
            context.translateBy(x: 0, y: descent)
            color.setFill()
            for mark in marks { mark.draw(in: context) }
            return true
        }
        image.cacheMode = .never
        return image
    }

    private mutating func include(_ bounds: CGRect) {
        guard !bounds.isEmpty else { return }
        ink = ink.union(bounds)
        width = max(width, ink.maxX)
        ascent = max(ascent, ink.maxY)
        descent = max(descent, -ink.minY)
    }

    private mutating func add(_ mark: ChatMathInk) {
        marks.append(mark)
        include(mark.bounds)
    }

    private mutating func place(_ child: Self, _ x: CGFloat, _ y: CGFloat) {
        marks.append(contentsOf: child.marks.map { $0.offset(x, y) })
        width = max(width, x + child.width)
        include(child.ink.offsetBy(dx: x, dy: y))
    }

    private struct Style {
        enum Level { case display, text, script, scriptscript }
        let size: CGFloat
        let level: Level
        let em: CGFloat
        let axis: CGFloat
        var display: Bool { level == .display }
        var thickness: CGFloat { max(0.75, em * 0.055) }

        init(size: CGFloat, level: Level) throws {
            self.size = size
            self.level = level
            switch level {
            case .display, .text: em = size
            case .script: em = max(7, size * 0.72)
            case .scriptscript: em = max(6, size * 0.55)
            }
            axis = try ChatMathInk("=", font: ChatMathInk.font(size: em, italic: false)).bounds.midY
        }

        func with(_ next: Level) throws -> Self {
            try next == level ? self : Self(size: size, level: next)
        }

        func script() throws -> Self {
            try with(level == .text || display ? .script : .scriptscript)
        }
    }

    private static func make(_ node: ChatLaTeX, _ style: Style) throws -> Self {
        let em = style.em
        var box = Self()
        switch node {
        case .space: box.width = em / 6
        case .token(let text, let face):
            let scale: CGFloat = face == .large && style.display ? (["∑", "∏"].contains(text) ? 1.35 : 1.85) : 1
            let glyph = try ChatMathInk(text, font: ChatMathInk.font(size: em * scale, italic: face == .variable))
            let gap = face == .binary ? (em < style.size ? 0.04 : 0.19) * em : 0
            let x = gap - min(0, glyph.bounds.minX)
            let y = face == .large ? style.axis - glyph.bounds.midY : 0
            box.add(glyph.offset(x, y))
            box.width = max(box.width, x + glyph.advance) + gap
        case .row(let children):
            for (i, child) in children.enumerated() {
                box.place(try make(child, style), box.width, 0)
                if i + 1 < children.count, child.needsOperatorSpace { box.width += em * 0.14 }
            }
        case .styled(let display, let value):
            return try make(value, style.with(display ? .display : .text))
        case .limits(_, let value):
            return try make(value, style)
        case .accent(let accent, let value):
            box = try make(value, style)
            guard !box.ink.isEmpty else { throw LayoutError.emptyAccent }
            box.add(.accent(accent, above: box.ink, em: em, thickness: style.thickness))
            if box.ink.minX < 0 {
                var padded = Self()
                padded.place(box, -box.ink.minX, 0)
                return padded
            }
        case .fraction(let numerator, let denominator):
            let child = try style.display ? style.with(.text) : style.script()
            let top = try make(numerator, child)
            let bottom = try make(denominator, child)
            let width = max(top.width, bottom.width) + em * 0.28
            let half = style.thickness / 2
            let clearance = half + (style.display ? 0.18 : 0.13) * em
            box.place(top, (width - top.width) / 2, style.axis + clearance + top.descent)
            box.place(bottom, (width - bottom.width) / 2, style.axis - clearance - bottom.ascent)
            let bar = CGRect(x: 0, y: style.axis - half, width: width, height: style.thickness)
            box.add(ChatMathInk(outline: CGPath(rect: bar, transform: nil), kind: .fraction))
        case .radical(let value):
            let content = try make(value, style)
            let top = max(content.ascent, 0.62 * em) + 0.13 * em + style.thickness / 2
            let bottom = -content.descent - 0.04 * em
            let knee = bottom + min(em * 0.48, (top - bottom) * 0.48)
            box.add(.stroke([
                CGPoint(x: style.thickness / 2, y: knee - em * 0.07),
                CGPoint(x: em * 0.16, y: knee),
                CGPoint(x: em * 0.34, y: bottom),
                CGPoint(x: em * 0.7, y: top),
                CGPoint(x: em * 0.86 + content.width, y: top)
            ], thickness: style.thickness, kind: .radical))
            box.place(content, em * 0.8, 0)
        case .scripts(let base, let lower, let upper):
            return try scripts(base, lower, upper, style)
        case .delimited(let left, let value, let right):
            return try enclosed(make(value, style), left, right, style)
        case .grid(let name, let rows):
            return try grid(name, rows, style)
        }
        return box
    }

    private enum LayoutError: Error { case emptyAccent }

    private static func scripts(_ base: ChatLaTeX, _ lower: ChatLaTeX?, _ upper: ChatLaTeX?,
                                _ style: Style) throws -> Self {
        let main = try make(base, style)
        let small = try style.script()
        let sub = try lower.map { try make($0, small) }
        let sup = try upper.map { try make($0, small) }
        let em = style.em
        var box = Self()
        if base.hasStackedLimits(display: style.display) {
            // Side bearings can be asymmetric, especially in italic limits.
            // Center visible ink while allowing each limit its full advance.
            let parts = [main, sub, sup].compactMap { $0 }
            func middle(_ part: Self) -> CGFloat { part.ink.isEmpty ? part.width / 2 : part.ink.midX }
            let center = parts.map(middle).max() ?? 0
            box.place(main, center - middle(main), 0)
            let gap = em * 0.13
            if let sub { box.place(sub, center - middle(sub), -main.descent - gap - sub.ascent) }
            if let sup { box.place(sup, center - middle(sup), main.ascent + gap + sup.descent) }
        } else {
            box = main
            let x = main.width + em * 0.055
            let down = max(main.descent + em * 0.17, (sub?.ascent ?? 0) - em * 0.18)
            if let sub { box.place(sub, x, -down) }
            if let sup {
                let bottom = max(em * 0.4, (sub?.ascent ?? 0) - down + em * 0.14)
                box.place(sup, x, max(main.ascent - em * 0.16, bottom + sup.descent))
            }
        }
        return box
    }

    private static func enclosed(_ content: Self, _ left: String, _ right: String,
                                 _ style: Style) throws -> Self {
        let em = style.em
        let top = max(content.ascent + em * 0.07, style.axis + em * 0.45)
        let bottom = min(-content.descent - em * 0.07, style.axis - em * 0.45)
        var box = Self()
        func append(_ symbol: String) throws {
            guard !symbol.isEmpty else { return }
            if symbol == "|" || symbol == "‖" {
                for i in 0..<(symbol == "‖" ? 2 : 1) {
                    if i > 0 { box.width += em * 0.095 }
                    let bar = CGRect(x: box.width, y: bottom, width: style.thickness, height: top - bottom)
                    box.add(ChatMathInk(outline: CGPath(rect: bar, transform: nil), kind: .delimiter(symbol)))
                }
            } else {
                let glyph = try ChatMathInk(symbol, font: ChatMathInk.font(size: em, italic: false), stretchTo: top - bottom)
                box.add(glyph.offset(box.width - glyph.bounds.minX, bottom - glyph.bounds.minY))
            }
        }
        try append(left)
        box.place(content, box.width + (left.isEmpty ? 0 : 0.12 * em), 0)
        if !right.isEmpty { box.width += 0.12 * em }
        try append(right)
        return box
    }

    private static func grid(_ name: String, _ rows: [[ChatLaTeX]], _ style: Style) throws -> Self {
        let aligned = name.hasPrefix("align")
        let cellStyle = try aligned ? style.with(.display) : (style.display ? style.with(.text) : style)
        let cells = try rows.map { row in try row.map { try make($0, cellStyle) } }
        let em = cellStyle.em
        var widths = Array(repeating: CGFloat.zero, count: cells.map(\.count).max() ?? 0)
        for row in cells {
            for (i, cell) in row.enumerated() { widths[i] = max(widths[i], cell.width) }
        }
        var table = Self()
        var y: CGFloat = 0
        for row in cells {
            var x: CGFloat = 0
            y -= max(em * 0.65, row.map(\.ascent).max() ?? 0)
            for (i, cell) in row.enumerated() {
                let extra = widths[i] - cell.width
                let offset = aligned ? (i.isMultiple(of: 2) ? extra : 0) : (name == "cases" ? 0 : extra / 2)
                table.place(cell, x + offset, y)
                x += widths[i] + (aligned && i.isMultiple(of: 2) ? 0 : em * 0.85)
            }
            y -= max(em * 0.12, row.map(\.descent).max() ?? 0) + em * 0.32
        }
        var centered = Self()
        if !table.ink.isEmpty { centered.place(table, 0, style.axis - table.ink.midY) }
        let pairs = ["pmatrix": ("(", ")"), "bmatrix": ("[", "]"), "vmatrix": ("|", "|"), "cases": ("{", "")]
        guard let pair = pairs[name] else { return centered }
        return try enclosed(centered, pair.0, pair.1, style)
    }
}

private extension ChatLaTeX {
    var needsOperatorSpace: Bool {
        switch self {
        case .scripts(let base, _, _), .limits(_, let base): base.needsOperatorSpace
        case .token(let text, let face):
            face == .large || (face == .text && ["lim", "sin", "cos", "tan", "arcsin", "arccos", "arctan",
                                                  "log", "ln", "exp", "max", "min", "det"].contains(text))
        default: false
        }
    }

    func hasStackedLimits(display: Bool) -> Bool {
        switch self {
        case .limits(let stacked, _): stacked
        case .token(let text, _): display && ["∑", "∏", "lim"].contains(text)
        default: false
        }
    }
}
