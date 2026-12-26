import AidesCore
import SwiftUI

struct SettingsOverlay: View {
    let workspace: Workspace
    let updates: DesktopUpdates
    @Binding var pane: SettingsPane
    @Binding var cloudDialog: CloudProviderDialog?
    @Binding var showsLocalCatalog: Bool
    let localModels: LocalModelLibrary
    @Binding var setupDeparture: SettingsHistory.Departure?
    let onBack: (SettingsHistory.Departure) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.desktopPalette) private var palette
    @Environment(\.desktopTypography) private var typography
    @Environment(\.displayScale) private var scale
    @ViewState private var history: SettingsHistory

    init(workspace: Workspace, updates: DesktopUpdates, pane: Binding<SettingsPane>,
         cloudDialog: Binding<CloudProviderDialog?>, showsLocalCatalog: Binding<Bool>,
         localModels: LocalModelLibrary, setupDeparture: Binding<SettingsHistory.Departure?>,
         onBack: @escaping (SettingsHistory.Departure) -> Void) {
        self.workspace = workspace
        self.updates = updates
        _pane = pane
        _cloudDialog = cloudDialog
        _showsLocalCatalog = showsLocalCatalog
        self.localModels = localModels
        _setupDeparture = setupDeparture
        self.onBack = onBack
        _history = ViewState(initialValue: SettingsHistory(entry: pane.wrappedValue))
    }

    private func leave(_ target: SettingsHistory.Departure, discarding: Bool = false) {
        if case .account(let location) = target, location.workspace != workspace.currentWorkspaceID {
            history.pending = nil
            return
        }
        if case .openArea(let area, _) = target {
            guard connectionIsReady, !workspace.hasPendingTransition, workspace.deviceID != nil,
                  workspace.state.areas.contains(where: { $0.id == area }) else {
                history.pending = nil
                return
            }
        }
        guard history.leave(target, discarding: discarding, available: isAvailable) else { return }
        perform(target)
    }

    private func perform(_ target: SettingsHistory.Departure) {
        switch target {
        case .close, .openArea: onBack(target)
        case .pane, .account, .revisit: pane = history.pane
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
                        toolbar
                        Divider()
                        content
                            .id(pane)
                            .id(workspace.workspaceResetRevision)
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
                .onChange(of: workspace.workspaceResetRevision) {
                    history = SettingsHistory(entry: pane)
                }
                .onChange(of: setupDeparture, initial: true) {
                    guard let target = setupDeparture else { return }
                    setupDeparture = nil
                    leave(target)
                }
                .onPreferenceChange(SettingsDraftKey.self) { history.dirty = $0 }
                .alert(L10n.text("Discard unsaved changes?"), isPresented: Binding(
                    get: { history.pending != nil }, set: { if !$0 { history.pending = nil } }
                ), presenting: history.pending) { target in
                    Button(L10n.text("Keep editing"), role: .cancel) { history.pending = nil }
                    Button(L10n.text("Discard changes"), role: .destructive) { leave(target, discarding: true) }
                }
            }
        }
    }

    private var toolbar: some View {
        HStack(spacing: 12) {
            HStack(spacing: 0) {
                historyButton(.back)
                Divider().frame(height: 14)
                historyButton(.forward)
            }
            Text(pane.title)
                .desktopUIFont(.body, weight: .semibold)
                .accessibilityAddTraits(.isHeader)
        }
        .padding(.horizontal, 16)
        .frame(height: 56)
    }

    private func historyButton(_ direction: SettingsHistory.Direction) -> some View {
        let back = direction == .back
        let label = back ? L10n.text("Back in Settings") : L10n.text("Forward in Settings")
        return Button {
            // AppKit can retain an earlier key equivalent action. Resolve the
            // destination at activation, after any intervening visits.
            if let target = history.target(direction, available: isAvailable) { leave(target) }
        } label: {
            Image(systemName: back ? "arrow.left" : "arrow.right")
                .font(.system(size: min(14, max(12, typography.uiSize - 2)), weight: .regular))
        }
        .buttonStyle(DesktopIconButtonStyle())
        .focusable(true, interactions: .activate)
        .keyboardShortcut(back ? "[" : "]", modifiers: .command)
        .help(label)
        .accessibilityLabel(label)
        .accessibilityIdentifier(back ? "settings-history-back" : "settings-history-forward")
        .disabled(history.target(direction, available: isAvailable) == nil)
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

            ScrollViewReader { reader in
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        ForEach(SettingsGroup.allCases, id: \.self) { group in
                            VStack(alignment: .leading, spacing: 2) {
                                if let title = group.title {
                                    Text(title)
                                        .desktopUIFont(.sidebarGroup)
                                        .foregroundStyle(.secondary)
                                        .accessibilityAddTraits(.isHeader)
                                        .padding(.horizontal, 10)
                                        .padding(.bottom, 2)
                                } else {
                                    Divider().padding(.horizontal, 10).padding(.bottom, 6)
                                }
                                ForEach(group.panes, id: \.self) { category in
                                    sidebarButton(category)
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 8)
                }
                .scrollBounceBehavior(.basedOnSize)
                .onChange(of: pane, initial: true) { reader.scrollTo(pane) }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func sidebarButton(_ category: SettingsPane) -> some View {
        let selected = pane == category
        return Button {
            if !selected || history.accountLocation != nil { leave(.pane(category)) }
        } label: {
            HStack(spacing: 7) {
                Image(systemName: category.icon)
                    .frame(width: 18)
                    .accessibilityHidden(true)
                Text(category.title)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .desktopUIFont(.sidebar, weight: selected ? .medium : .regular)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, minHeight: 31, alignment: .leading)
            .foregroundStyle(selected ? palette.selection.foreground : Color.primary)
            .background(selected ? palette.selection.background : .clear, in: .rect(cornerRadius: DesktopSurface.rowRadius))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(category.title)
        .accessibilityIdentifier("settings-pane-" + category.rawValue)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .disabled(!isAvailable(category))
    }

    private var connectionIsReady: Bool {
        workspace.isConnected && !workspace.isConnectionBusy && workspace.connectionError == nil
    }

    private func isAvailable(_ category: SettingsPane) -> Bool {
        category.isAvailable(connected: connectionIsReady, preview: workspace.isPreview,
                             previewHost: workspace.previewHost != nil)
    }

    @ViewBuilder
    private var content: some View {
        if pane.requiresConnection && !workspace.isConnected {
            ContentUnavailableView(L10n.text("Not connected"), systemImage: "wifi.slash")
        } else {
            selectedContent
        }
    }

    @ViewBuilder
    private var selectedContent: some View {
        switch pane {
        case .general: GeneralSettingsView(workspace: workspace)
        case .usage:
            UsageSettingsView(workspace: workspace, canManageModels: isAvailable(.models)) {
                leave(.pane(.models))
            }
        case .models, .permissions:
            ModelSettingsView(workspace: workspace, permissions: pane == .permissions, cloudDialog: $cloudDialog,
                              showsLocalCatalog: $showsLocalCatalog, localModels: localModels)
        case .memory: MemorySettingsView(workspace: workspace)
        case .server: ServerDeviceSettingsView(workspace: workspace)
        case .devices: ServerDeviceSettingsView(workspace: workspace, devicesOnly:true)
        case .accounts:
            SettingsAccounts(workspace: workspace, location: history.accountLocation) { destination in
                if let destination { leave(.account(destination)) }
                else { leave(history.accountsListTarget) }
            }
        case .appearance: AppearanceSettingsView()
        case .archivedChats: ArchivedChatSettings(workspace: workspace)
        case .application: ApplicationSettingsView(workspace: workspace, updates: updates)
        }
    }
}

enum SettingsGroup: CaseIterable {
    case app, ai, workspace, about

    var title: String? {
        switch self {
        case .app: L10n.text("App")
        case .ai: L10n.text("AI")
        case .workspace: L10n.text("Workspace")
        case .about: nil
        }
    }

    var panes: [SettingsPane] {
        switch self {
        case .app: [.general, .appearance]
        case .ai: [.models, .usage, .memory, .permissions]
        case .workspace: [.server, .devices, .accounts, .archivedChats]
        case .about: [.application]
        }
    }
}

enum SettingsPane: String, CaseIterable {
    case general, appearance, models, usage, memory, permissions, server, devices, accounts, archivedChats, application

    var title: String {
        switch self {
        case .general: L10n.text("General")
        case .appearance: L10n.text("Appearance")
        case .models: L10n.text("Models")
        case .usage: L10n.text("Usage & Billing")
        case .memory: L10n.text("Memory & Instructions")
        case .permissions: L10n.text("Permissions")
        case .server: L10n.text("Server")
        case .devices: L10n.text("Devices")
        case .accounts: L10n.text("Accounts")
        case .archivedChats: L10n.text("Archived Chats")
        case .application: L10n.text("About Aides")
        }
    }

    var icon: String {
        switch self {
        case .general: "gearshape"
        case .usage: "chart.bar"
        case .models: "cpu"
        case .permissions: "hand.raised"
        case .memory: "brain"
        case .server: "server.rack"
        case .devices: "desktopcomputer"
        case .accounts: "person.crop.circle"
        case .appearance: "paintbrush"
        case .archivedChats: "archivebox"
        case .application: "info.circle"
        }
    }

    var supportsPreview: Bool { self != .server && self != .devices && self != .accounts && self != .permissions && self != .memory }
    var requiresConnection: Bool { self == .models || self == .permissions || self == .archivedChats || self == .memory || self == .accounts }

    func isAvailable(connected: Bool, preview: Bool, previewHost: Bool) -> Bool {
        if previewHost && (self == .server || self == .devices || self == .models || self == .permissions) { return false }
        if preview && !supportsPreview { return false }
        return !requiresConnection || connected
    }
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

    @ViewState private var selection = SettingsFieldDraft<UUID?>(nil)
    @ViewState private var preference = SettingsFieldDraft("")
    @ViewState private var review = SettingsFieldDraft<UUID?>(nil)
    @ViewState private var saving = false

    var body: some View {
        Form {
            if permissions {
                if !workspace.isPreview && workspace.isConnected {
                    OperationReviewerSettings(workspace: workspace, library: localModels)
                        .task { await localModels.watch(workspace) }
                }
                Section {
                    Picker(L10n.text("Local review model"), selection: $review.value) {
                        Text(L10n.text("None")).tag(UUID?.none)
                        unavailableModelOption(for: review.value, among: reviewModels)
                        ForEach(reviewModels) { model in
                            Text(model.name).tag(Optional(model.id))
                        }
                    }.desktopSelectionControl()
                    Text(L10n.text("Review chat requests before sending them to a cloud model."))
                        .desktopUIFont(.callout).foregroundStyle(.secondary)
                    SettingsConflictNotice(field: $review, label: L10n.text("Local review model"),
                                           summary: modelName(review.latest))
                    saveButton
                } header: {
                    DesktopSectionHeader(L10n.text("Cloud request review"))
                }
            } else {
                CloudProviderSettings(workspace: workspace, dialog: $cloudDialog)
                LocalModelsSettings(workspace: workspace, library: localModels) { showsLocalCatalog = true }
                Section {
                    Picker(L10n.text("Default local chat model"), selection: $selection.value) {
                        if selection.latest == nil { Text(L10n.text("Choose a local model")).tag(UUID?.none) }
                        unavailableModelOption(for: selection.value, among: runnableLocalModels)
                        ForEach(runnableLocalModels) { model in
                            Text(model.name).tag(Optional(model.id))
                        }
                    }.desktopSelectionControl()
                    TextField("", text: $preference.value, axis: .vertical)
                        .lineLimit(3...6).desktopInput(.multiline, label: L10n.text("Global reply preference"))
                    SettingsConflictNotice(field: $selection, label: L10n.text("Default local chat model"),
                                           summary: modelName(selection.latest))
                    SettingsConflictNotice(field: $preference, label: L10n.text("Global reply preference"),
                                           summary: preference.latest)
                    saveButton
                } header: {
                    DesktopSectionHeader(L10n.text("Chat settings"))
                }.disabled(workspace.isPreview)
            }
        }
        .formStyle(.grouped)
        .transformPreference(SettingsDraftKey.self) { [hasEdits] dirty in
            // Preserve a draft from an individual model's runtime controls.
            dirty = dirty || hasEdits
        }
        .disabled(saving)
        .onChange(of: workspace.state.settings.preference, initial: true) { _, value in preference.receive(value) }
        .onChange(of: workspace.state.settings.defaultModelID, initial: true) { _, value in selection.receive(value) }
        .onChange(of: workspace.state.settings.reviewModelID, initial: true) { _, value in review.receive(value) }
    }

    private func modelName(_ id: UUID?) -> String {
        guard let id else { return L10n.text("None") }
        return workspace.state.models.first(where: { $0.id == id })?.name ?? L10n.text("Needs an MLX model")
    }

    private var hasEdits: Bool {
        permissions ? review.dirty : preference.dirty || selection.dirty
    }

    private var canSave: Bool {
        let live = workspace.state.settings
        guard hasEdits, !saving, !workspace.isWorking else { return false }
        if permissions { return !review.conflict && review.latest == live.reviewModelID }
        return !preference.conflict && !selection.conflict && preference.latest == live.preference
            && selection.latest == live.defaultModelID
    }

    private var saveButton: some View {
        Button(L10n.text("Save settings")) {
            guard canSave, let session = ChatSession(workspace) else { return }
            let base = SettingsBaseline(workspace.state.settings)
            let model = !permissions && selection.dirty ? selection.value : nil
            let text = !permissions && preference.dirty ? preference.value.trimmed : nil
            let reviewer = permissions ? review.value : nil
            saving = true
            Task {
                defer { saving = false }
                guard session == ChatSession(workspace) else { return }
                let saved = await workspace.saveSettings(modelID: model, preference: text,
                    reviewModelID: reviewer, clearReviewModel: permissions && reviewer == nil, expected: base)
                if saved, session == ChatSession(workspace), let text, text == workspace.state.settings.preference {
                    preference = .init(text)
                }
            }
        }
        .buttonStyle(.desktopFlatProminent)
        .disabled(!canSave)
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

private struct GeneralSettingsView: View {
    let workspace: Workspace
    var body: some View {
        Form {
            LanguagePicker()
            ComponentLanguagePicker(workspace: workspace)
        }
            .formStyle(.grouped)
    }
}

private struct AppearanceSettingsView: View {
    @AppStorage("aides.appearance") private var appearance = DesktopAppearance.system
    @AppStorage(DesktopTypography.uiKey) private var uiSize = DesktopTypography.defaultUISize
    @AppStorage(DesktopTypography.codeKey) private var codeSize = DesktopTypography.defaultCodeSize
    @AppStorage(DesktopTypography.contentKey) private var contentSize = DesktopTypography.defaultContentSize

    var body: some View {
        Form {
            Picker(L10n.text("Theme"), selection: $appearance) {
                ForEach(DesktopAppearance.allCases) { appearance in
                    Text(appearance.label).tag(appearance)
                }
            }.desktopSelectionControl()
            .accessibilityValue(appearance.label)

            Section {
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
            } header: {
                DesktopSectionHeader(L10n.text("Font sizes"))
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
    let workspace: Workspace
    let updates: DesktopUpdates

    var body: some View {
        Form {
            Section {
                Link(L10n.text("Website"), destination: AidesSite.page()).desktopLink()
                Link("GitHub", destination: AidesSite.repository).desktopLink()
                Link(L10n.text("Changelog"), destination: AidesSite.page("changelog")).desktopLink()
                Link(L10n.text("Aides Help"), destination: AidesSite.page("docs/getting-started")).desktopLink()
            } header: {
                DesktopSectionHeader(L10n.text("Links"))
            }
            Section {
                LabeledContent("Aides", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? L10n.text("Development"))
                if !workspace.isPreview {
                    CheckForUpdatesButton(workspace: workspace, updates: updates)
                }
            } header: {
                DesktopSectionHeader(L10n.text("Version"))
            }
        }
        .formStyle(.grouped)
    }
}

#if DEBUG
#Preview("General") {
    WorkspaceCanvas(settings: .general)
}

#Preview("Usage & Billing") {
    WorkspaceCanvas(settings: .usage)
}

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
