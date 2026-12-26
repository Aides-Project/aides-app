import AidesCore
import SwiftUI

struct AccountNavigation: Sendable {
    let open: @MainActor @Sendable (UUID, UUID?) -> Void
}

extension EnvironmentValues {
    @Entry var accountNavigation: AccountNavigation?
}

struct SettingsAccounts: View {
    let workspace: Workspace
    let location: AccountLocation?
    let navigate: (AccountLocation?) -> Void

    var body: some View {
        if let session = ChatSession(workspace), workspace.componentAccountChannel != nil,
           let id = workspace.currentWorkspaceID {
            AccountsPane(workspace: workspace, workspaceID: id, location: location, navigate: navigate)
                .id(id).id(session)
        } else {
            ContentUnavailableView(L10n.text("Not connected"), systemImage: "wifi.slash",
                description: Text(L10n.text("Reconnect in Settings → Server to manage components.")))
        }
    }
}

struct AccountsPane: View {
    let workspace: Workspace
    let workspaceID: UUID
    let location: AccountLocation?
    let navigate: (AccountLocation?) -> Void
    @FocusedValue(\.manageComponents) private var components
    @Environment(\.scenePhase) private var phase
    @ViewState private var client: ComponentClient
    @ViewState private var snapshot: AccountsSnapshot?
    @ViewState private var filter = AccountsSnapshot.Filter.all
    @ViewState private var accountEditor: AccountConnectTarget?
    @ViewState private var recovery: AccountRecoveryTarget?
    @ViewState private var retirement: AccountRetirementRequest?
    @ViewState private var pause: ComponentConfirmation?
    @ViewState private var receipts = [AccountActionReceipt]()
    @ViewState private var latest: AccountActionReceipt?
    @ViewState private var receiptError = false
    @ViewState private var error: String?
    @ViewState private var actionFailed = false
    @ViewState private var loading = false
    @ViewState private var editingMetadata = false
    @ViewState private var refresh = UUID()
    @ViewState private var pendingRead = false

    init(workspace: Workspace, workspaceID: UUID, client: ComponentClient? = nil, location: AccountLocation?,
         navigate: @escaping (AccountLocation?) -> Void) {
        self.workspace = workspace
        self.workspaceID = workspaceID
        self.location = location
        self.navigate = navigate
        _client = ViewState(initialValue: client ?? ComponentClient(workspace: workspace, area: nil))
    }

    var body: some View {
        Form {
            Section {
                HStack {
                    if location != nil {
                        Button { navigate(nil) } label: {
                            Label(L10n.text("All accounts"), systemImage: "chevron.left")
                        }
                    } else if let snapshot {
                        addAccount(snapshot.directory.revision)
                    }
                    Spacer()
                    if loading || client.busy { ProgressView().controlSize(.small) }
                    Button(L10n.text("Reload")) { actionFailed = false; reload() }
                        .disabled(loading || client.busy)
                }
                if let error {
                    Text(error).foregroundStyle(DesktopWarning())
                }
                if actionFailed {
                    Text(L10n.text("The change could not be confirmed. Reload and check the current status."))
                        .foregroundStyle(DesktopWarning())
                }
                if let latest {
                    receiptView(latest)
                    Button(L10n.text("Done")) { self.latest = nil }
                }
            }
            if let snapshot, editingMetadata || snapshot.directory.revision == client.revision {
                content(snapshot)
                receiptSection
            }
        }
        .formStyle(.grouped)
        .componentArtwork(client: client)
        .buttonStyle(.desktopFlat)
        .disabled(client.busy || (loading && !editingMetadata))
        .task(id: refresh) { await load() }
        .onChange(of: workspace.state.revision) { reload() }
        .onChange(of: workspace.files.board.accessSequence) { reload() }
        .onChange(of: phase) { if phase == .active { reload() } }
        .onChange(of: client.busy) {
            // A failed write can leave the catalog revision unchanged. The
            // invalidation that arrived during that write still needs a read.
            if !client.busy, pendingRead || snapshot?.directory.revision != client.revision { reload() }
        }
        .onDisappear { client.invalidate() }
        .sheet(item: $accountEditor, onDismiss: reload) { target in
            ComponentAccountEditor(workspace: workspace, client: client, revision: target.revision,
                                   item: target.item, entry: target.entry)
        }
        .sheet(item: $recovery, onDismiss: reload) { target in
            AccountRecoverySheet(workspace: workspace, client: client, target: target)
        }
        .sheet(item: $retirement, onDismiss: reload) { request in
            AccountReviewSheet(request: request, client: client) { result in
                latest = result
                if result.local == .removed {
                    if case .all = request.target { navigate(nil) }
                    else if case .connection = location?.destination { navigate(nil) }
                }
            }
        }
        .alert(pause?.title ?? "Aides", isPresented: Binding(get: { pause != nil },
            set: { if !$0 { pause = nil } }), presenting: pause) { review in
            Button(review.button) {
                Task {
                    do { try await review.perform() }
                    catch { actionFailed = true }
                    reload()
                }
            }
            Button(L10n.text("Cancel"), role: .cancel) {}
        } message: { Text($0.summary) }
    }

    @ViewBuilder private func content(_ value: AccountsSnapshot) -> some View {
        if let location {
            if let account = value.account(at: location) {
                AccountDetails(workspace: workspace, client: client, directory: value.directory, account: account,
                               highlighted: highlighted, pause: confirmPause, recover: { recovery = $0 },
                               retire: { retirement = $0 }, reload: reload) { active in
                    // Keep the same sheet identity as incoming metadata merges.
                    // Closing always reconciles the final host state.
                    editingMetadata = active
                    if !active { reload() }
                }
                .id(account.id)
            } else {
                Text(L10n.text("This account or connection is no longer available."))
            }
        } else {
            AccountsIndex(workspace: workspace, snapshot: value, items: client.installations, filter: $filter,
                          select: { navigate($0) })
        }
    }

    @ViewBuilder private func addAccount(_ revision: Int) -> some View {
        let choices = AccountConnectTarget.targets(client.installations, revision: revision)
        if !choices.isEmpty {
            Menu {
                ForEach(choices) { choice in
                    Button { accountEditor = choice } label: {
                        let suffix = String(choice.item.fieldID.prefix(8))
                        ComponentLabel(item: choice.item, title: [choice.item.packageLabel, suffix,
                            choice.item.displayName("connector", choice.entry)].joined(separator: " · "))
                    }
                }
            } label: {
                Label(L10n.text("Add account…"), systemImage: "plus")
            }
            .fixedSize()
            .accessibilityIdentifier("settings-account-add")
        } else if let components {
            Button(L10n.text("Browse components")) { components.perform() }
        }
    }

    private var highlighted: UUID? {
        if case .connection(let id) = location?.destination { return id }
        return nil
    }

    @ViewBuilder private var receiptSection: some View {
        if receiptError {
            Text(L10n.text("Recent receipts are unavailable. Reload to check credential cleanup."))
                .foregroundStyle(DesktopWarning())
        }
        let others = receipts.filter { $0.id != latest?.id }
        if !others.isEmpty {
            Section {
                ForEach(others.filter(\.cleanupPending)) { row in receiptView(row) }
                let completed = others.filter { !$0.cleanupPending }
                if !completed.isEmpty {
                    DisclosureGroup(L10n.text("Recent receipts")) {
                        ForEach(completed) { row in receiptView(row) }
                    }
                }
            } header: { DesktopSectionHeader(L10n.text("Disconnects and removals")) }
        }
    }

    private func receiptView(_ row: AccountActionReceipt) -> some View {
        AccountReceiptView(receipt: row) {
            guard let revision = snapshot?.directory.revision else { return }
            Task {
                do { latest = try await client.retryCleanup(row, workspace: workspaceID, at: revision) }
                catch { actionFailed = true }
                reload()
            }
        }
    }

    private func confirmPause(_ scope: AccountActionScope, _ paused: Bool, _ name: String) {
        let title = paused ? L10n.text("Pause access?") : L10n.text("Resume access?")
        let summary = paused
            ? L10n.text("Access, automations and pending approvals stop. Credentials and bindings are kept. Check any writes already sent.")
            : L10n.text("Only valid connections and previously enabled choices can resume. Pending writes and approvals will not replay.")
        pause = ComponentConfirmation(title: title, summary: name + "\n" + summary,
                                      button: paused ? L10n.text("Pause") : L10n.text("Resume")) {
            try await client.setPaused(paused, for: scope)
        }
    }

    private var readBlocked: Bool {
        // Sign-in and destructive reviews own their own frozen revision until
        // dismissal. Only the field editor can merge a new account snapshot.
        client.busy || accountEditor != nil || retirement != nil || recovery != nil
    }

    private func reload() {
        pendingRead = true
        if !readBlocked { refresh = UUID() }
    }

    private func load() async {
        guard !Task.isCancelled else { return }
        guard !readBlocked else { pendingRead = true; return }
        pendingRead = false
        let ticket = refresh
        loading = true
        defer { if ticket == refresh { loading = false } }
        do {
            let current = try await client.loadSettingsAccounts(workspace: workspaceID,
                minimumRevision: snapshot?.directory.revision)
            guard ticket == refresh, !Task.isCancelled else { return }
            guard !readBlocked else { pendingRead = true; return }
            if let location, current.account(at: location) == nil {
                editingMetadata = false
                pause = nil
            }
            snapshot = current
            error = nil
            do {
                let rows = try await client.accountReceipts(workspace: workspaceID, at: current.directory.revision)
                guard ticket == refresh, !Task.isCancelled else { return }
                receipts = rows
                if let latest, let newer = rows.first(where: { $0.id == latest.id }) { self.latest = newer }
                receiptError = false
            } catch {
                guard ticket == refresh, !Task.isCancelled else { return }
                receipts = []
                receiptError = true
            }
        } catch {
            guard ticket == refresh, !Task.isCancelled else { return }
            guard !readBlocked else { pendingRead = true; return }
            snapshot = nil
            receipts = []
            latest = nil
            pause = nil
            editingMetadata = false
            self.error = error is ComponentClient.DirectoryError
                ? L10n.text("Update the App Server to manage workspace accounts.")
                : (PageReadBatch.connectionMessage(for: error) ??
                   L10n.text("Could not check account access. Reload to confirm the workspace and permissions."))
        }
    }
}

extension ComponentClient {
    /// The revision, catalog and directory are separate reads. A peer can
    /// commit in between. Retry only that read race, never a mutation.
    func loadSettingsAccounts(workspace: UUID, minimumRevision: Int?) async throws -> AccountsSnapshot {
        let result: AccountsSnapshot
        do {
            result = try await loadAccounts(workspace: workspace)
        } catch ServerError.invalidResponse, ServerError.response(409, _) {
            try Task.checkCancellation()
            guard !busy, let revision, UUID(uuidString: catalog?.text("workspaceID") ?? "") == workspace else {
                throw ServerError.invalidResponse
            }
            let stamp = try await request("revision")
            guard let next = stamp["revision"]?.intValue, next > revision else {
                throw ServerError.invalidResponse
            }
            result = try await loadAccounts(workspace: workspace)
        }
        if let minimumRevision, result.directory.revision < minimumRevision { throw ServerError.invalidResponse }
        return result
    }
}
