import AidesCore
import SwiftUI

struct SettingsOverlay: View {
    let workspace: Workspace
    let updates: DesktopUpdates
    @Binding var pane: SettingsPane
    @Binding var cloudDialog: CloudProviderDialog?
    @Binding var showsLocalCatalog: Bool
    let localModels: LocalModelLibrary
    let onBack: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.desktopTypography) private var typography
    @Environment(\.displayScale) private var scale
    @ViewState private var dirty = false
    @ViewState private var departure: Departure?
    private enum Departure { case close, pane(SettingsPane) }

    private func leave(_ target: Departure) {
        guard !dirty else { departure = target; return }
        perform(target)
    }

    private func perform(_ target: Departure) {
        dirty = false
        departure = nil
        switch target {
        case .close: onBack()
        case .pane(let next): pane = next
        }
    }

    var body: some View {
        GeometryReader { geometry in
            let width = min(1_060, max(1, geometry.size.width - 36))
            let height = min(748, max(1, geometry.size.height - 48))
            let sidebarWidth = min(208 + 4 * (typography.uiSize - 13), max(150, width * 0.23))
            ZStack {
                DesktopSurface.modalBackdrop(in: colorScheme)
                    .accessibilityHidden(true)

                HStack(spacing: 0) {
                    navigation
                        .frame(width: (sidebarWidth * scale).rounded() / scale, height: height)
                        .background {
                            Rectangle().fill(DesktopSurface.sidebar(in: colorScheme))
                        }
                    Rectangle().fill(Color(nsColor: .separatorColor))
                        .frame(width: 1 / scale)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 0) {
                        PageHeading(pane.title)
                            .padding(.horizontal, DesktopSurface.pageInset)
                            .frame(minHeight: 56)
                        Divider()
                        content
                            .id(pane)
                            .frame(maxWidth: pane == .archivedChats ? .infinity : DesktopSurface.formWidth)
                            .disabled(pane.requiresConnection && !connectionIsReady)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    }
                    .scrollContentBackground(.hidden)
                }
                .frame(width: width, height: height)
                .desktopModalCard(in: colorScheme)
                // Give the card its own AX node so its identifier doesn't replace
                // the return button and other descendants' identifiers.
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("settings-overlay")
                .onPreferenceChange(SettingsDraftKey.self) { dirty = $0 }
                .alert(L10n.text("Discard unsaved changes?"), isPresented: Binding(
                    get: { departure != nil }, set: { if !$0 { departure = nil } }
                ), presenting: departure) { target in
                    Button(L10n.text("Keep editing"), role: .cancel) { departure = nil }
                    Button(L10n.text("Discard changes"), role: .destructive) { perform(target) }
                }
            }
        }
    }

    private var navigation: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button { leave(.close) } label: {
                Image(systemName: "chevron.left")
                    .desktopUIFont(.title3, weight: .medium)
            }
            .buttonStyle(DesktopIconButtonStyle())
            .focusable(true, interactions: .activate)
            .keyboardShortcut(.cancelAction)
            .help(L10n.text("Back to app"))
            .accessibilityLabel(L10n.text("Back to app"))
            .accessibilityIdentifier("settings-back-to-app")
            .padding(.leading, 11)
            .frame(height: 56)

            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(SettingsPane.allCases, id: \.self) { category in
                        if category == .devices || category == .application {
                            Divider().padding(.horizontal, 10).padding(.vertical, 5)
                        }
                        Button {
                            if pane != category { leave(.pane(category)) }
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: category.icon)
                                    .frame(width: 18)
                                    .accessibilityHidden(true)
                                Text(category.title)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .desktopUIFont(.body, weight: .medium)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(pane == category ? DesktopSurface.selection : .clear, in: .rect(cornerRadius: DesktopSurface.rowRadius))
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(pane == category ? .isSelected : [])
                        .disabled(workspace.previewHost != nil && (category == .devices || category == .models || category == .permissions)
                            || (workspace.isPreview ? !category.supportsPreview : category.requiresConnection && !connectionIsReady))
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var connectionIsReady: Bool {
        workspace.isConnected && !workspace.isConnectionBusy && workspace.connectionError == nil
    }

    @ViewBuilder
    private var content: some View {
        switch pane {
        case .models, .permissions:
            ModelSettingsView(workspace: workspace, permissions: pane == .permissions, cloudDialog: $cloudDialog,
                              showsLocalCatalog: $showsLocalCatalog, localModels: localModels)
        case .components: ComponentSettings(workspace: workspace).id(workspace.workspaceResetRevision)
        case .memory: MemorySettingsView(workspace: workspace)
        case .devices: ServerDeviceSettingsView(workspace: workspace)
        case .appearance: AppearanceSettingsView()
        case .archivedChats: ArchivedChatSettings(workspace: workspace)
        case .application: ApplicationSettingsView(updates: updates)
        }
    }
}

enum SettingsPane: String, CaseIterable {
    case appearance = "General & Appearance"
    case models = "Models"
    case memory = "Memory & Instructions"
    case permissions = "Permissions"
    case devices = "Server & Devices"
    case components = "Components & Data"
    case archivedChats = "Archived Chats"
    case application = "About Aides"

    var title: String { L10n.lookup(rawValue) }

    var icon: String {
        switch self {
        case .models: "cpu"
        case .permissions: "hand.raised"
        case .components: "square.stack.3d.up"
        case .memory: "brain"
        case .devices: "desktopcomputer"
        case .appearance: "paintbrush"
        case .archivedChats: "archivebox"
        case .application: "info.circle"
        }
    }

    var supportsPreview: Bool { self != .devices && self != .permissions && self != .components && self != .memory }
    var requiresConnection: Bool { self == .models || self == .permissions || self == .archivedChats || self == .components || self == .memory }
}

private struct ArchivedChatSettings: View {
    let workspace: Workspace

    @ViewState private var selectedID: UUID?

    var body: some View {
        let archived = workspace.state.chats.compactMap { chat in
            chat.archivedAt.map { (chat: chat, date: $0) }
        }.sorted { $0.date > $1.date }
        if let record = archived.first(where: { $0.chat.id == selectedID }) {
            VStack(alignment: .leading, spacing: 0) {
                Button {
                    selectedID = nil
                } label: {
                    Label(L10n.text("Back to Archived Chats"), systemImage: "chevron.left")
                }
                .buttonStyle(.plain)
                .padding(DesktopSurface.pageInset)
                Divider()
                ChatView(workspace: workspace, chat: record.chat, draft: .constant(""),
                         draftAttachments: .constant([]), composition: nil)
                    .id(record.chat.id)
            }
        } else if archived.isEmpty {
            ContentUnavailableView(L10n.text("No archived chats"), systemImage: "archivebox")
        } else {
            List(archived, id: \.chat.id) { record in
                Button {
                    selectedID = record.chat.id
                } label: {
                    HStack {
                        Text(chatTitle(record.chat))
                            .desktopUIFont(.body)
                            .lineLimit(1)
                        Spacer()
                        Text(record.date.formatted(.dateTime.year().month(.abbreviated).day().locale(L10n.locale)))
                            .desktopUIFont(.callout)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 5)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
            }
            .listStyle(.plain)
            .accessibilityIdentifier("archived-chats-list")
        }
    }
}

private struct ModelSettingsView: View {
    let workspace: Workspace
    let permissions: Bool
    @Binding var cloudDialog: CloudProviderDialog?
    @Binding var showsLocalCatalog: Bool
    let localModels: LocalModelLibrary

    @ViewState private var selection: UUID?
    @ViewState private var preference = ""
    @ViewState private var loadedPreference = ""
    @ViewState private var loadedModelID: UUID?
    @ViewState private var reviewModelID: UUID?
    @ViewState private var loadedReviewModelID: UUID?

    var body: some View {
        Form {
            if permissions {
                if !workspace.isPreview && workspace.isConnected {
                    OperationReviewerSettings(workspace: workspace, library: localModels)
                        .task { await localModels.watch(workspace) }
                }
                Section(L10n.text("Cloud request review")) {
                    Picker(L10n.text("Local review model"), selection: $reviewModelID) {
                        Text(L10n.text("None")).tag(UUID?.none)
                        unavailableModelOption(for: reviewModelID, among: reviewModels)
                        ForEach(reviewModels) { model in
                            Text(model.name).tag(Optional(model.id))
                        }
                    }
                    Text(L10n.text("Review chat requests before sending them to a cloud model."))
                        .desktopUIFont(.callout).foregroundStyle(.secondary)
                    saveButton
                }
            } else {
                CloudProviderSettings(workspace: workspace, dialog: $cloudDialog)
                LocalModelsSettings(workspace: workspace, library: localModels) { showsLocalCatalog = true }
                Section(L10n.text("Chat settings")) {
                    Picker(L10n.text("Default local chat model"), selection: $selection) {
                        if loadedModelID == nil { Text(L10n.text("Choose a local model")).tag(UUID?.none) }
                        unavailableModelOption(for: selection, among: runnableLocalModels)
                        ForEach(runnableLocalModels) { model in
                            Text(model.name).tag(Optional(model.id))
                        }
                    }
                    TextField(L10n.text("Global reply preference"), text: $preference, axis: .vertical)
                        .lineLimit(3...6)
                    saveButton
                }.disabled(workspace.isPreview)
            }
        }
        .formStyle(.grouped)
        .preference(key: SettingsDraftKey.self, value: hasEdits)
        .onChange(of: workspace.state.settings.preference, initial: true) { _, value in
            if preference == loadedPreference { preference = value }
            loadedPreference = value
        }
        .onChange(of: workspace.state.settings.defaultModelID, initial: true) { _, value in
            if selection == loadedModelID { selection = value }
            loadedModelID = value
        }
        .onChange(of: workspace.state.settings.reviewModelID, initial: true) { _, value in
            if reviewModelID == loadedReviewModelID { reviewModelID = value }
            loadedReviewModelID = value
        }
    }

    private var hasEdits: Bool {
        permissions ? reviewModelID != loadedReviewModelID : preference != loadedPreference || selection != loadedModelID
    }

    private var saveButton: some View {
        Button(L10n.text("Save settings")) {
            Task {
                await workspace.saveSettings(
                    modelID: !permissions && selection != loadedModelID ? selection : nil,
                    preference: permissions || preference == loadedPreference ? nil : preference.trimmed,
                    reviewModelID: permissions ? reviewModelID : nil,
                    clearReviewModel: permissions && reviewModelID == nil
                )
                if !permissions && preference.trimmed == workspace.state.settings.preference { preference = preference.trimmed }
            }
        }
        .buttonStyle(.desktopFlatProminent)
        .disabled(workspace.isWorking || !hasEdits)
    }

    private var runnableLocalModels: [ModelProfile] {
        workspace.state.models.filter { $0.kind == .mlx && $0.canRun }
    }

    private var reviewModels: [ModelProfile] {
        runnableLocalModels.filter(\.supportsLocalReview)
    }

    @ViewBuilder
    private func unavailableModelOption(for id: UUID?, among options: [ModelProfile]) -> some View {
        if let id, !options.contains(where: { $0.id == id }) {
            if let model = workspace.state.models.first(where: { $0.id == id }) {
                Text(L10n.text("\(model.name) · Needs an MLX model")).tag(Optional(id))
            } else {
                Text(L10n.text("Needs an MLX model")).tag(Optional(id))
            }
        }
    }
}

private struct AppearanceSettingsView: View {
    @AppStorage("aides.appearance") private var appearance = DesktopAppearance.system
    @AppStorage(DesktopTypography.uiKey) private var uiSize = DesktopTypography.defaultUISize
    @AppStorage(DesktopTypography.codeKey) private var codeSize = DesktopTypography.defaultCodeSize
    @AppStorage(DesktopTypography.contentKey) private var contentSize = DesktopTypography.defaultContentSize

    var body: some View {
        Form {
            LanguagePicker()
            Picker(L10n.text("Theme"), selection: $appearance) {
                ForEach(DesktopAppearance.allCases) { appearance in
                    Text(L10n.lookup(appearance.rawValue.capitalized)).tag(appearance)
                }
            }

            Section(L10n.text("Font sizes")) {
                fontSize(L10n.text("Interface"), value: $uiSize, in: DesktopTypography.uiRange)
                fontSize(L10n.text("Code"), value: $codeSize, in: DesktopTypography.codeRange)
                fontSize(L10n.text("Content"), value: $contentSize, in: DesktopTypography.contentRange)

                Button(L10n.text("Reset font sizes")) {
                    uiSize = DesktopTypography.defaultUISize
                    codeSize = DesktopTypography.defaultCodeSize
                    contentSize = DesktopTypography.defaultContentSize
                }
                .disabled(
                    uiSize == DesktopTypography.defaultUISize &&
                    codeSize == DesktopTypography.defaultCodeSize &&
                    contentSize == DesktopTypography.defaultContentSize
                )
            }
        }
        .formStyle(.grouped)
    }

    private func fontSize(_ title: String, value: Binding<Int>, in range: ClosedRange<Int>) -> some View {
        Stepper(value: value, in: range) {
            LabeledContent(title) {
                Text(L10n.text("\(value.wrappedValue) pt")).monospacedDigit()
            }
        }
        .accessibilityLabel(title)
        .accessibilityValue(L10n.text("\(value.wrappedValue) points"))
    }
}

private struct ApplicationSettingsView: View {
    let updates: DesktopUpdates

    var body: some View {
        Form {
            Section(L10n.text("Links")) {
                Link(L10n.text("Website"), destination: AidesSite.page())
                Link("GitHub", destination: AidesSite.repository)
                Link(L10n.text("Changelog"), destination: AidesSite.page("changelog"))
                Link(L10n.text("Aides Help"), destination: AidesSite.page("docs/getting-started"))
            }
            Section(L10n.text("Version")) {
                LabeledContent("Aides", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? L10n.text("Development"))
                if updates.isAvailable {
                    Button(L10n.text("Check for updates…")) { updates.check() }
                }
            }
        }
        .formStyle(.grouped)
    }
}

#if DEBUG
#Preview("Models") {
    WorkspaceCanvas(settings: .models)
}

#Preview("Appearance") {
    WorkspaceCanvas(settings: .appearance)
        .allowsHitTesting(false)
}

#Preview("Application") {
    WorkspaceCanvas(settings: .application)
        .allowsHitTesting(false)
}
#endif
