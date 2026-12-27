import AppKit
import SwiftUI

/// The timeline should stop following the tail when a reader opens a result.
struct ChatOpenBlockKey: PreferenceKey {
    static let defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) {
        let open = nextValue()
        value = value || open
    }
}

struct ChatBlockFrame<Content: View>: View {
    @Environment(\.desktopPalette) private var palette
    let context: ChatBlockContext
    let content: (ChatBlockContext) -> Content

    @ViewState private var anchor = ChatReadingAnchor()
    @ViewState private var open = false
    @ViewState private var widths = ChatReadingWidths()
    @ViewState private var hovered = false
    @ViewState private var pan = ScrollPosition(x: 0)
    @FocusState private var buttonFocused: Bool
    @AccessibilityFocusState private var readerFocused: Bool
    @ViewState private var restoreReader = false

    init(context: ChatBlockContext, @ViewBuilder content: @escaping (ChatBlockContext) -> Content) {
        self.context = context
        self.content = content
    }

    // These renderers manage their own pan/zoom viewport. A second scrollable
    // 960-point canvas would hide the right side on compact windows.
    private var fitsViewport: Bool { ["chart", "mermaid", "gallery"].contains(context.block.kind) }

    var body: some View {
        // Moving an NSHostingView to a sheet also tears down its SwiftUI
        // state. Keep this exact subtree alive, including its selection,
        // filters, and any in-flight lease-bound reads.
        VStack(alignment: .trailing, spacing: 4) {
            Button(action: toggle) {
                Label(open ? L10n.text("Back to chat") : L10n.text("Expand result"),
                      systemImage: open ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                    .desktopUIFont(.callout)
                    .padding(.horizontal, 6)
                    .frame(minHeight: 26)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hovered = $0 }
            .background(hovered || buttonFocused ? palette.hover.background : .clear, in: .rect(cornerRadius: 6))
            .keyboardShortcut(open ? KeyboardShortcut.cancelAction : nil)
            .foregroundStyle(open || hovered || buttonFocused ? palette.text.color : palette.secondary.color)
            .help(open ? L10n.text("Back to chat") : L10n.text("Expand result"))
            .focused($buttonFocused)
            .accessibilityFocused($readerFocused)
            .accessibilityIdentifier(open ? "chat-close-result" : "chat-expand-result")
            .onKeyPress(.return) {
                guard buttonFocused else { return .ignored }
                toggle()
                return .handled
            }
            .onKeyPress(keys: [.leftArrow, .rightArrow]) { event in
                guard buttonFocused, open, !fitsViewport, event.modifiers.isEmpty,
                      let target = widths.page(from: anchor.horizontal, forward: event.key == .rightArrow) else {
                    return .ignored
                }
                pan.scrollTo(x: target)
                return .handled
            }

            ScrollView(.horizontal) {
                content(open ? context.expanded : context)
                    .frame(width: widths.content(expanded: open, fit: fitsViewport),
                           alignment: .leading)
            }
            .scrollPosition($pan)
            .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.x } action: { _, x in
                anchor.horizontal = x
            }
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            .frame(width: widths.container(expanded: open))
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .center)
        }
        .frame(maxWidth: .infinity)
        .background { ChatAnchorView(anchor: anchor).allowsHitTesting(false).accessibilityHidden(true) }
        .onGeometryChange(for: ChatReadingWidths.self) { proxy in
            ChatReadingWidths(row: proxy.size.width, viewport: proxy.bounds(of: .scrollView)?.width)
        } action: { widths = $0 }
        .preference(key: ChatOpenBlockKey.self, value: open)
        .onChange(of: open) { _, expanded in
            if expanded { anchor.reveal() } else { anchor.restore() }
        }
        .onDisappear { anchor.cancel() }
    }

    private func toggle() {
        guard context.isVisible else { return }
        if open {
            pan.scrollTo(x: 0)
            if restoreReader { readerFocused = true }
        } else {
            restoreReader = readerFocused
            anchor.remember()
        }
        buttonFocused = true
        open.toggle()
    }
}

struct ChatReadingWidths: Equatable {
    private let row: CGFloat?
    private let available: CGFloat?

    init(row: CGFloat = 0, viewport: CGFloat? = nil) {
        guard row.isFinite, row > 0 else {
            self.row = nil
            available = nil
            return
        }
        self.row = row
        // Keep the rail and both edges outside the enlarged result.
        let measured = viewport.flatMap { $0.isFinite ? $0 : nil } ?? row
        available = max(row, min(1440, measured - 96))
    }

    func page(from x: CGFloat, forward: Bool) -> CGFloat? {
        guard let available, let full = content(expanded: true), full > available, x.isFinite else { return nil }
        return max(0, min(full - available, x + (forward ? 1 : -1) * available * 0.8))
    }

    func container(expanded: Bool) -> CGFloat? { expanded ? available : row }
    func content(expanded: Bool, fit: Bool = false) -> CGFloat? {
        guard expanded, let available else { return row }
        return fit ? available : max(960, available)
    }
}

/// Save the actual row offset, not the estimated height of preceding lazy
/// messages. Never apply it to another chat or to a recycled scroll view.
@MainActor
final class ChatReadingAnchor {
    var horizontal: CGFloat = 0
    weak var row: NSView?
    private weak var document: NSView?
    private var offset: CGFloat?

    func remember() {
        cancel()
        guard let row, let scroll = row.enclosingScrollView, let document = scroll.documentView else { return }
        self.document = document
        offset = row.convert(row.bounds, to: document).minY - scroll.contentView.bounds.minY
    }

    func cancel() {
        offset = nil
        document = nil
    }

    func reveal() {
        guard let offset else { return }
        // Leave the chat title visible, even for a row taller than the viewport.
        move(to: min(76, max(64, offset)))
    }

    func restore() {
        defer { cancel() }
        if let offset { move(to: offset) }
    }

    private func move(to offset: CGFloat) {
        guard let row, let scroll = row.enclosingScrollView, let document, scroll.documentView === document else { return }
        let clip = scroll.contentView
        var bounds = clip.bounds
        bounds.origin.y = row.convert(row.bounds, to: document).minY - offset
        let point = clip.constrainBoundsRect(bounds).origin
        guard point.y.isFinite, abs(point.y - clip.bounds.minY) > 0.5 else { return }
        clip.scroll(to: point)
        scroll.reflectScrolledClipView(clip)
    }
}

private struct ChatAnchorView: NSViewRepresentable {
    let anchor: ChatReadingAnchor
    func makeNSView(context: Context) -> NSView { NSView() }
    func updateNSView(_ view: NSView, context: Context) { anchor.row = view }
}
