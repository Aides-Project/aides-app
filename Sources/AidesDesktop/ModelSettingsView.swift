import AidesCore
import SwiftUI

struct ModelSettingsView: View {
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
                        .task(id: ModelHost(workspace)) { await localModels.watch(workspace) }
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
                } header: {
                    DesktopSectionHeader(L10n.text("Chat settings"))
                }.disabled(workspace.isPreview)
            }
        }
        .formStyle(.grouped)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if !workspace.isPreview {
                VStack(spacing: 0) {
                    Divider()
                    HStack(spacing: 8) {
                        Spacer(minLength: 0)
                        if saving { ProgressView().controlSize(.small).accessibilityLabel(L10n.text("Save settings")) }
                        saveButton
                    }.padding(12)
                }
                .background(.bar)
            }
        }
        .transformPreference(SettingsBusyKey.self) { [saving, updating = localModels.isUpdating] busy in
            busy = busy || saving || updating
        }
        .transformPreference(SettingsDraftKey.self) { [hasEdits] dirty in
            // Preserve a draft from an individual model's runtime controls.
            dirty = dirty || hasEdits
        }
        .disabled(saving || (permissions && workspace.isPreview))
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
        guard hasEdits, !saving, !workspace.isWorking, !workspace.isPreview, ChatSession(workspace) != nil else { return false }
        if permissions {
            return !review.conflict && review.latest == live.reviewModelID &&
                (review.value == nil || reviewModels.contains { $0.id == review.value })
        }
        if selection.dirty && !runnableLocalModels.contains(where: { $0.id == selection.value }) { return false }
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
        .accessibilityIdentifier(permissions ? "permissions-save" : "chat-settings-save")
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
