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
        var trimmed = form
        trimmed.name = form.name.trimmed
        return (1...80).contains(trimmed.name.count) && trimmed != Fields(area)
            && !submitting && !workspace.isWorking && workspace.isConnected
    }

    private func save() {
        guard canSave else { return }
        submitting = true
        Task {
            defer { submitting = false }
            if let updated = await workspace.updateArea(id: area.id, name: form.name.trimmed, icon: form.icon, tint: form.tint) {
                form = Fields(updated)
            }
        }
    }

    var body: some View {
        Form {
            Section {
                AreaDetailsFields(name: $form.name, icon: $form.icon, tint: $form.tint,
                                  submitting: submitting, submitName: save)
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
                Text(L10n.text("Manage permissions, data, sharing, automations and memory."))
                    .desktopUIFont(.callout).foregroundStyle(.secondary)
            } header: {
                DesktopSectionHeader(L10n.text("Data & access"))
            }
        }
        .formStyle(.grouped)
        .sheet(isPresented: $contextSheet) { ContextSettingsSheet(workspace: workspace, area: area.id) }
        .onChange(of: Fields(area)) { previous, updated in
            if form == previous { form = updated }
        }
        .accessibilityIdentifier("area-settings")
    }

    private struct Fields: Equatable {
        var name: String
        var icon: AreaIcon
        var tint: AreaTint

        init(_ area: Area) {
            name = area.name
            icon = area.icon
            tint = area.tint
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
