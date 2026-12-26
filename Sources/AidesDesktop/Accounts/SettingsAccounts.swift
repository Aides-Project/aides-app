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
        .buttonStyle(.desktopFlat)
        .disabled(client.busy || loading)
        .task(id: refresh) { await load() }
        .onChange(of: workspace.state.revision) {
            if !editingMetadata && !client.busy && accountEditor == nil && retirement == nil && recovery == nil { reload() }
        }
        .onChange(of: client.busy) {
            // Nested editors can replace the catalog before their sheet dismisses.
            if !editingMetadata, !client.busy, let snapshot, snapshot.directory.revision != client.revision,
               accountEditor == nil, retirement == nil, recovery == nil { reload() }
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
        // Include editor sheets in the same scope as the account list.
        .componentArtwork(client: client, workspace: workspace)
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
                    // Refresh after closing. A remote edit must not unmount an open
                    // draft. The host still checks the original revision at save.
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

    private func reload() { refresh = UUID() }

    private func load() async {
        guard !client.busy else { return }
        let ticket = refresh
        loading = true
        defer { if ticket == refresh { loading = false } }
        do {
            let current = try await client.loadAccounts(workspace: workspaceID)
            guard ticket == refresh, !Task.isCancelled else { return }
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
            snapshot = nil
            self.error = error is ComponentClient.DirectoryError
                ? L10n.text("Update the App Server to manage workspace accounts.")
                : (PageReadBatch.connectionMessage(for: error) ??
                   L10n.text("Could not check account access. Reload to confirm the workspace and permissions."))
        }
    }
}
