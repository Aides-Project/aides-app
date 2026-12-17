import AidesCore
import SwiftUI

struct AreaDetailsFields: View {
    @Binding var name: String
    @Binding var icon: AreaIcon

    @Binding var tint: AreaTint
    var submitName: () -> Void = {}
    @ViewState private var search = ""
    @AppStorage("aides.recentAreaIcons") private var recent = ""

    private var matches: [AreaIcon] {
        let term = search.trimmed
        let books = recent.split(separator: ",").compactMap { AreaIcon(rawValue: String($0)) }
        return (books + AreaIcon.allCases.filter { !books.contains($0) }).filter {
            term.isEmpty || $0.rawValue.localizedStandardContains(term) || $0.label.localizedStandardContains(term) ||
                L10n.lookup($0.label).localizedStandardContains(term)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            TextField(L10n.text("Name"), text: $name)
                .textFieldStyle(.roundedBorder).accessibilityIdentifier("area-name")
                .onSubmit(submitName)
            HStack {
                Label(L10n.text("Icon"), systemImage: icon.rawValue)
                    .desktopUIFont(.callout, weight: .medium)
                TextField(L10n.text("Search icons"), text: $search)
                    .textFieldStyle(.roundedBorder)
            }
            let options = matches
            if options.isEmpty {
                Text(L10n.text("No matching icons")).foregroundStyle(.secondary)
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 33), spacing: 6)], alignment: .leading, spacing: 6) {
                        ForEach(options) { option in
                            Button { icon = option } label: {
                                Image(systemName: option.rawValue)
                                    .desktopUIFont(.body)
                                    .frame(width: 33, height: 32)
                                    .background(icon == option ? DesktopSurface.selection : .clear, in: .rect(cornerRadius: 6))
                                    .contentShape(.rect)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(L10n.lookup(option.label))
                            .accessibilityAddTraits(icon == option ? .isSelected : [])
                            .help(L10n.lookup(option.label))
                            .accessibilityIdentifier("area-icon-\(option.rawValue)")
                        }
                    }.padding(4)
                }.frame(height: 150)
            }
            HStack(spacing: 6) {
                ForEach(AreaTint.allCases) { option in
                    Button { tint = option } label: {
                        Image(systemName: tint == option ? "checkmark.circle.fill" : "circle.fill")
                            .font(.system(size: 18))
                            .foregroundStyle(option.color)
                            .frame(width: 27, height: 27)
                            .contentShape(.rect)
                    }.buttonStyle(.plain)
                        .accessibilityLabel(L10n.lookup(option.rawValue.capitalized))
                        .help(L10n.lookup(option.rawValue.capitalized))
                        .accessibilityAddTraits(tint == option ? .isSelected : [])
                }
            }.accessibilityElement(children: .contain).accessibilityLabel(L10n.text("Area color"))
        }
        .onDisappear {
            let previous = recent.split(separator: ",").map(String.init).filter { $0 != icon.rawValue }
            recent = ([icon.rawValue] + previous.prefix(5)).joined(separator: ",")
        }
    }
}

extension AreaTint {
    var color: Color {
        switch self {
        case .monochrome: .primary
        case .red: .red
        case .orange: .orange
        case .green: .green
        case .teal: .teal
        case .blue: .blue
        case .purple: .purple
        case .pink: .pink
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
    @ViewState private var tint = AreaTint.monochrome

    @ViewState private var submitting = false

    private func create() {
        guard !submitting, !workspace.isWorking, !name.trimmed.isEmpty, name.trimmed.count <= 80 else { return }
        submitting = true
        Task {
            defer { submitting = false }
            if let id = await workspace.createArea(name: name.trimmed, icon: icon, tint: tint) {
                dismiss()
                onCreated(id)
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            PageHeading(L10n.text("New Area"))
            AreaDetailsFields(name: $name, icon: $icon, tint: $tint, submitName: create)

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
                Button(L10n.text("Create"), action: create)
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

    @ViewState private var submitting = false

    private func create() {
        guard !submitting, !workspace.isWorking, !name.trimmed.isEmpty, name.trimmed.count <= 120 else { return }
        submitting = true
        Task {
            defer { submitting = false }
            if await workspace.createProject(name: name.trimmed, areaID: areaID) { dismiss() }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            PageHeading(L10n.text("New Project"))
            TextField(L10n.text("Name"), text: $name)
                .textFieldStyle(.roundedBorder)
                .onSubmit(create)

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
                Button(L10n.text("Create"), action: create)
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
