import AidesCore
import SwiftUI

struct LocalModelsSettings: View {
    let workspace: Workspace
    let library: LocalModelLibrary
    @Binding var selection: SettingsFieldDraft<UUID?>
    let openCatalog: () -> Void
    @Environment(\.desktopPalette) private var palette
    @ViewState private var removal: LocalModelInstallation?
    @ViewState private var removalChanged = false

    private var legacyModels: [ModelProfile] {
        workspace.state.models.filter(\.needsMLXReplacement)
    }

    var body: some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                Label(ModelHost.label(workspace),
                      systemImage: workspace.isLocalMode ? "desktopcomputer" : "network")
                    .desktopUIFont(.callout).foregroundStyle(palette.secondary.color)
                    .textSelection(.enabled)
                if library.isLoading {
                    ProgressView().controlSize(.small)
                        .accessibilityLabel(L10n.text("Loading local models…"))
                } else if library.installations.isEmpty && library.refreshError == nil {
                    Text(L10n.text("Add a model to download it on the Mac running App Server."))
                        .foregroundStyle(palette.secondary.color)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let error = library.refreshError {
                    ModelSettingsError(message: error)
                    SettingsActions {
                        Button(L10n.text("Retry")) { Task { await library.refresh(workspace) } }
                    }
                }
                if let error = library.actionError {
                    ModelSettingsError(message: error)
                }
            }
            ForEach(library.installations) { installation in
                installationRow(installation)
            }
            ForEach(legacyModels) { model in
                Label {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(model.localPickerName).desktopUIFont(.body)
                        Text(L10n.text("Needs an MLX model"))
                            .desktopUIFont(.caption)
                            .foregroundStyle(palette.secondary.color)
                    }
                } icon: {
                    Image(systemName: "exclamationmark.circle")
                }
                .padding(.vertical, 3)
            }
        } header: {
            ModelsSectionHeading(title: L10n.text("Local Models"), actionTitle: L10n.text("Download model"), accessibilityID: "local-add-models") {
                library.clearActionError()
                openCatalog()
            }
        }
        .onChange(of: ModelHost(workspace)) { removal = nil; removalChanged = false }
        .sheet(isPresented: $removalChanged) {
            WorkspaceInformationSheet(message: ccText(
                "Model status changed. Check the model before deleting.", "模型状态已变化，请核对后再删除。"))
        }
        .task(id: ModelHost(workspace)) {
            await library.watch(workspace)
        }
        .confirmationDialog(
            removal?.status == .downloaded ? L10n.text("Delete model weights?")
                : ccText("Clear this download record?", "清除此下载记录？"),
            isPresented: Binding(get: { removal != nil }, set: { if !$0 { removal = nil } }),
            titleVisibility: .visible,
            presenting: removal
        ) { item in
            Button(L10n.text("Delete"), role: .destructive) {
                guard let target = ModelHost(workspace), !library.isUpdating, library.refreshError == nil,
                      let current = library.installations.first(where: { $0.id == item.id }),
                      current.status == item.status, current.references.isEmpty else {
                    removalChanged = true
                    return
                }
                Task { await library.remove(item.id, from: workspace, target: target) }
            }
            Button(L10n.text("Cancel"), role: .cancel) {}
        } message: { item in
            let host = ModelHost.label(workspace)
            if item.status == .downloaded {
                Text(ModelHost.removal(item, from: host))
            } else {
                Text(ccText("Clear the download record for \(item.modelName) (\(item.variant.name)) on \(host)?",
                            "清除\(host)上的 \(item.modelName)（\(item.variant.name)）下载记录？"))
            }
        }
    }

    private func installationRow(_ item: LocalModelInstallation) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: 12) {
                    installationDetail(item)
                    Spacer(minLength: 8)
                    installationActions(item)
                }
                VStack(alignment: .leading, spacing: 8) {
                    installationDetail(item)
                    installationActions(item)
                }
            }
            if item.status == .downloading, library.refreshError == nil {
                ModelDownloadProgress(item: item)
            }
            if let error = item.error {
                ModelSettingsError(message: error)
            }
            if !item.references.isEmpty {
                DisclosureGroup(ccText("In use. Change these selections before deleting.",
                                       "使用中，请先更改以下选择再删除。")) {
                    VStack(alignment: .leading, spacing: 5) {
                        ForEach(Array(item.references.enumerated()), id: \.offset) { _, reference in
                            if let title = reference.title, !title.isEmpty {
                                SettingsDetail(reference.displayLabel, value: title)
                            } else {
                                Text(reference.displayLabel).desktopUIFont(.callout)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 6)
                }
            }
            if let profile = item.chatProfile(in: workspace.state.models), !workspace.isPreview {
                MLXProfileControls(workspace: workspace, model: profile, maximumContext: item.variant.contextLength)
                    .disabled(library.refreshError != nil || library.isUpdating)
            }
        }
        .padding(.vertical, 5)
        .accessibilityIdentifier("local-installation-\(item.id)")
    }

    private func installationDetail(_ item: LocalModelInstallation) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("\(item.modelName) (\(item.variant.name))").desktopUIFont(.body)
            Text(item.variant.inputLabel).desktopUIFont(.caption).foregroundStyle(palette.secondary.color)
            if library.refreshError != nil {
                Text(ccText("Status unknown", "状态待核实")).desktopUIFont(.caption)
            } else {
                installationState(item)
                    .desktopUIFont(.caption).foregroundStyle(palette.secondary.color)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private func installationState(_ item: LocalModelInstallation) -> some View {
        switch item.status {
        case .downloaded:
            if let profile = item.chatProfile(in: workspace.state.models) {
                if profile.id == selection.latest {
                    Label(ccText("Default for chat", "聊天默认模型"), systemImage: "checkmark.circle")
                } else if profile.id == selection.value {
                    Text(ccText("New default, pending save", "新默认模型，待保存"))
                } else if item.loaded {
                    Label(L10n.text("Loaded"), systemImage: "memorychip")
                } else {
                    Label(L10n.text("Downloaded"), systemImage: "checkmark.circle")
                }
            } else {
                Text(ccText("Downloaded, not yet available in chat", "已下载，聊天中暂不可用"))
            }
        case .downloading: Text(L10n.text("Download in progress"))
        case .failed: Text(L10n.text("Download failed"))
        case .cancelled: Text(L10n.text("Download cancelled"))
        }
    }

    private func installationActions(_ item: LocalModelInstallation) -> some View {
        SettingsActions(alignment: .trailing) {
            if item.status == .downloading {
                Button(L10n.text("Cancel download")) {
                    guard let target = ModelHost(workspace) else { return }
                    Task { await library.cancel(item.id, on: workspace, target: target) }
                }
            } else {
                if item.status != .downloaded {
                    Button(item.status == .failed ? L10n.text("Retry") : L10n.text("Download")) {
                        guard let target = ModelHost(workspace) else { return }
                        Task { await library.download(item.variant, on: workspace, target: target) }
                    }
                } else if let profile = item.chatProfile(in: workspace.state.models), profile.id != selection.value {
                    Button(ccText("Set as default", "设为默认模型")) {
                        selection.value = profile.id
                    }
                    .accessibilityIdentifier("local-default-\(item.id)")
                }
                Button(item.status == .downloaded ? ccText("Delete weights…", "删除权重…")
                       : ccText("Clear record…", "清除记录…"), role: .destructive) { removal = item }
                    .disabled(!item.references.isEmpty || item.chatProfile(in: workspace.state.models).map {
                        $0.id == selection.value || $0.id == selection.latest
                    } == true)
            }
        }
        .disabled(library.isUpdating || workspace.isPreview || library.refreshError != nil)
    }
}

extension LocalModelInstallation {
    func chatProfile(in profiles: [ModelProfile]) -> ModelProfile? {
        guard status == .downloaded else { return nil }
        return profiles.first { $0.model == id && LocalModelChoices.chat(defaultID: nil).accepts($0) }
    }
}

struct ModelDownloadProgress: View {
    let item: LocalModelInstallation
    @Environment(\.desktopPalette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ProgressView(value: Double(max(0, min(item.downloadedBytes, item.variant.sizeBytes))),
                         total: Double(max(1, item.variant.sizeBytes)))
                .accessibilityLabel(L10n.text("Download progress"))
            Text("\(modelBytes(item.downloadedBytes)) / \(modelBytes(item.variant.sizeBytes))")
                .desktopUIFont(.caption).foregroundStyle(palette.secondary.color)
        }
    }
}

private struct MLXProfileControls: View {
    let workspace: Workspace
    let model: ModelProfile
    let maximumContext: Int
    @Environment(\.desktopPalette) private var palette
    @ViewState private var context: SettingsFieldDraft<Int?>
    @ViewState private var saving = false

    init(workspace: Workspace, model: ModelProfile, maximumContext: Int) {
        self.workspace = workspace
        self.model = model
        self.maximumContext = maximumContext
        _context = ViewState(initialValue: .init(model.contextLength))
    }

    private var contextOptions: [Int] {
        var options = Set([8_192, 16_384, 32_768, 65_536, 131_072].filter { $0 <= maximumContext })
        options.insert(maximumContext)
        if let context = model.contextLength { options.insert(context) }
        if let draft = context.value { options.insert(draft) }
        return options.sorted()
    }

    private func contextLabel(_ context: Int) -> String {
        if context.isMultiple(of: 1_024) { return "\(context / 1_024)K" }
        return context.formatted(.number.locale(L10n.locale))
    }

    var body: some View {
        DisclosureGroup(context.dirty ? ccText("Runtime settings pending save", "运行设置待保存") : L10n.text("Runtime settings")) {
            VStack(alignment: .leading, spacing: 8) {
                let defaultLabel = contextLabel(LocalModelVariant.defaultContextLength(maximum: maximumContext))
                DesktopPicker(L10n.text("Context length (tokens)"), selection: $context.value,
                              options: [DesktopOption<Int?>(nil, L10n.text("Default (\(defaultLabel))"))]
                                  + contextOptions.map { DesktopOption<Int?>($0, contextLabel($0)) })
                Text(L10n.text("Maximum context: \(maximumContext.formatted(.number.locale(L10n.locale))) tokens"))
                    .desktopUIFont(.caption)
                    .foregroundStyle(palette.secondary.color)
                SettingsConflictNotice(field: $context, label: L10n.text("Context length (tokens)"),
                    summary: context.latest.map(contextLabel) ?? contextLabel(LocalModelVariant.defaultContextLength(maximum: maximumContext)))
                if context.dirty {
                    SettingsActions {
                        Button(ccText("Save context length", "保存上下文长度"), action: save)
                            .buttonStyle(.desktopFlatProminent)
                            .disabled(!canSave)
                        Button(ccText("Revert", "还原")) { context.useLatest() }
                    }
                }
            }
            .padding(.top, 8)
            .disabled(saving)
        }
        .preference(key: SettingsDraftKey.self, value: context.dirty)
        .preference(key: SettingsBusyKey.self, value: saving)
        .onChange(of: model.contextLength) { _, updated in context.receive(updated) }
    }

    private func save() {
        guard canSave, let target = ModelHost(workspace) else { return }
        let proposed = context.value
        saving = true
        Task {
            defer { saving = false }
            guard target == ModelHost(workspace),
                  let live = workspace.state.models.first(where: { $0.id == model.id }),
                  live.canRun, live.model == model.model, live.contextLength == context.latest else { return }
            _ = await workspace.configureLocalModel(
                id: model.id, contextLength: proposed, useDefaultContext: proposed == nil
            )
        }
    }

    private var canSave: Bool {
        !saving && !workspace.isWorking && context.dirty && !context.conflict &&
        context.latest == model.contextLength && (context.value ?? 0) <= maximumContext
    }
}

struct ModelSettingsError: View {
    let message: String
    @Environment(\.desktopPalette) private var palette

    var body: some View {
        Label(L10n.error(message), systemImage: "exclamationmark.circle")
            .desktopUIFont(.callout)
            .foregroundStyle(palette.deletion)
            .fixedSize(horizontal: false, vertical: true)
    }
}

extension LocalModelVariant {
    var inputLabel: String { acceptsImages ? L10n.text("Text and images") : L10n.text("Text") }
}

private extension LocalModelReference {
    var displayLabel: String {
        let role: String = switch kind {
        case .automation: L10n.text("Default local chat model")
        case .review: L10n.text("Local review model")
        case .chat: L10n.text("Chat")
        case .task: L10n.text("Task")
        case .schedule: L10n.text("Scheduled task")
        case .computer: L10n.text("Computer Use")
        }
        return role
    }
}

func modelBytes(_ count: Int64) -> String {
    count.formatted(.byteCount(style: .file).locale(L10n.locale))
}
