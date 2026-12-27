import AidesCore
import SwiftUI

struct AreaDetailsFields: View {
    @Binding var name: String
    @Binding var icon: AreaIcon
    @Binding var tint: AreaTint
    var submitting: Bool
    var submitName: () -> Void
    var showNameHint = false
    var creating = false
    var revertName: (() -> Void)?

    @Environment(\.desktopPalette) private var palette
    @ViewState private var search = ""
    @ViewState private var category = AreaIconCategory.all
    @ViewState private var browsing: AreaIcon?
    @ViewState private var filtered: AreaIcon?
    @ViewState private var columns = 9
    @ViewState private var fieldWidth: CGFloat = 371
    @Environment(\.desktopTypography) private var typography
    @AppStorage(AreaIconCatalog.recentKey) private var recent = ""
    @FocusState private var searching: Bool

    var body: some View {
        DesktopSettingsGroup {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 10) {
                    Image(systemName: icon.displaySymbol)
                        .foregroundStyle(palette.areaIcon(tint).color)
                        .frame(width: max(20, typography.uiSize))
                        .accessibilityHidden(true)
                    DesktopEditableValue(L10n.text("Area name"), value: name, initiallyEditing: creating,
                                         onRevert: revertName ?? { [old = name] in name = old }) {
                        TextField(L10n.text("Area name"), text: $name, prompt: Text(L10n.text("Area name")))
                            .labelsHidden()
                            .multilineTextAlignment(.leading)
                            .accessibilityIdentifier("area-name")
                            .onSubmit(submitName)
                            .desktopInput(.name)
                    }
                }
                if name.trimmed.count > 80 {
                    Text(L10n.text("Use up to 80 characters.")).desktopUIFont(.callout).foregroundStyle(palette.warning)
                } else if name.trimmed.isEmpty && (showNameHint || !name.isEmpty) {
                    Text(L10n.text("Use 1 to 80 characters after trimming spaces."))
                        .desktopUIFont(.callout).foregroundStyle(palette.secondary.color)
                }
            }
            iconControls
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 4) { colors }.fixedSize()
                LazyVGrid(columns: [GridItem(.adaptive(minimum: typography.controlHeight(27)), spacing: 4)], spacing: 4) { colors }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(L10n.text("Area color"))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { fieldWidth = $0 }
        .disabled(submitting)
    }

    private var iconControls: some View {
        VStack(alignment: .leading, spacing: 12) {
            let stacked = fieldWidth < 332 + max(0, typography.uiSize - 13) * 18
            let layout = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
                                 : AnyLayout(HStackLayout(spacing: 8))
            layout {
                HStack(spacing: 8) {
                    Text(L10n.text("Icon")).desktopUIFont(.body, weight: .regular)
                    categoryMenu
                    Spacer(minLength: 0)
                }
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(palette.secondary.color).accessibilityHidden(true)
                    TextField(L10n.text("Search icons"), text: $search, prompt: Text(L10n.text("Search icons")))
                        .labelsHidden()
                        .multilineTextAlignment(.leading)
                        .accessibilityLabel(L10n.text("Search icons"))
                        .accessibilityIdentifier("area-icon-search")
                        .focused($searching)
                        .onSubmit { searching = true }
                    DesktopClearSearch(text: $search) { searching = true }
                }
                .desktopUIFont(.callout)
                .desktopInput(.search)
                .frame(maxWidth: stacked ? .infinity : 184)
            }
            iconGrid
        }
    }

    private var categoryMenu: some View {
        DesktopPicker(L10n.text("Icon category"), selection: $category,
                      options: AreaIconCategory.allCases.map { DesktopOption($0, $0.label) },
                      showsLabel: false)
        .accessibilityIdentifier("area-icon-category")
        .help(L10n.text("Icon category"))
        .onChange(of: category) { browsing = nil; filtered = nil }
    }

    private var iconGrid: some View {
        let options = AreaIconCatalog.results(category: category, search: search, recent: recent)
        let searching = !search.trimmed.isEmpty
        let compact = options.count <= columns * 2
        let pitch = typography.controlHeight(39)
        return ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: typography.controlHeight(33)), spacing: 6)], alignment: .leading, spacing: 6) {
                ForEach(options) { option in
                    let selected = icon == option.id
                    Button { icon = option.id } label: {
                        Image(systemName: option.id.rawValue)
                            .desktopUIFont(.body)
                            .frame(width: typography.controlHeight(33), height: typography.controlHeight(32))
                            .foregroundStyle(selected ? palette.selection.foreground : palette.text.color)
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
        .onGeometryChange(for: Int.self) { max(1, Int(($0.size.width - 2) / pitch)) }
            action: { columns = $0 }
        .frame(height: typography.controlHeight(38) * (compact ? 2 : 4) + 2)
        .overlay {
            if options.isEmpty {
                VStack(spacing: 6) {
                    Text(L10n.text("No matching icons")).foregroundStyle(palette.secondary.color)
                    if category != .all && AreaIconCatalog.hasMatch(in: .all, search: search) {
                        Button(ccText("Search all categories", "搜索全部分类")) { category = .all }
                            .desktopLink()
                    }
                }
            }
        }
    }

    private var colors: some View {
        ForEach(AreaTint.allCases) { option in
            Button { tint = option } label: {
                Circle()
                    .fill(option.color)
                    .frame(width: typography.controlHeight(18), height: typography.controlHeight(18))
                    .overlay {
                        if tint == option {
                            Image(systemName: "checkmark")
                                .desktopUIFont(.caption, weight: .semibold)
                                .foregroundStyle(palette.areaCheckmark(option).color)
                        }
                    }
                    .frame(width: typography.controlHeight(27), height: typography.controlHeight(27))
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

    private func cancel() {
        guard !submitting, closing == nil else { return }
        if changed { closing = true } else { dismiss() }
    }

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
                Button(L10n.text("Cancel"), action: cancel)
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
        .modalBackdropDismiss(lease: WorkspaceRouteLease(workspace),
                              disabled: submitting || closing != nil) { cancel() }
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
                              submitName: create, creating: true)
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
    @Environment(\.desktopPalette) private var palette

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
                Label(SidebarName.area(area, in: workspace.state.areas), systemImage: area.icon.displaySymbol)
                    .foregroundStyle(palette.secondary.color).fixedSize(horizontal: false, vertical: true)
                DesktopEditableValue(L10n.text("Name"), value: name, initiallyEditing: true, onRevert: { [old = name] in name = old }) {
                    TextField(L10n.text("Name"), text: $name)
                        .labelsHidden().desktopInput(.name)
                        .accessibilityIdentifier("project-name")
                        .onSubmit(create)
                }
                if name.trimmed.count > 120 {
                    Text(L10n.text("Use up to 120 characters.")).foregroundStyle(DesktopWarning())
                } else if !name.isEmpty && name.trimmed.isEmpty {
                    Text(ccText("Enter a project name.", "请输入项目名称。")).foregroundStyle(DesktopWarning())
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
