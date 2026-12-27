import SwiftUI

/// Like SettingsDraftKey, an idle child must never clear an active sibling.
struct SettingsBusyKey: PreferenceKey {
    static let defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) {
        value = value || nextValue()
    }
}

extension View {
    func managementDraftGuard<Target: Equatable>(
        dirty: Binding<Bool>, blocked: Binding<Bool>, pending: Binding<Target?>,
        message: String? = nil, discard: @escaping (Target) -> Void
    ) -> some View {
        modifier(ManagementDraftGuard(dirty: dirty, blocked: blocked, pending: pending, message: message, discard: discard))
    }
}

private struct ManagementDraftGuard<Target: Equatable>: ViewModifier {
    @Binding var dirty: Bool
    @Binding var blocked: Bool
    @Binding var pending: Target?
    let message: String?
    let discard: (Target) -> Void
    @Environment(\.dismiss) private var dismiss

    func body(content: Content) -> some View {
        content
            .onPreferenceChange(SettingsDraftKey.self) { dirty = $0 }
            .onPreferenceChange(SettingsBusyKey.self) { blocked = $0 }
            .interactiveDismissDisabled(blocked || pending != nil)
            .windowDismissBehavior(blocked || pending != nil ? .disabled : .automatic)
            .dismissalConfirmationDialog(L10n.text("Discard unsaved changes?"),
                                         shouldPresent: dirty && !blocked && pending == nil) {
                Button(L10n.text("Keep editing"), role: .cancel) {}
                Button(L10n.text("Discard changes"), role: .destructive) {
                    if !blocked && pending == nil { dismiss() }
                }
            } message: {
                if let message { Text(verbatim: message) }
            }
            .alert(L10n.text("Discard unsaved changes?"), isPresented: Binding(
                get: { pending != nil }, set: { if !$0 { pending = nil } }
            ), presenting: pending) { target in
                Button(L10n.text("Keep editing"), role: .cancel) { pending = nil }
                Button(L10n.text("Discard changes"), role: .destructive) {
                    if !blocked { discard(target) }
                }
            } message: { _ in
                if let message { Text(verbatim: message) }
            }
    }
}
