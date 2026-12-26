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
        if editing, let draft {
            let stale = current.revision != draft.original.revision
            let valid = DeviceAlias.valid(draft.value.trimmed)
            SettingsField(L10n.text("Device alias")) {
                TextField(L10n.text("Device alias"), text: Binding(
                    get: { self.draft?.value ?? "" }, set: { self.draft?.value = $0 }
                ))
                .labelsHidden().desktopInput()
                .accessibilityIdentifier("device-alias-input")
                .disabled(saving)
            }
            .preference(key: SettingsDraftKey.self, value: draft.dirty)
            .preference(key: SettingsBusyKey.self, value: saving)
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
                    .desktopUIFont(.caption).foregroundStyle(.secondary)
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
        } else {
            Button(L10n.text("Device alias")) {
                draft = DeviceAliasDraft(current)
                editing = true
            }
            .accessibilityIdentifier("device-alias-edit")
            .disabled(files.changingAccess)
        }
    }

    private func finish() {
        draft = nil
        editing = false
        failed = false
    }
}
