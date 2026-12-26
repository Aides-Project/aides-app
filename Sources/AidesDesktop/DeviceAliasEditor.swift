import AidesCore
import SwiftUI

struct DeviceAliasDraft {
    let original: DeviceAlias
    var value: String
    var dirty: Bool { value.trimmed != original.value }

    init(_ original: DeviceAlias) {
        self.original = original
        value = original.value
    }

    func request(workspace: UUID, board: DeviceBoard) -> DeviceCall? {
        guard dirty, DeviceAlias.valid(value.trimmed), board.aliases?.contains(original) == true else { return nil }
        var call = DeviceCall(.setAlias, workspace: workspace)
        call.target = original.id
        call.name = value.trimmed
        call.aliasRevision = original.revision
        return call
    }
}

struct DeviceAliasEditor: View {
    let files: DeviceSession
    let current: DeviceAlias
    @Binding var editing: Bool
    @ViewState private var draft: DeviceAliasDraft?
    @ViewState private var failed = false
    @ViewState private var saving = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            DesktopEditableField(L10n.text("Device alias"), text: Binding(
                get: { draft?.value ?? current.value }, set: { draft?.value = $0 }
            ), onBegin: {
                guard draft == nil else { return }
                draft = DeviceAliasDraft(current)
                editing = true
            }, onRevert: { [previous = draft] in
                draft = previous
                editing = previous != nil
            })
            .accessibilityIdentifier(editing ? "device-alias-input" : "device-alias-edit")
            .disabled(saving || (!editing && files.changingAccess))
            .preference(key: SettingsDraftKey.self, value: draft?.dirty == true)
            .preference(key: SettingsBusyKey.self, value: saving)
            if editing, let draft { actions(draft) }
        }
    }

    @ViewBuilder private func actions(_ draft: DeviceAliasDraft) -> some View {
        let stale = current.revision != draft.original.revision
        let valid = DeviceAlias.valid(draft.value.trimmed)
        if stale {
            Text(L10n.text("Another device changed this alias. Reload to see the latest value."))
                .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
        } else if failed {
            Text(L10n.text("The change could not be confirmed. Reload and check the current status."))
                .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
        } else if !valid {
            Text(L10n.text("Use a shorter alias without path separators, a leading dot or control characters."))
                .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
        } else {
            Text(L10n.text("Only this workspace uses the alias. Leave it blank to show the paired name."))
                .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
        }
        SettingsActions {
            Button(L10n.text("Cancel")) { finish() }
            if stale || failed {
                Button(L10n.text("Reload")) {
                    self.draft = DeviceAliasDraft(current)
                    failed = false
                    files.registration.retry()
                }
            } else {
                Button(L10n.text("Save")) {
                    guard !saving else { return }
                    saving = true
                    Task {
                        let saved = await files.saveAlias(draft)
                        saving = false
                        if saved { finish() } else { failed = true }
                    }
                }
                .accessibilityIdentifier("device-alias-save")
                .buttonStyle(.desktopFlatProminent)
                .disabled(!valid || !draft.dirty || files.changingAccess)
            }
        }
        .disabled(saving)
    }

    private func finish() {
        draft = nil
        editing = false
        failed = false
    }
}
