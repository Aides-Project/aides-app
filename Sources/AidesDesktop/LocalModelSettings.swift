import AidesCore
import SwiftUI

struct LocalModelsSettings: View {
    let workspace: Workspace
    let library: LocalModelLibrary
    let openCatalog: () -> Void
    @Environment(\.desktopPalette) private var palette
    @ViewState private var removal: LocalModelInstallation?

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
                    SettingsActions {
                        Button(L10n.text("Retry")) { Task { await library.refresh(workspace) } }
                    }
                    ModelSettingsError(message: error)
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
                        Text(model.name).desktopUIFont(.body)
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
        .onChange(of: ModelHost(workspace)) { removal = nil }
        .task(id: ModelHost(workspace)) {
            await library.watch(workspace)
        }
        .confirmationDialog(
            L10n.text("Delete model weights?"),
            isPresented: Binding(get: { removal != nil }, set: { if !$0 { removal = nil } }),
            titleVisibility: .visible,
            presenting: removal
        ) { item in
            Button(L10n.text("Delete"), role: .destructive) {
                guard let target = ModelHost(workspace), !library.isUpdating,
                      let current = library.installations.first(where: { $0.id == item.id }),
                      current.status == item.status, current.references.isEmpty else { return }
                Task { await library.remove(item.id, from: workspace, target: target) }
            }
            Button(L10n.text("Cancel"), role: .cancel) {}
        } message: { item in
            Text(ModelHost.removal(item, from: ModelHost.label(workspace)))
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
            if item.status == .downloading {
                ProgressView(value: Double(min(item.downloadedBytes, item.variant.sizeBytes)),
                             total: Double(max(1, item.variant.sizeBytes)))
                    .accessibilityLabel(L10n.text("Download progress"))
            }
            if let error = item.error {
                ModelSettingsError(message: error)
            }
            if !item.references.isEmpty {
                DisclosureGroup(L10n.text("In use by")) {
                    VStack(alignment: .leading, spacing: 5) {
                        ForEach(Array(item.references.enumerated()), id: \.offset) { _, reference in
                            Text(reference.displayLabel).desktopUIFont(.callout)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 6)
                }
            }
            if item.status == .downloaded,
               let profile = workspace.state.models.first(where: { $0.kind == .mlx && $0.model == item.id && $0.canRun }),
               !workspace.isPreview {
                MLXProfileControls(workspace: workspace, model: profile, maximumContext: item.variant.contextLength)
            }
        }
        .padding(.vertical, 5)
        .accessibilityIdentifier("local-installation-\(item.id)")
    }

    private func installationDetail(_ item: LocalModelInstallation) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(item.modelName).desktopUIFont(.body)
            Text("\(item.variant.name) · \(item.variant.inputLabel)")
                .desktopUIFont(.caption)
                .foregroundStyle(palette.secondary.color)
            HStack(spacing: 9) {
                if item.status == .downloaded {
                    Label(L10n.text("Downloaded"), systemImage: "checkmark.circle")
                    if item.loaded {
                        Label(L10n.text("Loaded"), systemImage: "memorychip")
                    }
                } else if item.status == .downloading {
                    let received = modelBytes(item.downloadedBytes)
                    let total = modelBytes(item.variant.sizeBytes)
                    Text(L10n.text("Downloading · \(received) of \(total)"))
                } else if item.status == .failed {
                    Text(L10n.text("Download failed"))
                } else {
                    Text(L10n.text("Download cancelled"))
                }
            }
            .desktopUIFont(.caption)
            .foregroundStyle(palette.secondary.color)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private func installationActions(_ item: LocalModelInstallation) -> some View {
        HStack(spacing: 8) {
            if item.status == .downloading {
                Button(L10n.text("Cancel download")) {
                    guard let target = ModelHost(workspace) else { return }
                    Task { await library.cancel(item.id, on: workspace, target: target) }
                }
            } else {
                if item.status != .downloaded {
                    Button(L10n.text("Retry")) {
                        guard let target = ModelHost(workspace) else { return }
                        Task { await library.download(item.variant, on: workspace, target: target) }
                    }
                }
                Button(L10n.text("Delete"), role: .destructive) { removal = item }
                    .disabled(!item.references.isEmpty)
            }
        }
        .buttonStyle(.desktopFlat)
        .disabled(library.isUpdating || workspace.isPreview || library.refreshError != nil)
        .fixedSize()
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
        DisclosureGroup(L10n.text("Runtime settings")) {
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
                Button(L10n.text("Save model settings")) {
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
                .buttonStyle(.desktopFlat)
                .disabled(!canSave)
            }
            .padding(.top, 8)
            .disabled(saving)
        }
        .preference(key: SettingsDraftKey.self, value: context.dirty)
        .preference(key: SettingsBusyKey.self, value: saving)
        .onChange(of: model.contextLength) { _, updated in context.receive(updated) }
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
        case .automation: L10n.text("Local automation model")
        case .review: L10n.text("Local review model")
        case .chat: L10n.text("Chat")
        case .task: L10n.text("Task")
        case .schedule: L10n.text("Scheduled task")
        case .computer: L10n.text("Computer Use")
        }
        guard let title else { return role }
        return L10n.text("\(role) · \(title)")
    }
}

func modelBytes(_ count: Int64) -> String {
    count.formatted(.byteCount(style: .file).locale(L10n.locale))
}
