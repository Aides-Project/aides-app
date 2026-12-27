import AidesCore
import SwiftUI

struct AreaSettingsView: View {
    let workspace: Workspace
    let area: Area

    @ViewState private var form: Fields
    @ViewState private var submitting = false

    init(workspace: Workspace, area: Area) {
        self.workspace = workspace
        self.area = area
        _form = ViewState(initialValue: Fields(area))
    }

    private var canSave: Bool {
        (1...80).contains(form.name.value.trimmed.count) && form.dirty && !form.conflict
            && form.matches(area) && !submitting && !workspace.isWorking && ChatSession(workspace) != nil
    }

    private func save() {
        guard canSave, let session = ChatSession(workspace) else { return }
        let edit = form
        submitting = true
        Task {
            defer { submitting = false }
            guard session == ChatSession(workspace) else { return }
            if let updated = await workspace.updateArea(id: area.id, name: edit.name.value.trimmed,
                    icon: edit.icon.value, tint: edit.tint.value, expected: area),
               session == ChatSession(workspace) {
                form = Fields(updated)
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    DesktopSectionHeader(L10n.text("Area details"))
                    AreaDetailsFields(name: $form.name.value, icon: $form.icon.value, tint: $form.tint.value,
                                      submitting: submitting, submitName: save, showNameHint: true,
                                      revertName: { [original = form] in form.revertName(to: original) })
                    SettingsConflictNotice(field: $form.name, label: L10n.text("Area name"), summary: form.name.latest)
                    SettingsConflictNotice(field: $form.icon, label: L10n.text("Icon"),
                                           summary: AreaIconCatalog.available.first { $0.id == form.icon.latest }?.label)
                    SettingsConflictNotice(field: $form.tint, label: L10n.text("Area color"),
                                           summary: L10n.lookup(form.tint.latest.rawValue.capitalized))
                    if let error = workspace.error {
                        Text(L10n.error(error)).foregroundStyle(DesktopWarning())
                    }
                }.frame(maxWidth: 640, alignment: .leading).padding(.horizontal, 18).padding(.vertical, 10)
            }.scrollBounceBehavior(.basedOnSize)
            if form.dirty || submitting {
                Divider()
                SettingsActions(alignment: .trailing) {
                    Button(L10n.text("Cancel")) { form = Fields(area) }
                        .buttonStyle(.desktopFlat).desktopUIFont(.body)
                        .disabled(!form.dirty || submitting)
                    Button(L10n.text("Save"), action: save)
                        .buttonStyle(.desktopFlatProminent)
                        .keyboardShortcut(.defaultAction)
                        .disabled(!canSave)
                        .accessibilityIdentifier("area-save")
                }.padding(14)
            }
        }.frame(maxWidth: .infinity)
        .onChange(of: Fields(area)) { _, updated in form.receive(updated) }
        .preference(key: SettingsDraftKey.self, value: form.dirty)
        .preference(key: SettingsBusyKey.self, value: submitting)
        .accessibilityIdentifier("area-settings")
    }

    struct Fields: Equatable {
        let id: UUID
        var name: SettingsFieldDraft<String>
        var icon: SettingsFieldDraft<AreaIcon>
        var tint: SettingsFieldDraft<AreaTint>

        init(_ area: Area) {
            id = area.id
            name = .init(area.name)
            icon = .init(area.icon)
            tint = .init(area.tint)
        }

        var dirty: Bool { name.value.trimmed != name.latest || icon.dirty || tint.dirty }
        var conflict: Bool { name.conflict || icon.conflict || tint.conflict }

        func matches(_ area: Area) -> Bool {
            area.id == id && name.latest == area.name && icon.latest == area.icon && tint.latest == area.tint
        }

        mutating func revertName(to original: Fields) {
            guard original.id == id else { return }
            // Esc only cancels this edit. Preserve peer changes and any
            // conflict that the user still needed to review before the edit.
            var restored = original.name
            restored.receive(name.latest)
            name = restored
        }

        mutating func receive(_ updated: Fields) {
            guard updated.id == id else { self = updated; return }
            name.receive(updated.name.latest)
            icon.receive(updated.icon.latest)
            tint.receive(updated.tint.latest)
        }
    }
}

#if DEBUG
#Preview("Area dashboard") {
    WorkspaceCanvas(location: .area(CanvasExamples.area.id))
}

#Preview("Area settings") {
    WorkspaceCanvas(location: .area(CanvasExamples.area.id), page: .areaSettings)
}
#endif
