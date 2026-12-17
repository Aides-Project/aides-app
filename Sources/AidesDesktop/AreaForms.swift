import AidesCore
import SwiftUI

struct AreaDetailsFields: View {
    @Binding var name: String
    @Binding var icon: AreaIcon

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            TextField(L10n.text("Name"), text: $name)
                .textFieldStyle(.roundedBorder)
            Text(L10n.text("Icon"))
                .desktopUIFont(.callout, weight: .medium)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 33), spacing: 6)], alignment: .leading, spacing: 6) {
                ForEach(AreaIcon.allCases) { option in
                    Button {
                        icon = option
                    } label: {
                        Image(systemName: option.rawValue)
                            .desktopUIFont(.body)
                            .frame(width: 33, height: 32)
                            .background(icon == option ? DesktopSurface.selection : .clear,
                                        in: .rect(cornerRadius: 6))
                            .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(L10n.lookup(option.label))
                    .accessibilityAddTraits(icon == option ? .isSelected : [])
                    .help(L10n.lookup(option.label))
                    .accessibilityIdentifier("area-icon-\(option.rawValue)")
                }
            }
        }
    }
}

private extension AreaIcon {
    var label: String {
        switch self {
        case .folder: "Folder"
        case .briefcase: "Briefcase"
        case .book: "Book"
        case .star: "Star"
        case .heart: "Heart"
        case .house: "House"
        case .leaf: "Leaf"
        case .sparkles: "Sparkles"
        case .graduationCap: "Graduation Cap"
        case .hammer: "Hammer"
        case .paintbrush: "Paintbrush"
        case .globe: "Globe"
        case .calendar: "Calendar"
        case .clock: "Clock"
        case .tray: "Tray"
        case .bookmark: "Bookmark"
        case .camera: "Camera"
        case .film: "Film"
        case .headphones: "Headphones"
        case .bicycle: "Bicycle"
        case .car: "Car"
        case .airplane: "Airplane"
        case .sun: "Sun"
        case .mountain: "Mountain"
        case .pencil: "Design"
        case .code: "Code"
        case .chart: "Chart"
        case .wallet: "Wallet"
        case .people: "People"
        case .lightbulb: "Lightbulb"
        case .desktopcomputer: "Computer"
        case .gamecontroller: "Games"
        case .map: "Map"
        case .building: "Building"
        case .message: "Message"
        case .flag: "Flag"
        }
    }
}

struct NewAreaSheet: View {
    let workspace: Workspace
    let onCreated: (UUID) -> Void

    @Environment(\.dismiss) private var dismiss
    @ViewState private var name = ""
    @ViewState private var icon = AreaIcon.folder

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            PageHeading(L10n.text("New Area"))
            AreaDetailsFields(name: $name, icon: $icon)

            if let error = workspace.error {
                Text(L10n.error(error))
                    .desktopUIFont(.callout)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Spacer()
                Button(L10n.text("Cancel")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(L10n.text("Create")) {
                    Task {
                        if let id = await workspace.createArea(name: name.trimmed, icon: icon) {
                            dismiss()
                            onCreated(id)
                        }
                    }
                }
                .buttonStyle(.desktopFlatProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(name.trimmed.isEmpty || name.trimmed.count > 80 || workspace.isWorking)
            }
        }
        .padding(22)
        .frame(width: 415)
        .accessibilityIdentifier("new-area-sheet")
    }
}

struct NewProjectSheet: View {
    let workspace: Workspace
    let areaID: UUID

    @Environment(\.dismiss) private var dismiss
    @ViewState private var name = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            PageHeading(L10n.text("New Project"))
            TextField(L10n.text("Name"), text: $name)
                .textFieldStyle(.roundedBorder)

            if let error = workspace.error {
                Text(L10n.error(error))
                    .desktopUIFont(.callout)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Spacer()
                Button(L10n.text("Cancel")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(L10n.text("Create")) {
                    Task {
                        if await workspace.createProject(name: name.trimmed, areaID: areaID) {
                            dismiss()
                        }
                    }
                }
                .buttonStyle(.desktopFlatProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(name.trimmed.isEmpty || name.trimmed.count > 120 || workspace.isWorking)
            }
        }
        .padding(22)
        .frame(width: 415)
        .accessibilityIdentifier("new-project-sheet")
    }
}

#if DEBUG
#Preview("New area") {
    NewAreaSheet(workspace: CanvasExamples.makeWorkspace(), onCreated: { _ in })
        .buttonStyle(.desktopFlat)
}

#Preview("New project") {
    NewProjectSheet(workspace: CanvasExamples.makeWorkspace(), areaID: CanvasExamples.area.id)
        .buttonStyle(.desktopFlat)
}
#endif
