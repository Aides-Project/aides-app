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
    @ViewState private var fieldWidth: CGFloat = 371
    @Environment(\.desktopTypography) private var typography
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
            let stacked = fieldWidth < 332 + max(0, typography.uiSize - 13) * 18
            let layout = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
                                 : AnyLayout(HStackLayout(spacing: 8))
            layout {
                HStack(spacing: 8) {
                    Text(L10n.text("Icon")).desktopUIFont(.body, weight: .medium)
                    categoryMenu
                    Spacer(minLength: 0)
                }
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
                .frame(maxWidth: stacked ? .infinity : 184)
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
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { fieldWidth = $0 }
        .disabled(submitting)
        .onAppear { if focusOnOpen { focus = .name } }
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

/// Short editors share the same leave guard as the management shell. Keep
/// actions reachable when long errors or large text make the body scroll.
private struct CreationEditor<Content: View>: View {
    let title: String
    let height: CGFloat
    let workspace: Workspace
    let changed: Bool
    let submitting: Bool
    let valid: Bool
    let create: () -> Void
    @ViewBuilder let fields: () -> Content

    @Environment(\.dismiss) private var dismiss
    @Environment(\.desktopTypography) private var type
    @ViewState private var dirty = false
    @ViewState private var blocked = false
    @ViewState private var closing: Bool?
    @ViewState private var size = ManagementLayout.preferred(NSApp?.keyWindow)

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            PageHeading(title)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    fields()
                        .disabled(submitting)
                    if let error = workspace.error {
                        Text(L10n.error(error)).desktopUIFont(.callout)
                            .foregroundStyle(DesktopWarning()).fixedSize(horizontal: false, vertical: true)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(2)
            }.scrollBounceBehavior(.basedOnSize)
            SettingsActions(alignment: .trailing) {
                Button(L10n.text("Cancel")) {
                    guard !submitting else { return }
                    if changed { closing = true } else { dismiss() }
                }
                .keyboardShortcut(.cancelAction)
                .buttonStyle(.desktopFlat).desktopUIFont(.body)
                .disabled(submitting)
                Button(L10n.text("Create"), action: create)
                    .buttonStyle(.desktopFlatProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(submitting || !valid || workspace.isWorking || ChatSession(workspace) == nil)
            }
        }
        .padding(20)
        .frame(width: min(size.width, 415 + max(0, type.uiSize - 13) * 12),
               height: min(size.height, height + max(0, type.uiSize - 13) * 12))
        .preference(key: SettingsDraftKey.self, value: changed)
        .preference(key: SettingsBusyKey.self, value: submitting)
        .managementDraftGuard(dirty: $dirty, blocked: $blocked, pending: $closing) { _ in
            if !submitting { dismiss() }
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

    private var valid: Bool { (1...80).contains(name.trimmed.count) }

    private func create() {
        guard !submitting, !workspace.isWorking, valid, let session = ChatSession(workspace) else { return }
        submitting = true
        Task {
            defer { submitting = false }
            guard session == ChatSession(workspace) else { return }
            if let id = await workspace.createArea(name: name.trimmed, icon: icon, tint: tint),
               session == ChatSession(workspace), workspace.state.areas.contains(where: { $0.id == id }) {
                dismiss()
                onCreated(id)
            }
        }
    }

    var body: some View {
        CreationEditor(title: L10n.text("New Area"), height: 475, workspace: workspace,
                       changed: !name.isEmpty || icon != .folder || tint != .monochrome,
                       submitting: submitting, valid: valid, create: create) {
            AreaDetailsFields(name: $name, icon: $icon, tint: $tint, submitting: submitting,
                              submitName: create, focusOnOpen: true)
        }
        .accessibilityIdentifier("new-area-sheet")
    }
}

struct NewProjectSheet: View {
    let workspace: Workspace
    let areaID: UUID

    @Environment(\.dismiss) private var dismiss
    @ViewState private var name = ""
    @ViewState private var submitting = false
    @FocusState private var focused: Bool

    private var area: Area? { workspace.state.areas.first { $0.id == areaID } }
    private var valid: Bool { area != nil && (1...120).contains(name.trimmed.count) }

    private func create() {
        guard !submitting, !workspace.isWorking, valid, let session = ChatSession(workspace) else { return }
        submitting = true
        Task {
            defer { submitting = false }
            guard session == ChatSession(workspace), area != nil else { return }
            if await workspace.createProject(name: name.trimmed, areaID: areaID),
               session == ChatSession(workspace) { dismiss() }
        }
    }

    var body: some View {
        CreationEditor(title: L10n.text("New Project"), height: 220, workspace: workspace, changed: !name.isEmpty,
                       submitting: submitting, valid: valid, create: create) {
            if let area {
                Label(area.name, systemImage: area.icon.displaySymbol).foregroundStyle(.secondary)
                TextField(L10n.text("Name"), text: $name)
                    .focused($focused).desktopInput(.name)
                    .accessibilityIdentifier("project-name")
                    .onSubmit(create)
                    .onAppear { focused = true }
                if name.trimmed.count > 120 {
                    Text(L10n.text("Use up to 120 characters.")).foregroundStyle(DesktopWarning())
                }
            } else {
                Text(L10n.text("This Area is no longer available.")).foregroundStyle(DesktopWarning())
            }
        }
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
