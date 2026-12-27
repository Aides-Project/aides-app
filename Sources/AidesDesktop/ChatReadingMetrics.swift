import AppKit
import CoreText
import SwiftUI

/// Semantic boundaries can span two Markdown sections, or the end of a
/// Markdown projection and the beginning of a native result block.
enum ChatReadingRole: Equatable, Sendable {
    case paragraph, heading(Int), list(depth: Int), rich, separator
}

struct ChatReadingMetrics: Equatable, Sendable {
    let bodySize: CGFloat
    let codeSize: CGFloat

    init(_ typography: DesktopTypography) {
        self.init(bodySize: typography.contentSize, codeSize: typography.codeSize)
    }

    init(bodySize: CGFloat, codeSize: CGFloat = CGFloat(DesktopTypography.defaultCodeSize)) {
        self.bodySize = bodySize
        self.codeSize = codeSize
    }

    var scale: CGFloat { bodySize / 16 }
    var bodyLineHeight: CGFloat { 26 * scale }
    var inlineCodeSize: CGFloat { 0.88 * bodySize }
    var codeLineHeight: CGFloat { 1.62 * codeSize }
    var inlineMathSize: CGFloat { 1.08 * bodySize }
    var displayMathSize: CGFloat { 1.15 * bodySize }
    var tableBodySize: CGFloat { 15 * scale }
    var tableHeaderSize: CGFloat { 14.1 * scale }

    func headingSize(level: Int) -> CGFloat {
        let reference: CGFloat = switch level {
        case ...1: 20
        case 2: 18
        case 3: 17
        case 4, 5: 16
        default: 15
        }
        return reference * scale
    }

    func headingLineHeight(level: Int) -> CGFloat { 1.42 * headingSize(level: level) }

    var columnWidth: CGFloat { 44 * bodySize }
    var bubbleLineHeight: CGFloat { 1.5 * bodySize }
    var bubbleVerticalInset: CGFloat { 0.57 * bodySize }
    var bubbleRadius: CGFloat { 1.12 * bodySize }
    var replyGap: CGFloat { 1.4 * bodySize }
    var actionsGap: CGFloat { 7 * scale }
    var turnGap: CGFloat { 26 * scale }

    func bubbleWidth(in column: CGFloat) -> CGFloat {
        let width = max(0, min(column, columnWidth))
        return width * (width <= 450 ? 0.9 : 0.78)
    }

    func spacing(from previous: ChatReadingRole?, to next: ChatReadingRole?) -> CGFloat {
        guard let previous, let next else { return 0 }
        let gap: CGFloat = switch (previous, next) {
        case (.separator, _), (_, .separator): 16
        case (.heading, _): 8
        case (_, .heading(let level)): level <= 3 ? 24 : 16
        case (.list(let from), .list(let to)): to <= 1 ? 8 : (to > from ? 6 : 4)
        case (.paragraph, .list): 8
        case (.rich, _), (_, .rich): 16
        default: 12
        }
        return gap * scale
    }

    static func naturalLineHeight(font: NSFont) -> CGFloat {
        font.ascender - font.descender + max(0, font.leading)
    }

    /// Measure one shaped line with its actual fallback runs. Never impose a
    /// maximum height on attachments, combining marks, or tall math glyphs.
    static func naturalLineHeight(text: NSAttributedString) -> CGFloat {
        guard text.length > 0 else { return 0 }
        let line = CTLineCreateWithAttributedString(text)
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        var leading: CGFloat = 0
        CTLineGetTypographicBounds(line, &ascent, &descent, &leading)
        return ascent + descent + max(0, leading)
    }

    static func extraLineSpacing(font: NSFont, target: CGFloat) -> CGFloat {
        let base = font.ascender.rounded() + ceil(-font.descender) + ceil(max(0, font.leading))
        return max(0, target - base)
    }
}

private struct ChatReadingEdges: Equatable, Sendable, LayoutValueKey {
    let first: ChatReadingRole?
    let last: ChatReadingRole?
    static let defaultValue = Self(first: .rich, last: .rich)
}

extension View {
    /// Publish the parsed edges to the enclosing layout without reparsing
    /// Markdown, materializing lazy sections or putting source text in a cache.
    func chatReadingEdges(first: ChatReadingRole?, last: ChatReadingRole?) -> some View {
        layoutValue(key: ChatReadingEdges.self, value: .init(first: first, last: last))
    }
}

/// The natural heights of asynchronous children can change independently of
/// their message. Walk the current children for both sizing and placement.
struct ChatReadingStack: Layout {
    let metrics: ChatReadingMetrics

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? metrics.columnWidth
        return CGSize(width: width, height: arrange(subviews, width: width, origin: nil))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        _ = arrange(subviews, width: bounds.width, origin: bounds.origin)
    }

    private func arrange(_ children: Subviews, width: CGFloat, origin: CGPoint?) -> CGFloat {
        let proposal = ProposedViewSize(width: width, height: nil)
        var previous: ChatReadingRole?
        var y: CGFloat = 0
        for child in children {
            let height = child.sizeThatFits(proposal).height
            let edges = child[ChatReadingEdges.self]
            guard height > 0, let first = edges.first, let last = edges.last else {
                if let origin { child.place(at: origin, proposal: .zero) }
                continue
            }
            y += metrics.spacing(from: previous, to: first)
            if let origin {
                child.place(at: CGPoint(x: origin.x, y: origin.y + y), proposal: proposal)
            }
            y += height
            previous = last
        }
        return y
    }
}

/// Cap only the proposal. Short questions should hug their text, while long
/// questions wrap to a fraction of the actual reading column.
struct ChatQuestionLayout: Layout {
    let metrics: ChatReadingMetrics

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let bubble = subviews.first else { return .zero }
        let width = min(metrics.columnWidth, proposal.width ?? metrics.columnWidth)
        return CGSize(width: width, height: bubble.sizeThatFits(limit(width)).height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: CGPoint(x: bounds.maxX, y: bounds.minY), anchor: .topTrailing,
                              proposal: limit(bounds.width))
    }

    private func limit(_ width: CGFloat) -> ProposedViewSize {
        ProposedViewSize(width: metrics.bubbleWidth(in: width), height: nil)
    }
}
