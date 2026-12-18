import AidesCore
import SwiftUI

struct AreaDetailsFields: View {
    @Binding var name: String
    @Binding var icon: AreaIcon
    @Binding var tint: AreaTint
    var submitting: Bool
    var submitName: () -> Void
    var focusOnOpen = false

    @Environment(\.desktopPalette) private var palette
    @ViewState private var search = ""
    @ViewState private var category = AreaIconCategory.all
    @ViewState private var browsing: AreaIcon?
    @ViewState private var filtered: AreaIcon?
    @ViewState private var columns = 9
    @AppStorage(AreaIconCatalog.recentKey) private var recent = ""
    @FocusState private var focus: Field?
    private enum Field { case name, search }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: icon.displaySymbol)
                    .foregroundStyle(palette.areaIcon(tint).color)
                    .frame(width: 20)
                    .accessibilityHidden(true)
                TextField(L10n.text("Area name"), text: $name, prompt: Text(L10n.text("Area name")))
                    .labelsHidden()
                    .multilineTextAlignment(.leading)
                    .accessibilityLabel(L10n.text("Area name"))
                    .accessibilityIdentifier("area-name")
                    .focused($focus, equals: .name)
                    .onSubmit(submitName)
            }
            .desktopInput(.name)
            if name.trimmed.count > 80 {
                Text(L10n.text("Use up to 80 characters.")).desktopUIFont(.callout).foregroundStyle(palette.warning)
            }
            HStack(spacing: 8) {
                Text(L10n.text("Icon")).desktopUIFont(.body, weight: .medium)
                categoryMenu
                Spacer(minLength: 0)
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                    TextField(L10n.text("Search icons"), text: $search, prompt: Text(L10n.text("Search icons")))
                        .labelsHidden()
                        .multilineTextAlignment(.leading)
                        .accessibilityLabel(L10n.text("Search icons"))
                        .accessibilityIdentifier("area-icon-search")
                        .focused($focus, equals: .search)
                        .onSubmit { focus = .search }
                    DesktopClearSearch(text: $search) { focus = .search }
                }
                .desktopUIFont(.callout)
                .desktopInput(.search)
                .frame(maxWidth: 184)
            }
            iconGrid
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 4) { colors }.fixedSize()
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 27), spacing: 4)], spacing: 4) { colors }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(L10n.text("Area color"))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .disabled(submitting)
        .onAppear { if focusOnOpen { focus = .name } }
        .onChange(of: submitting) { _, busy in if !busy { focus = .name } }
    }

    private var categoryMenu: some View {
        Menu {
            Picker(L10n.text("Icon category"), selection: $category) {
                ForEach(AreaIconCategory.allCases) { item in Text(item.label).tag(item) }
            }.pickerStyle(.inline)
        } label: {
            Text(category.label).lineLimit(1).desktopUIFont(.callout)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .desktopSelectionControl()
        .accessibilityLabel(L10n.text("Icon category"))
        .accessibilityValue(category.label)
        .accessibilityIdentifier("area-icon-category")
        .help(L10n.text("Icon category"))
        .onChange(of: category) { browsing = nil; filtered = nil }
    }

    private var iconGrid: some View {
        let options = AreaIconCatalog.results(category: category, search: search, recent: recent)
        let searching = !search.trimmed.isEmpty
        let compact = options.count <= columns * 2
        return ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 33), spacing: 6)], alignment: .leading, spacing: 6) {
                ForEach(options) { option in
                    let selected = icon == option.id
                    Button { icon = option.id } label: {
                        Image(systemName: option.id.rawValue)
                            .desktopUIFont(.body)
                            .frame(width: 33, height: 32)
                            .foregroundStyle(selected ? palette.selection.foreground : .primary)
                            .background(selected ? palette.selection.background : .clear, in: .rect(cornerRadius: 6))
                            .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(option.label)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .help(option.label)
                    .accessibilityIdentifier("area-icon-\(option.id.rawValue)")
                }
            }
            .scrollTargetLayout()
            .padding(4)
        }
        .scrollPosition(id: searching ? $filtered : $browsing, anchor: .top)
        .onChange(of: search) { filtered = nil }
        .onGeometryChange(for: Int.self) { max(1, Int(($0.size.width - 2) / 39)) } action: { columns = $0 }
        .frame(height: compact ? 78 : 154)
        .overlay {
            if options.isEmpty { Text(L10n.text("No matching icons")).foregroundStyle(.secondary) }
        }
    }

    private var colors: some View {
        ForEach(AreaTint.allCases) { option in
            Button { tint = option } label: {
                Circle()
                    .fill(option.color)
                    .frame(width: 18, height: 18)
                    .overlay {
                        if tint == option {
                            Image(systemName: "checkmark")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(palette.areaCheckmark(option).color)
                        }
                    }
                    .frame(width: 27, height: 27)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L10n.lookup(option.rawValue.capitalized))
            .help(L10n.lookup(option.rawValue.capitalized))
            .accessibilityAddTraits(tint == option ? .isSelected : [])
            .accessibilityIdentifier("area-tint-\(option.rawValue)")
        }
    }
}

extension DesktopPalette {
    // The swatch keeps the user's chosen hue. A thin glyph using that same
    // hue must remain legible even on the rail's selection background.
    func areaSwatch(_ tint: AreaTint) -> RGB {
        var values = EnvironmentValues()
        values.colorScheme = dark ? .dark : .light
        let value = tint.color.resolve(in: values)
        return RGB(Double(value.red), Double(value.green), Double(value.blue))
    }

    func areaIcon(_ tint: AreaTint) -> RGB {
        readable(areaSwatch(tint), on: selection.fill, target: increased ? 4.6 : 3.35, minimumMix: 0)
    }

    func areaCheckmark(_ tint: AreaTint) -> RGB {
        let fill = areaSwatch(tint)
        return text.contrast(with: fill) > surface.contrast(with: fill) ? text : surface
    }
}

extension AreaTint {
    var color: Color {
        switch self {
        case .monochrome: .primary
        case .red: .red
        case .orange: .orange
        case .yellow: .yellow
        case .green: .green
        case .mint: .mint
        case .teal: .teal
        case .blue: .blue
        case .indigo: .indigo
        case .purple: .purple
        case .pink: .pink
        case .brown: .brown
        }
    }
}

struct NewAreaSheet: View {
    let workspace: Workspace
    let onCreated: (UUID) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.desktopPalette) private var palette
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
            AreaDetailsFields(name: $name, icon: $icon, tint: $tint, submitting: submitting, submitName: create, focusOnOpen: true)

            if let error = workspace.error {
                Text(L10n.error(error))
                    .desktopUIFont(.callout)
                    .foregroundStyle(palette.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Spacer()
                Button(L10n.text("Cancel")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(submitting)
                Button(L10n.text("Create"), action: create)
                    .buttonStyle(.desktopFlatProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(submitting || name.trimmed.isEmpty || name.trimmed.count > 80 || workspace.isWorking)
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
    @Environment(\.desktopPalette) private var palette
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
                .desktopInput(.name)
                .onSubmit(create)

            if let error = workspace.error {
                Text(L10n.error(error))
                    .desktopUIFont(.callout)
                    .foregroundStyle(palette.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Spacer()
                Button(L10n.text("Cancel")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(submitting)
                Button(L10n.text("Create"), action: create)
                    .buttonStyle(.desktopFlatProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(submitting || name.trimmed.isEmpty || name.trimmed.count > 120 || workspace.isWorking)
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
