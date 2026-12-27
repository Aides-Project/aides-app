import SwiftUI

/// A single click opens the view (and may load its data). A double click
/// goes straight to settings, without opening the view underneath first.
struct SidebarPageShortcut: ViewModifier {
    let title: String
    let show: () -> Void
    let manage: () -> Void
    @Environment(\.isEnabled) private var enabled

    func body(content: Content) -> some View {
        content
            .highPriorityGesture(
                TapGesture(count: 2).exclusively(before: TapGesture()).onEnded { gesture in
                    guard enabled else { return }
                    switch gesture {
                    case .first: manage()
                    case .second: show()
                    }
                }
            )
            .onKeyPress(keys: [.return, .space], phases: .down) { press in
                guard enabled else { return .ignored }
                if press.key == .return, press.modifiers == .option { manage() }
                else if press.modifiers.isEmpty { show() }
                else { return .ignored }
                return .handled
            }
            .contextMenu { Button(title, action: manage).disabled(!enabled) }
            .accessibilityAction(named: Text(title)) { if enabled { manage() } }
    }
}
