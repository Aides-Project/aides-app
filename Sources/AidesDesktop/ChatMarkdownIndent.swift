import AppKit
import SwiftUI

/// Resolve the hierarchy from the outside in. Only ancestor indentation is
/// compressed in narrow windows; the current ordinal always has room.
struct ChatMarkdownIndent {
    let advances: [CGFloat]
    let quotes: [Int]
    let marker: Int?

    init(_ containers: [ChatMarkdownDocument.Container], bodySize: CGFloat) {
        advances = containers.map { container in
            switch container {
            case .quote: return (0.95 + 3 / 16) * bodySize
            case .tasks: return 1.65 * bodySize
            case .unordered: return 1.48 * bodySize
            case .ordered(let digits):
                let font = NSFont.monospacedDigitSystemFont(ofSize: bodySize, weight: .medium)
                let label = String(repeating: "0", count: digits) + "."
                let width = (label as NSString).size(withAttributes: [.font: font]).width
                return max(1.8 * bodySize, ceil(width) + 0.68 * bodySize)
            }
        }
        quotes = containers.indices.filter { containers[$0] == .quote }
        marker = containers.lastIndex { $0 != .quote }
    }

    func offsets(width: CGFloat?) -> [CGFloat] {
        let natural = advances.reduce(0, +)
        let fixed = marker.map { advances[$0] } ?? 0
        let available = max(0, (width ?? .infinity) * 0.36 - fixed)
        let factor = min(1, available / max(1, natural - fixed))
        var offsets: [CGFloat] = [0]
        for (index, advance) in advances.enumerated() {
            offsets.append((offsets.last ?? 0) + advance * (index == marker ? 1 : factor))
        }
        return offsets
    }
}

private struct ChatMarkdownInsetLayout: Layout {
    let inset: ChatMarkdownIndent
    let markerHeight: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let view = subviews.first else { return .zero }
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil }
        let indent = inset.offsets(width: width).last ?? 0
        let child = view.sizeThatFits(.init(width: width.map { max(1, $0 - indent) }, height: nil))
        return CGSize(width: width ?? child.width + indent, height: max(markerHeight, child.height))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let view = subviews.first else { return }
        let offsets = inset.offsets(width: bounds.width)
        let indent = offsets.last ?? 0
        view.place(at: .init(x: bounds.minX + indent, y: bounds.minY), anchor: .topLeading,
                   proposal: .init(width: max(1, bounds.width - indent), height: bounds.height))
        for (line, index) in zip(subviews.dropFirst(), inset.quotes) {
            line.place(at: .init(x: bounds.minX + offsets[index], y: bounds.minY), anchor: .topLeading,
                       proposal: .init(width: 3, height: bounds.height))
        }
        if let index = inset.marker, let marker = subviews.last, markerHeight > 0 {
            marker.place(at: .init(x: bounds.minX + offsets[index], y: bounds.minY), anchor: .topLeading,
                         proposal: .init(width: inset.advances[index], height: markerHeight))
        }
    }
}

struct ChatMarkdownContainer<Content: View>: View {
    let block: ChatMarkdownDocument.Block
    let metrics: ChatReadingMetrics
    @ViewBuilder let content: () -> Content
    @Environment(\.desktopPalette) private var palette

    var body: some View {
        if block.ancestors.isEmpty {
            content()
        } else {
            let inset = ChatMarkdownIndent(block.ancestors, bodySize: metrics.bodySize)
            ChatMarkdownInsetLayout(inset: inset, markerHeight: block.listMarker == nil ? 0 : firstLineHeight) {
                content()
                    .frame(maxWidth: .infinity, alignment: .leading)
                ForEach(inset.quotes, id: \.self) { _ in
                    Rectangle().fill(palette.link.opacity(0.44)).frame(width: 3 * metrics.scale)
                        .accessibilityHidden(true)
                }
                if let value = block.listMarker {
                    marker(value)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                        .foregroundStyle(palette.secondary.color)
                }
            }
            .padding(.vertical, block.quoteDepth > 0 ? metrics.bodySize * 0.14 : 0)
            .accessibilityElement(children: .contain)
        }
    }

    private var firstLineHeight: CGFloat {
        if case .header(let level) = block.kind { return metrics.headingLineHeight(level: level) }
        return metrics.bodyLineHeight
    }

    @ViewBuilder private func marker(_ value: String) -> some View {
        if let done = block.checked {
            Image(systemName: done ? "checkmark.square" : "square")
                .font(.system(size: metrics.bodySize * 1.1))
                .accessibilityLabel(done ? L10n.text("Completed task") : L10n.text("Incomplete task"))
        } else if value == "•" {
            Circle().fill(block.listDepth == 1 ? palette.secondary.color : .clear)
                .overlay {
                    if block.listDepth > 1 { Circle().strokeBorder(lineWidth: metrics.scale) }
                }
                .frame(width: 0.3 * metrics.bodySize, height: 0.3 * metrics.bodySize)
                .padding(.leading, 0.40 * metrics.bodySize)
                .accessibilityLabel(Text(verbatim: value))
        } else {
            Text(verbatim: value)
                .font(.system(size: metrics.bodySize, weight: .medium))
                .monospacedDigit()
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .padding(.trailing, 0.68 * metrics.bodySize)
        }
    }
}
