import SwiftUI

extension View {
    /// An embedded editor reports drafts and work to the management host.
    /// Registering even a disabled sheet handler there would mask the host's
    /// own exit guard. Only a separate sheet owns the dimmed area.
    @ViewBuilder
    func accountEditorExit(inline: Bool = false, blocked: Bool, dirty: Bool,
                           requestClose: @escaping @MainActor () -> Void) -> some View {
        if inline {
            self
        } else {
            self.interactiveDismissDisabled(blocked || dirty)
                .modalBackdropDismiss(disabled: blocked, perform: requestClose)
        }
    }
}
