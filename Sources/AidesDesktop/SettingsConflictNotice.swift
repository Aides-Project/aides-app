import SwiftUI

struct SettingsConflictNotice<Value: Equatable>: View {
    @Binding var field: SettingsFieldDraft<Value>
    let label: String
    var summary: String? = nil

    var body: some View {
        if field.conflict {
            VStack(alignment: .leading, spacing: 6) {
                Text(L10n.text("\(label) changed on another device. Review it before saving."))
                    .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
                if let summary, !summary.isEmpty {
                    Text(verbatim: summary).desktopUIFont(.callout)
                        .lineLimit(4).textSelection(.enabled).help(summary)
                }
                SettingsActions {
                    Button(L10n.text("Keep my draft")) { field.keepDraft() }
                    Button(L10n.text("Use synced value")) { field.useLatest() }
                }.buttonStyle(.desktopFlat)
            }
        }
    }
}
