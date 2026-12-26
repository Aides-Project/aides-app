import AppKit
import SwiftUI

struct ChatSidebarSize {
    let minimum: CGFloat
    var maximum: CGFloat { minimum * 2.1 }

    init(windowWidth: CGFloat) {
        minimum = min(244, max(188, windowWidth * 0.24))
    }

    func clampedWidth(_ width: CGFloat) -> CGFloat {
        min(maximum, max(minimum, width))
    }

    func snapsClosed(at proposedWidth: CGFloat) -> Bool {
        // A small overdrag keeps resizing at the minimum from accidentally closing the list.
        proposedWidth < minimum - 14
    }
}

struct ChatSidebarDivider: View {
    @Environment(\.appearsActive) private var active
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.desktopPalette) private var palette
    let width: CGFloat
    let size: ChatSidebarSize
    let resize: (CGFloat) -> Void
    let collapse: () -> Void

    @State private var initialWidth: CGFloat?
    @State private var isHovering = false

    var body: some View {
        let highlighted = isEnabled && active && (isHovering || initialWidth != nil)
        Rectangle()
            .fill(.clear)
            .overlay {
                Rectangle()
                    .fill(highlighted ? palette.focus : palette.edge.color)
                    .frame(width: highlighted ? 2 : 1)
            }
            .background(CursorRegion().allowsHitTesting(false))
            .frame(width: 12)
            .contentShape(.rect)
            .onHover { isHovering = $0 }
            .gesture(
                DragGesture(minimumDistance: 2, coordinateSpace: .global)
                    .onChanged { value in
                        let start = initialWidth ?? width
                        initialWidth = start
                        resize(size.clampedWidth(start + value.translation.width))
                    }
                    .onEnded { value in
                        guard let start = initialWidth else { return }
                        initialWidth = nil
                        let proposed = start + value.translation.width
                        if size.snapsClosed(at: proposed) {
                            collapse()
                        } else {
                            resize(size.clampedWidth(proposed))
                        }
                    }
            )
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(L10n.text("Chat list width"))
            .accessibilityValue("\(Int(width.rounded()))")
            .accessibilityAdjustableAction { adjustment in
                switch adjustment {
                case .increment: resize(size.clampedWidth(width + 16))
                case .decrement:
                    if width <= size.minimum { collapse() }
                    else { resize(size.clampedWidth(width - 16)) }
                @unknown default: break
                }
            }
            .accessibilityIdentifier("chat-list-divider")
    }

    private struct CursorRegion: NSViewRepresentable {
        func makeNSView(context: Context) -> ResizeCursorView { ResizeCursorView() }
        func updateNSView(_ view: ResizeCursorView, context: Context) {}
    }

    private final class ResizeCursorView: NSView {
        override func resetCursorRects() {
            super.resetCursorRects()
            addCursorRect(bounds, cursor: .columnResize)
        }
    }
}
