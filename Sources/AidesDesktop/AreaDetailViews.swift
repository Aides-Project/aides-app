import AidesCore
import SwiftUI

struct AreaSettingsView: View {
    let workspace: Workspace
    let area: Area

    @ViewState private var contextSheet = false
    @ViewState private var form: Fields

    init(workspace: Workspace, area: Area) {
        self.workspace = workspace
        self.area = area
        _form = ViewState(initialValue: Fields(area))
    }

    var body: some View {
        Form {
            Section(L10n.text("General")) {
                AreaDetailsFields(name: $form.name, icon: $form.icon, tint: $form.tint)
                HStack {
                    Spacer()
                    Button(L10n.text("Save")) {
                        Task {
                            if let updated = await workspace.updateArea(id: area.id, name: form.name.trimmed, icon: form.icon, tint: form.tint) {
                                form = Fields(updated)
                            }
                        }
                    }
                    .buttonStyle(.desktopFlatProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(form.name.trimmed.isEmpty || form.name.trimmed.count > 80
                              || form == Fields(area) || workspace.isWorking || !workspace.isConnected)
                }
            }

            Section(L10n.text("Components")) {
                Button(L10n.text("Add Components")) { contextSheet = true }
                Text(L10n.text("Manage bindings, memory and standing instructions.")).foregroundStyle(.secondary)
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
