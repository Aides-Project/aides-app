import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct DesktopPopoverStyleTests {
    private struct Probe: NSViewRepresentable {
        let view: NSView
        func makeNSView(context: Context) -> NSView { view }
        func updateNSView(_ nsView: NSView, context: Context) {}
    }

    @Test func popoverRestoresFlatButtonsAndRespectsLocalStyles() {
        for ui in [13, 20] {
            let typography = DesktopTypography(ui: ui)
            let plain = NSView(), link = NSView(), icon = NSView()
            let panel = DesktopPopoverScroll(size: .init(screen: .init(width: 640, height: 650),
                                                       preferred: 310, font: typography.uiSize)) {
                VStack {
                    Button {} label: { Color.clear.frame(width: 54, height: 10) }
                        .background(Probe(view: plain))
                    Button {} label: { Color.clear.frame(width: 54, height: 10) }
                        .desktopLink().background(Probe(view: link))
                    Button {} label: { Color.clear.frame(width: 10, height: 10) }
                        .buttonStyle(DesktopIconButtonStyle()).background(Probe(view: icon))
                }
            }
            .environment(\.desktopTypography, typography)
            .buttonStyle(.automatic)
            let host = NSHostingView(rootView: panel)
            host.setFrameSize(host.fittingSize)
            host.layoutSubtreeIfNeeded()
            #expect(plain.bounds.height == typography.controlHeight(28))
            #expect(link.bounds.height == 10)
            #expect(icon.bounds.height == typography.controlHeight(32))
        }
    }
}
