import SwiftUI

/// A single click opens the view (and may load its data). A double click
/// goes straight to settings, without opening the view underneath first.
struct SidebarPageShortcut {
    let title: String
    let show: () -> Void
    let manage: () -> Void
}

struct SidebarPageFocus: View {
    let palette: DesktopPalette
    let selected: Bool

    var body: some View {
        Capsule()
            .fill(palette.focus)
            .frame(width: palette.increased ? 4 : 3, height: 16)
            .padding(1)
            .background {
                // Give the focus mark a known adjacent color even over
                // translucent material. The selection is already opaque.
                if !selected { Capsule().fill(palette.sidebar.color) }
            }
            .clipped()
            .padding(.leading, 1)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

struct SidebarPageInteraction: ViewModifier {
    let shortcut: SidebarPageShortcut
    let selected: Bool
    @Environment(\.isEnabled) private var enabled
    @Environment(\.appearsActive) private var active
    @Environment(\.desktopPalette) private var palette
    @FocusState private var focused: Bool
    @AccessibilityFocusState private var readerFocused: Bool

    func body(content: Content) -> some View {
        content
            // Keep the page in the key loop, but don't let a click leave
            // AppKit's rectangular focus ring around the rounded selection.
            .focusable(enabled)
            .focusEffectDisabled()
            .focused($focused)
            .accessibilityFocused($readerFocused)
            .overlay(alignment: .leading) {
                if active && focused && enabled {
                    SidebarPageFocus(palette: palette, selected: selected)
                }
            }
            .highPriorityGesture(
                TapGesture(count: 2).exclusively(before: TapGesture()).onEnded { gesture in
                    guard enabled else { return }
                    if !readerFocused { focused = false }
                    switch gesture {
                    case .first: shortcut.manage()
                    case .second: shortcut.show()
                    }
                }
            )
            .onKeyPress(keys: [.return, .space], phases: .down) { press in
                guard enabled else { return .ignored }
                if press.key == .return, press.modifiers == .option { shortcut.manage() }
                else if press.modifiers.isEmpty { shortcut.show() }
                else { return .ignored }
                return .handled
            }
            .contextMenu { Button(shortcut.title, action: shortcut.manage).disabled(!enabled) }
            .accessibilityAction(named: Text(shortcut.title)) { if enabled { shortcut.manage() } }
    }
}
