import AidesCore
import SwiftUI

struct OperationReviewerSettings: View {
    let workspace: Workspace
    let library: LocalModelLibrary
    @ViewState private var choice = OperationReviewerModel.qwen9B
    @ViewState private var status: OperationReviewerStatus?
    @ViewState private var busy = false
    @ViewState private var failure: String?
    @ViewState private var request = UUID()
    @ViewState private var download: LocalModelVariant?

    private var scope: String? {
        guard workspace.isConnected, !workspace.isPreview, let id = workspace.deviceID else { return nil }
        return workspace.address + "/" + id.uuidString
    }

    private var variant: LocalModelVariant? { status?.variants.first { $0.id == choice.rawValue } }
    private var installation: LocalModelInstallation? { library.installations.first { $0.id == choice.rawValue } }

    var body: some View {
        Section {
            if let status {
                Picker(L10n.text("Review on the server Mac"), selection: $choice) {
                    ForEach(OperationReviewerModel.allCases, id: \.self) { model in
                        if let option = status.variants.first(where: { $0.id == model.rawValue }) {
                            Text(model.name + " · " + modelBytes(option.sizeBytes)).tag(model)
                        }
                    }
                }.desktopSelectionControl()
                .disabled(busy)
                if let active = status.selection {
                    Text(active.model.name + " · " + label(status.state))
                        .accessibilityIdentifier("operation-reviewer-state")
                } else {
                    Text(label(.disabled)).foregroundStyle(.secondary)
                }
                Toggle(L10n.text("Enable reviewer"), isOn: Binding(get: { status.selection != nil },
                    set: { configure($0 ? .enable : .disable) }))
                    .toggleStyle(.switch)
                    .disabled(busy || library.isUpdating || (status.selection == nil && installation?.status != .downloaded))
                SettingsActions {
                    if let variant, installation?.status != .downloaded {
                        if installation?.status == .downloading {
                            Text(L10n.text("Download in progress"))
                        } else {
                            Button(L10n.text("Download")) { download = variant }
                        }
                    } else if let active = status.selection {
                        if active.model != choice {
                            Button(L10n.text("Use selected reviewer")) { configure(.enable) }
                        } else if status.state != .ready && status.state != .loading {
                            Button(L10n.text("Retry loading")) { configure(.enable) }
                        }
                    }
                }
                .disabled(busy || library.isUpdating)
                Text(workspace.isLocalMode
                    ? L10n.text("Reviews eligible operations on this Mac. Cloud request review stays separate.")
                    : L10n.text("Reviews eligible operations on the remote Mac. Cloud request review stays separate."))
                    .desktopUIFont(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else if failure == nil {
                ProgressView().controlSize(.small)
            }
            if let failure { ModelSettingsError(message: failure) }
        } header: {
            DesktopSectionHeader(L10n.text("Operation reviewer"))
        }
        .task(id: scope) {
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
                Task { await library.download(item, on: workspace) }
            }
            Button(L10n.text("Cancel"), role: .cancel) {}
        } message: { item in
            Text(L10n.text("Download \(item.repository) (\(modelBytes(item.sizeBytes))) on the server Mac? Enabling it is a separate step."))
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
        busy = true
        let change = OperationReviewerChange(action: action, model: action == .enable ? choice : nil,
                                             expectedID: status.selection?.id)
        Task { await update(change, for: scope) }
    }

    private func update(_ change: OperationReviewerChange?, for expected: String) async {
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
            if let selected = current.selection, status?.selection?.id != selected.id { choice = selected.model }
            status = current
            failure = nil
            if change != nil { await library.refresh(workspace) }
        } catch {
            guard !Task.isCancelled, expected == scope, id == request else { return }
            failure = L10n.error(error.localizedDescription)
            if change == nil { status = nil }
        }
    }
}
