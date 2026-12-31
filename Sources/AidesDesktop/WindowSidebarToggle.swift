import AppKit
import SwiftUI

struct WindowSidebarToggle: View {
    @Environment(\.desktopPalette) private var palette
    @Environment(\.desktopTypography) private var typography
    @Binding var isExpanded: Bool
    @ViewState private var center = CGPoint(x: 96, y: 19.5)
    private var buttonSize: CGSize {
        CGSize(width: typography.controlHeight(28), height: typography.controlHeight(26))
    }

    var body: some View {
        PositionObserver(buttonWidth: buttonSize.width) { center = $0 }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .overlay(alignment: .topLeading) {
                Button { isExpanded.toggle() } label: {
                    Image(systemName: "sidebar.leading")
                        .desktopUIFont(.callout, weight: .medium)
                        .foregroundStyle(palette.glyph.color)
                        .frame(width: buttonSize.width, height: buttonSize.height)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .offset(x: center.x - buttonSize.width / 2, y: center.y - buttonSize.height / 2)
                .help(L10n.text("Toggle sidebar"))
                .accessibilityLabel(L10n.text("Toggle sidebar"))
                .accessibilityIdentifier("chat-sidebar-toggle")
                .keyboardShortcut("s", modifiers: [.command, .control])
            }
            .ignoresSafeArea(.container, edges: .top)
    }

    private struct PositionObserver: NSViewRepresentable {
        let buttonWidth: CGFloat
        let onPosition: (CGPoint) -> Void

        func makeNSView(context: Context) -> AnchorView {
            AnchorView(buttonWidth: buttonWidth, onPosition: onPosition)
        }

        func updateNSView(_ view: AnchorView, context: Context) {
            view.onPosition = onPosition
            view.buttonWidth = buttonWidth
        }
    }

    private final class AnchorView: NSView {
        var buttonWidth: CGFloat {
            didSet { if oldValue != buttonWidth { needsLayout = true } }
        }
        private var lastCenter: CGPoint?
        var onPosition: (CGPoint) -> Void

        init(buttonWidth: CGFloat, onPosition: @escaping (CGPoint) -> Void) {
            self.buttonWidth = buttonWidth
            self.onPosition = onPosition
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        override var isFlipped: Bool { true }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            NotificationCenter.default.removeObserver(self)
            super.viewWillMove(toWindow: newWindow)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            for name in [
                NSWindow.didEnterFullScreenNotification,
                NSWindow.didExitFullScreenNotification,
                NSWindow.didChangeScreenNotification,
                NSWindow.didResizeNotification
            ] {
                NotificationCenter.default.addObserver(self, selector: #selector(windowDidChange(_:)), name: name, object: window)
            }
            updatePosition()
        }

        override func layout() {
            super.layout()
            updatePosition()
        }

        @objc private func windowDidChange(_ notification: Notification) {
            updatePosition()
        }

        private func updatePosition() {
            guard let window else { return }
            let center: CGPoint
            if window.styleMask.contains(.fullScreen) {
                center = CGPoint(x: 26, y: 19.5)
            } else if let zoom = window.standardWindowButton(.zoomButton), zoom.window === window {
                let controls = convert(zoom.bounds, from: zoom)
                center = CGPoint(x: controls.maxX + 8 + buttonWidth / 2, y: controls.midY)
            } else {
                return
            }
            guard center != lastCenter else { return }
            lastCenter = center
            // SwiftUI state must be updated outside the AppKit layout pass.
            Task { @MainActor [weak self] in
                guard let self, lastCenter == center else { return }
                onPosition(center)
            }
        }
    }
}
