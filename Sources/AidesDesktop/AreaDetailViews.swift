import AidesCore
import SwiftUI

struct AreaSettingsView: View {
    let workspace: Workspace
    let area: Area

    let browse: () -> Void
    @ViewState private var contextSheet = false
    @ViewState private var form: Fields
    @ViewState private var submitting = false

    init(workspace: Workspace, area: Area, browse: @escaping () -> Void = {}) {
        self.browse = browse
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
        Form {
            Section {
                AreaDetailsFields(name: $form.name.value, icon: $form.icon.value, tint: $form.tint.value,
                                  submitting: submitting, submitName: save)
                SettingsConflictNotice(field: $form.name, label: L10n.text("Area name"), summary: form.name.latest)
                SettingsConflictNotice(field: $form.icon, label: L10n.text("Icon"), summary: AreaIconCatalog.available.first { $0.id == form.icon.latest }?.label)
                SettingsConflictNotice(field: $form.tint, label: L10n.text("Area color"), summary: L10n.lookup(form.tint.latest.rawValue.capitalized))
                HStack {
                    Spacer()
                    Button(L10n.text("Save"), action: save)
                        .buttonStyle(.desktopFlatProminent)
                        .keyboardShortcut(.defaultAction)
                        .disabled(!canSave)
                }
            } header: {
                DesktopSectionHeader(L10n.text("General"))
            }

            AreaComponentsSection(workspace: workspace, area: area, browse: browse)
                .id(area.id)
            Section {
                Button(L10n.text("Configure components")) { contextSheet = true }
                Text(L10n.text("Manage permissions, data, automations and memory."))
                    .desktopUIFont(.callout).foregroundStyle(.secondary)
            } header: {
                DesktopSectionHeader(L10n.text("Data & access"))
            }
        }
        .formStyle(.grouped)
        .sheet(isPresented: $contextSheet) { ContextSettingsSheet(workspace: workspace, area: area.id) }
        .onChange(of: Fields(area)) { _, updated in form.receive(updated) }
        .preference(key: SettingsDraftKey.self, value: form.dirty)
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
