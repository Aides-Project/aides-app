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
    @ViewState private var reloadAfter: Int?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            DesktopEditableField(L10n.text("Device alias"), text: Binding(
                get: { draft?.value ?? current.value }, set: { value in
                    // Typing after requesting a reload supersedes the read.
                    reloadAfter = nil
                    draft?.value = value
                }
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
        .onChange(of: files.registration.successfulReads) {
            guard let reloadAfter, files.registration.successfulReads > reloadAfter, editing else { return }
            self.reloadAfter = nil
            draft = DeviceAliasDraft(current)
            failed = false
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
                    if stale && !files.registration.readFailed {
                        self.draft = DeviceAliasDraft(current)
                        failed = false
                    } else {
                        reloadAfter = files.registration.successfulReads
                        files.registration.retry()
                    }
                }
                .disabled(files.registration.checking)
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
                .disabled(!valid || !draft.dirty || files.changingAccess || files.registration.readFailed)
            }
        }
        .disabled(saving)
    }

    private func finish() {
        draft = nil
        editing = false
        reloadAfter = nil
        failed = false
    }
}
