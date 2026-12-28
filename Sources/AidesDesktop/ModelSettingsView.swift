import AidesCore
import SwiftUI

struct ModelSettingsView: View {
    let workspace: Workspace
    let permissions: Bool
    @Binding var cloudDialog: CloudProviderDialog?
    @Binding var showsLocalCatalog: Bool
    let localModels: LocalModelLibrary

    @Environment(\.desktopPalette) private var palette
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
                    VStack(alignment: .leading, spacing: 6) {
                        DesktopPicker(L10n.text("Local review model"), selection: $review.value,
                                      options: LocalModelChoices.review.options(for: review.value, in: workspace.state.models))
                        Text(L10n.text("Review chat requests before sending them to a cloud model."))
                            .desktopUIFont(.callout).foregroundStyle(palette.secondary.color)
                        if !hasLocalModels {
                            Text(ccText("Download a local model in Models to turn on cloud request review.",
                                        "在「模型」中下载本地模型，即可开启云端请求审核。"))
                                .desktopUIFont(.callout).foregroundStyle(palette.secondary.color)
                        }
                        SettingsConflictNotice(field: $review, label: L10n.text("Local review model"),
                                               summary: modelName(review.latest))
                    }
                } header: {
                    DesktopSectionHeader(L10n.text("Cloud request review"))
                }
            } else {
                CloudProviderSettings(workspace: workspace, dialog: $cloudDialog)
                LocalModelsSettings(workspace: workspace, library: localModels, selection: $selection) {
                    showsLocalCatalog = true
                }
                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        DesktopPicker(L10n.text("Default local chat model"), selection: $selection.value,
                                      options: LocalModelChoices.chat(defaultID: selection.latest)
                                          .options(for: selection.value, in: workspace.state.models),
                                      placeholder: L10n.text("Choose a local model"))
                            .accessibilityIdentifier("chat-settings-default-model")
                        if !hasLocalModels {
                            Text(ccText("Download a model above to choose a local default.", "在上方下载模型后，即可选择默认本地模型。"))
                                .desktopUIFont(.callout).foregroundStyle(palette.secondary.color)
                        } else {
                            Text(ccText("Only local models are listed. Chats with a model already selected keep their choice.",
                                        "这里只可选择本地模型。对话已单独选择的模型保持不变。"))
                                .desktopUIFont(.callout).foregroundStyle(palette.secondary.color)
                        }
                        SettingsConflictNotice(field: $selection, label: L10n.text("Default local chat model"),
                                               summary: modelName(selection.latest))
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        DesktopEditableField(
                            L10n.text("Global reply preference"), text: $preference.value, kind: .multiline, lines: 3...6,
                            onRevert: { [original = preference] in
                                // A peer may have saved a new preference during this edit.
                                var restored = original
                                restored.receive(preference.latest)
                                preference = restored
                            }
                        )
                        .accessibilityIdentifier("chat-settings-preference")
                        Text(ChatSettingEdit.preferenceHelp)
                            .desktopUIFont(.callout).foregroundStyle(palette.secondary.color)
                        if preference.dirty && !ChatSettingEdit.preference.withinLimit(preference.value.trimmed) {
                            Text(ChatSettingEdit.preference.sizeHelp).desktopUIFont(.callout).foregroundStyle(DesktopWarning())
                        }
                        SettingsConflictNotice(field: $preference, label: L10n.text("Global reply preference"),
                                               summary: preference.latest)
                    }
                } header: {
                    DesktopSectionHeader(L10n.text("Chat settings"))
                }.disabled(workspace.isPreview)
            }
        }
        .formStyle(.desktopSettings)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if !workspace.isPreview && (hasEdits || saving) {
                VStack(spacing: 0) {
                    Divider().overlay(palette.edge.color)
                    SettingsActions(alignment: .trailing) {
                        if saving {
                            ProgressView().controlSize(.small).accessibilityLabel(saveTitle)
                        } else {
                            Button(ccText("Revert", "还原")) {
                                if permissions { review.useLatest() }
                                else { selection.useLatest(); preference.useLatest() }
                            }
                        }
                        saveButton
                    }
                    .padding(12)
                }
                .background(palette.surface.color)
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
        return workspace.state.models.first(where: { $0.id == id })?.localPickerName ?? L10n.text("Needs an MLX model")
    }

    private var hasLocalModels: Bool {
        workspace.state.models.contains(where: LocalModelChoices.review.accepts)
    }

    private var saveTitle: String {
        if permissions { return ccText("Save cloud request review", "保存云端请求审核设置") }
        if selection.dirty && !preference.dirty { return ccText("Save default model", "保存默认模型") }
        if !selection.dirty && preference.dirty { return ccText("Save reply preference", "保存回复偏好") }
        return ccText("Save chat settings", "保存聊天设置")
    }

    private var hasEdits: Bool {
        permissions ? review.dirty : preference.dirty || selection.dirty
    }

    private var canSave: Bool {
        let live = workspace.state.settings
        guard hasEdits, !saving, !workspace.isWorking, !workspace.isPreview, ChatSession(workspace) != nil else { return false }
        if permissions {
            return !review.conflict && review.latest == live.reviewModelID &&
                (review.value == nil || workspace.state.models.contains { $0.id == review.value && LocalModelChoices.review.accepts($0) })
        }
        if selection.dirty {
            let choices = LocalModelChoices.chat(defaultID: selection.latest)
            guard workspace.state.models.contains(where: { $0.id == selection.value && choices.accepts($0) }) else { return false }
        }
        return (!preference.dirty || ChatSettingEdit.preference.accepts(preference))
            && !preference.conflict && !selection.conflict && preference.latest == live.preference
            && selection.latest == live.defaultModelID
    }

    private var saveButton: some View {
        Button(saveTitle) {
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
}

/// The empty choice remains available while trying a first default. A saved
/// default cannot be cleared. Review and refinement always support turning off.
enum LocalModelChoices {
    case chat(defaultID: UUID?), review, refinement

    func accepts(_ model: ModelProfile) -> Bool {
        switch self {
        case .chat: model.kind == .mlx && model.canRun
        case .review, .refinement: model.supportsLocalReview
        }
    }

    func options(for current: UUID?, in models: [ModelProfile]) -> [DesktopOption<UUID?>] {
        var result: [DesktopOption<UUID?>] = []
        switch self {
        case .chat(let saved):
            if saved == nil { result.append(.init(nil, L10n.text("Choose a local model"), systemImage: "cpu")) }
        case .review: result.append(.init(nil, L10n.text("None")))
        case .refinement: result.append(.init(nil, L10n.text("Off")))
        }
        let available = models.filter(accepts)
        if let current, !available.contains(where: { $0.id == current }) {
            let name = models.first(where: { $0.id == current })?.localPickerName
            let reason = L10n.text("Needs an MLX model")
            result.append(.init(current, name ?? reason, systemImage: "exclamationmark.circle",
                                detail: name == nil ? nil : reason, disabled: true))
        }
        for model in available {
            result.append(.init(model.id, model.localPickerName, systemImage: "cpu"))
        }
        return result
    }
}

extension ModelProfile {
    /// Only the MLX catalog's generated suffix is a version field. A user
    /// or provider name containing punctuation must remain unchanged.
    var localPickerName: String {
        guard kind == .mlx else { return name }
        return LocalModelDisplay.name(name, variantID: model)
    }
}

enum LocalModelDisplay {
    static func name(_ name: String, variantID: String) -> String {
        guard let suffix = variantID.split(separator: "-").last, suffix.hasSuffix("bit"),
              let bits = Int(suffix.dropLast(3)), bits > 0 else { return name }
        let version = "\(bits)-bit"
        let separator = " · "
        let ending = separator + version
        guard name.hasSuffix(ending) else { return name }
        return "\(name.dropLast(ending.count)) (\(version))"
    }
}
