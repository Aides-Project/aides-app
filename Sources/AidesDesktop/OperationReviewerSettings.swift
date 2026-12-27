import AidesCore
import SwiftUI

struct OperationReviewerSettings: View {
    let workspace: Workspace
    let library: LocalModelLibrary
    @Environment(\.desktopPalette) private var palette
    @ViewState private var choice = OperationReviewerModel.qwen9B
    @ViewState private var status: OperationReviewerStatus?
    @ViewState private var busy = false
    @ViewState private var failure: String?
    @ViewState private var request = UUID()
    @ViewState private var download: LocalModelVariant?

    private var scope: ModelHost? { workspace.isPreview ? nil : ModelHost(workspace) }

    private var variant: LocalModelVariant? { status?.variants.first { $0.id == choice.rawValue } }
    private var installation: LocalModelInstallation? { library.installations.first { $0.id == choice.rawValue } }

    var body: some View {
        Section {
            Label(ModelHost.label(workspace), systemImage: workspace.isLocalMode ? "desktopcomputer" : "network")
                .desktopUIFont(.callout).foregroundStyle(palette.secondary.color)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("operation-reviewer-host")
            if let status {
                DesktopPicker(L10n.text("Review on the server Mac"), selection: $choice,
                              options: reviewerOptions(status))
                    .disabled(busy)
                reviewerControls(status)
            } else if failure == nil {
                ProgressView().controlSize(.small).accessibilityLabel(L10n.text("Loading reviewer…"))
            }
            if let error = library.actionError { ModelSettingsError(message: error) }
            if let error = library.refreshError {
                VStack(alignment: .leading, spacing: 6) {
                    ModelSettingsError(message: error)
                    Button(L10n.text("Retry")) { Task { await library.refresh(workspace) } }
                }
            }
            if let failure {
                VStack(alignment: .leading, spacing: 6) {
                    ModelSettingsError(message: failure)
                    Button(L10n.text("Retry")) {
                        guard let scope, !busy else { return }
                        busy = true
                        Task { await update(nil, for: scope) }
                    }
                    .disabled(busy)
                }
            }
        } header: {
            DesktopSectionHeader(L10n.text("Operation reviewer"))
        }
        .preference(key: SettingsBusyKey.self, value: busy)
        .task(id: scope) {
            download = nil
            library.clearActionError()
            request = UUID()
            status = nil
            failure = nil
            busy = false
            guard let scope else { return }
            while !Task.isCancelled && scope == self.scope {
                if !busy { await update(nil, for: scope) }
                do { try await Task.sleep(for: .seconds(status?.state == .loading ? 1 : 5)) }
                catch { return }
            }
        }
        .confirmationDialog(L10n.text("Download operation reviewer?"), isPresented: Binding(
            get: { download != nil }, set: { if !$0 { download = nil } }
        ), titleVisibility: .visible, presenting: download) { item in
            Button(L10n.text("Download")) {
                guard let target = scope, !busy, inventoryReady, variant?.id == item.id,
                      variant?.sizeBytes == item.sizeBytes, variant?.repository == item.repository,
                      installation?.status != .downloaded, installation?.status != .downloading else { return }
                Task { await library.download(item, on: workspace, target: target) }
            }
            Button(L10n.text("Cancel"), role: .cancel) {}
        } message: { item in
            Text(ModelHost.reviewer(item, on: ModelHost.label(workspace)))
        }
    }

    private var inventoryReady: Bool {
        !library.isUpdating && !library.isLoading && library.refreshError == nil
    }

    private func reviewerControls(_ status: OperationReviewerStatus) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle(isOn: Binding(get: { status.selection != nil }, set: { configure($0 ? .enable : .disable) })) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(L10n.text("Enable reviewer"))
                    Text(ccText("Changes apply immediately to the workspace.", "更改立即对整个工作区生效。"))
                        .desktopUIFont(.caption).foregroundStyle(palette.secondary.color)
                }
            }
            .toggleStyle(.switch)
            .disabled(busy || (status.selection == nil && (!inventoryReady || installation?.status != .downloaded || variant == nil)))
            if let active = status.selection {
                if active.model != choice {
                    SettingsDetail(ccText("Current reviewer", "当前审核模型"), value: active.model.displayName)
                }
                Text(label(status.state))
                    .desktopUIFont(.callout)
                    .accessibilityIdentifier("operation-reviewer-state")
            }
            if busy || library.isLoading {
                ProgressView().controlSize(.small).accessibilityLabel(L10n.text("Loading reviewer…"))
            } else if library.refreshError == nil {
                reviewerActions(status).disabled(library.isUpdating)
            }
            if let error = installation?.error { ModelSettingsError(message: error) }
            Text(workspace.isLocalMode
                ? L10n.text("Reviews eligible operations on this Mac. Cloud request review stays separate.")
                : L10n.text("Reviews eligible operations on the remote Mac. Cloud request review stays separate."))
                .desktopUIFont(.caption).foregroundStyle(palette.secondary.color).fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private func reviewerActions(_ status: OperationReviewerStatus) -> some View {
        if let variant {
            if let item = installation, item.status == .downloading {
                ModelDownloadProgress(item: item)
                Button(L10n.text("Cancel download")) {
                    guard let target = scope, inventoryReady else { return }
                    Task { await library.cancel(variant.id, on: workspace, target: target) }
                }
                .accessibilityIdentifier("operation-reviewer-cancel-download")
            } else if installation?.status != .downloaded {
                let size = modelBytes(variant.sizeBytes)
                Button(ccText("Download (\(size))", "下载（\(size)）")) { download = variant }
            } else if let active = status.selection {
                if active.model != choice {
                    Button(L10n.text("Use selected reviewer")) { configure(.enable) }
                } else if status.state != .ready && status.state != .loading {
                    Button(L10n.text("Retry loading")) { configure(.enable) }
                }
            }
        } else {
            Text(L10n.text("Reviewer unavailable")).foregroundStyle(DesktopWarning())
        }
    }

    private func reviewerOptions(_ status: OperationReviewerStatus) -> [DesktopOption<OperationReviewerModel>] {
        OperationReviewerModel.allCases.compactMap { model in
            guard let option = status.variants.first(where: { $0.id == model.rawValue }) else { return nil }
            return .init(model, model.displayName, detail: modelBytes(option.sizeBytes))
        }
    }

    private func label(_ state: OperationReviewerStatus.State) -> String {
        switch state {
        case .disabled: L10n.text("Operation review is off")
        case .missing: L10n.text("Reviewer not installed")
        case .loading: L10n.text("Loading reviewer…")
        case .ready: L10n.text("Reviewer ready")
        case .unavailable: L10n.text("Reviewer unavailable")
        case .insufficientMemory: L10n.text("Insufficient memory for the reviewer")
        }
    }

    private func configure(_ action: OperationReviewerChange.Action) {
        guard let scope, !busy, let status else { return }
        if action == .enable {
            guard inventoryReady, variant != nil, installation?.status == .downloaded else { return }
        }
        busy = true
        let change = OperationReviewerChange(action: action, model: action == .enable ? choice : nil,
                                             expectedID: status.selection?.id)
        Task { await update(change, for: scope) }
    }

    private func update(_ change: OperationReviewerChange?, for expected: ModelHost) async {
        guard expected == scope else { return }
        let id = UUID()
        request = id
        defer { if request == id { busy = false } }
        do {
            let client = try workspace.authenticated()
            let path = ["local-models", "operation-reviewer"]
            let current: OperationReviewerStatus
            if let change { current = try await client.post(path, body: change) }
            else { current = try await client.get(path) }
            guard !Task.isCancelled, expected == scope, id == request else { return }
            if let selected = current.selection, status?.selection?.id != selected.id {
                choice = selected.model
            } else if !current.variants.contains(where: { $0.id == choice.rawValue }),
                      let first = current.variants.compactMap({ OperationReviewerModel(rawValue: $0.id) }).first {
                choice = first
            }
            status = current
            failure = nil
            if change != nil { await library.refresh(workspace) }
        } catch {
            guard !Task.isCancelled, expected == scope, id == request else { return }
            failure = L10n.error(error.localizedDescription)
            // A failed POST can mean the host changed and its response was lost.
            // Re-read before allowing another change or showing the toggle again.
            status = nil
        }
    }
}

private extension OperationReviewerModel {
    var displayName: String { LocalModelDisplay.name(name, variantID: rawValue) }
}
