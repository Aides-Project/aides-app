import SwiftUI

/// Keep the same controls (and any open popover) alive while resizing.
/// Only the model can shrink. Below a readable width it moves with Send.
struct ChatComposerToolbar: Layout {
    let minimumModelWidth: CGFloat
    private let spacing: CGFloat = 4

    private func frames(for width: CGFloat?, subviews: Subviews) -> [CGRect] {
        let leading = subviews[0].sizeThatFits(.unspecified)
        let model = subviews[1].sizeThatFits(.unspecified)
        let send = subviews[2].sizeThatFits(.unspecified)
        let ideal = leading.width + model.width + send.width + 2 * spacing
        let available = width.flatMap { $0.isFinite ? $0 : nil } ?? ideal
        let remaining = available - leading.width - send.width - 2 * spacing
        let stacked = remaining < min(model.width, minimumModelWidth)
        let modelWidth = min(model.width, max(0, stacked ? available - send.width - spacing : remaining))
        let rowHeight = max(model.height, send.height, stacked ? 0 : leading.height)
        let top = stacked ? leading.height + spacing : 0
        let sendX = available - send.width
        return [
            CGRect(origin: CGPoint(x: 0, y: stacked ? 0 : (rowHeight - leading.height) / 2), size: leading),
            CGRect(x: sendX - spacing - modelWidth, y: top + (rowHeight - model.height) / 2,
                   width: modelWidth, height: model.height),
            CGRect(origin: CGPoint(x: sendX, y: top + (rowHeight - send.height) / 2), size: send)
        ]
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let frames = frames(for: proposal.width, subviews: subviews)
        return CGSize(width: frames[2].maxX, height: frames.map(\.maxY).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (view, frame) in zip(subviews, frames(for: bounds.width, subviews: subviews)) {
            view.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                       anchor: .topLeading, proposal: ProposedViewSize(frame.size))
        }
    }
}

struct ChatToolbarSelector: View {
    let title: String
    var warning = false
    let action: () -> Void
    @FocusState private var focused: Bool

    var body: some View {
        Button(action: action) {
            Text(verbatim: title)
                .desktopUIFont(.body, weight: .regular)
                .fontWeight(.regular)
                .lineLimit(1)
                .truncationMode(.middle)
                .padding(.horizontal, 6)
                .frame(minHeight: 28)
        }
        .buttonStyle(ChatToolbarButtonStyle(warning: warning, focused: focused))
        .focusEffectDisabled()
        .focused($focused)
    }
}

struct ChatToolbarButtonStyle: ButtonStyle {
    var warning = false
    var focused = false
    @Environment(\.desktopPalette) private var palette
    @Environment(\.isEnabled) private var enabled
    @Environment(\.appearsActive) private var active
    @ViewState private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        let fill: Color = if enabled && configuration.isPressed {
            palette.selection.background
        } else if enabled && active && hovered {
            palette.hover.background
        } else {
            .clear
        }
        configuration.label
            .foregroundStyle(!enabled ? palette.secondary.color : warning ? palette.warning : palette.text.color)
            .background(fill, in: shape)
            .overlay {
                if enabled && active && focused {
                    shape.strokeBorder(palette.focus, lineWidth: 1).allowsHitTesting(false)
                }
            }
            .contentShape(shape)
            .onHover { hovered = $0 }
    }
}

struct ChatSendIcon: View {
    static let symbol = "arrow.up.to.line.compact"

    var body: some View {
        Image(systemName: Self.symbol).desktopUIFont(.title3, weight: .semibold)
    }
}

struct ChatSendButtonStyle: ButtonStyle {
    @Environment(\.desktopPalette) private var palette
    @Environment(\.isEnabled) private var enabled
    @Environment(\.appearsActive) private var active
    @ViewState private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        let pair = palette.action(hovered: active && hovered, pressed: configuration.isPressed, enabled: enabled)
        configuration.label
            .foregroundStyle(pair.foreground)
            .frame(width: 32, height: 32)
            .background(pair.background, in: .circle)
            .contentShape(.circle)
            .onHover { hovered = $0 }
    }
}
