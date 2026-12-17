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

    var body: some View {
        GeometryReader { geometry in
            let width = min(1_060, max(1, geometry.size.width - 36))
            let height = min(748, max(1, geometry.size.height - 48))
            ZStack {
                DesktopSurface.modalBackdrop(in: colorScheme)
                    .accessibilityHidden(true)

                HStack(spacing: 0) {
                    navigation.frame(width: min(208, max(142, width * 0.23)))
                    Divider()
                    VStack(alignment: .leading, spacing: 0) {
                        PageHeading(pane.title)
                            .padding(DesktopSurface.pageInset)
                        Divider()
                        content
                            .disabled(pane.requiresConnection && !connectionIsReady)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    }
                    .scrollContentBackground(.hidden)
                }
                .frame(width: width, height: height)
                .clipShape(.rect(cornerRadius: 16))
                .desktopModalCard(in: colorScheme)
                .accessibilityIdentifier("settings-overlay")
            }
        }
    }

    private var navigation: some View {
        VStack(alignment: .leading, spacing: 12) {
            Button(action: onBack) {
                Label(L10n.text("Back to app"), systemImage: "arrow.left")
            }
            .buttonStyle(.desktopFlat)
            .keyboardShortcut(.cancelAction)
            .accessibilityIdentifier("settings-back-to-app")
            .padding(.horizontal, 12)

            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(SettingsPane.allCases, id: \.self) { category in
                        Button {
                            pane = category
                        } label: {
                            Label(category.title, systemImage: category.icon)
                                .desktopUIFont(.body, weight: pane == category ? .semibold : .regular)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.leading, 10)
                                .padding(.trailing, 6)
                                .padding(.vertical, 8)
                                .foregroundStyle(.primary)
                                .background(pane == category ? DesktopSurface.selection : .clear, in: .rect(cornerRadius: 8))
                                .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(pane == category ? .isSelected : [])
                        .disabled(workspace.previewHost != nil && (category == .devices || category == .models) || (workspace.isPreview ? !category.supportsPreview : category.requiresConnection && !connectionIsReady))
                    }
                }
                .padding(.horizontal, 8)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .padding(.vertical, 14)
        .frame(maxHeight: .infinity, alignment: .topLeading)
        .background(.primary.opacity(colorScheme == .dark ? 0.05 : 0.055))
    }

    private var connectionIsReady: Bool {
        workspace.isConnected && !workspace.isConnectionBusy && workspace.connectionError == nil
    }

    @ViewBuilder
    private var content: some View {
        switch pane {
        case .models:
            ModelSettingsView(workspace: workspace, cloudDialog: $cloudDialog,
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
    case models = "Models"
    case devices = "Server & Devices"
    case appearance = "Appearance"
    case components = "Components"
    case memory = "Memory & Instructions"
    case archivedChats = "Archived Chats"
    case application = "Application"

    var title: String { L10n.lookup(rawValue) }

    var icon: String {
        switch self {
        case .models: "cpu"
        case .components: "square.stack.3d.up"
        case .memory: "brain"
        case .devices: "desktopcomputer"
        case .appearance: "paintbrush"
        case .archivedChats: "archivebox"
        case .application: "gearshape"
        }
    }

    var supportsPreview: Bool { self != .devices }
    var requiresConnection: Bool { self == .models || self == .archivedChats || self == .components || self == .memory }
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
            CloudProviderSettings(workspace: workspace, dialog: $cloudDialog)
            LocalModelsSettings(workspace: workspace, library: localModels) { showsLocalCatalog = true }
            if !workspace.isPreview && workspace.isConnected {
                OperationReviewerSettings(workspace: workspace, library: localModels)
            }
            Section(L10n.text("Chat settings")) {
                Picker(L10n.text("Default local chat model"), selection: $selection) {
                    if loadedModelID == nil { Text(L10n.text("Choose a local model")).tag(UUID?.none) }
                    unavailableModelOption(for: selection, among: runnableLocalModels)
                    ForEach(runnableLocalModels) { model in
                        Text(model.name).tag(Optional(model.id))
                    }
                }
                Picker(L10n.text("Local review model"), selection: $reviewModelID) {
                    Text(L10n.text("None")).tag(UUID?.none)
                    unavailableModelOption(for: reviewModelID, among: reviewModels)
                    ForEach(reviewModels) { model in
                        Text(model.name).tag(Optional(model.id))
                    }
                }
                .help(L10n.text("Review chat requests before sending them to a cloud model."))
                TextField(L10n.text("Global reply preference"), text: $preference, axis: .vertical)
                    .lineLimit(3...6)
                Button(L10n.text("Save settings")) {
                    Task {
                        let reviewerChanged = reviewModelID != loadedReviewModelID
                        await workspace.saveSettings(
                            modelID: selection, preference: preference.trimmed,
                            reviewModelID: reviewerChanged ? reviewModelID : nil,
                            clearReviewModel: reviewerChanged && reviewModelID == nil
                        )
                    }
                }
                .disabled(workspace.isWorking || (
                    preference == loadedPreference && selection == loadedModelID && reviewModelID == loadedReviewModelID
                ))
            }
            .disabled(workspace.isPreview)
        }
        .formStyle(.grouped)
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
            Section {
                LanguagePicker()
            }
            Section(L10n.text("About Aides")) {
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
