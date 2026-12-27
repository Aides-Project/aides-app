import AidesCore
import SwiftUI

struct AccountMetadataDraft: Identifiable, Equatable {
    let id: UUID
    let scope: AccountActionScope
    var name: String
    var category: AccountCategory?
    var expectedExpiry: String?
    var reminderEnabled: Bool

    init(_ account: WorkspaceAccountSummary, workspace: UUID, revision: Int) {
        id = account.id
        scope = AccountActionScope(workspace: workspace, revision: revision, account: account.id, connections: nil)
        name = account.name
        category = account.category
        expectedExpiry = account.expectedExpiry
        reminderEnabled = account.reminderEnabled
    }

    var valid: Bool {
        AccountDisplayName.validated(name) != nil && (expectedExpiry == nil || expectedExpiry.flatMap(AccountExpiryDay.init) != nil)
    }

    @MainActor
    func save(_ client: ComponentClient) async throws {
        guard valid, let name = AccountDisplayName.validated(name), client.area == nil, client.revision == scope.revision,
              UUID(uuidString: client.catalog?.text("workspaceID") ?? "") == scope.workspace else {
            throw ServerError.invalidResponse
        }
        var fields = try scope.fields()
        fields["name"] = .string(name)
        fields["category"] = category.map { .string($0.rawValue) } ?? .null
        fields["expectedExpiry"] = expectedExpiry.map { .string($0) } ?? .null
        fields["reminderEnabled"] = .bool(reminderEnabled)
        let response = try await client.change("accountMetadata", fields, at: scope.revision)
        guard let next = response["revision"]?.intValue, next > scope.revision else { throw ServerError.invalidResponse }
    }
}

struct AccountMetadataControls: View {
    let workspace: Workspace
    let client: ComponentClient
    let revision: Int
    let account: WorkspaceAccountSummary
    let completion: () -> Void
    var editingChanged: (Bool) -> Void = { _ in }
    @ViewState private var edit: AccountMetadataDraft?
    @ViewState private var synced: AccountMetadataDraft?
    @ViewState private var permission = ""

    private var eligible: Bool {
        account.expectedExpiry != nil && account.reminderEnabled && !account.paused &&
            account.connections.contains { $0.status == .active && !$0.paused }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let value = account.expectedExpiry, let day = AccountExpiryDay(value) {
                TimelineView(.periodic(from: .now, by: 60)) { tick in
                    VStack(alignment: .leading, spacing: 4) {
                        SettingsDetail(L10n.text("Estimated expiry"), value: value)
                        if eligible, let days = day.daysRemaining(now: tick.date, in: .current) {
                            if days < 0 {
                                Text(L10n.text("The estimated date has passed. Check your access with the provider."))
                                    .foregroundStyle(DesktopWarning())
                            } else if days == 0 {
                                Text(L10n.text("Today is the estimated expiry date.")).foregroundStyle(DesktopWarning())
                            } else if day.reminderDue(now: tick.date, in: .current) {
                                Text(L10n.text("The estimated expiry date is within a week.")).foregroundStyle(DesktopWarning())
                            } else {
                                Text(L10n.text("Reminder set for 7 days before expiry.")).foregroundStyle(DesktopSecondary())
                            }
                        } else if !account.reminderEnabled {
                            Text(L10n.text("Expiry reminders are off.")).foregroundStyle(DesktopSecondary())
                        }
                    }.desktopUIFont(.callout)
                }
                if eligible, !workspace.isPreview {
                    if permission == "notDetermined" {
                        Button(L10n.text("Allow notifications on this Mac…")) {
                            Task {
                                await RecordNotifications.shared.authorize()
                                await checkPermission()
                                NotificationCenter.default.post(name: RecordNotifications.enabled, object: nil)
                            }
                        }
                    } else if permission == "denied" {
                        Text(L10n.text("To receive alerts on this Mac, allow Aides in System Settings → Notifications."))
                            .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                    }
                }
            }
            Button(L10n.text("Edit account details…")) {
                guard let id = workspace.currentWorkspaceID else { return }
                synced = nil
                edit = AccountMetadataDraft(account, workspace: id, revision: revision)
            }
            .accessibilityIdentifier("account-edit-metadata")
            .disabled(!workspace.isConnected || client.busy || workspace.currentWorkspaceID == nil)
        }
        .task(id: eligible) { await checkPermission() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await checkPermission() }
        }
        .onChange(of: edit != nil) { editingChanged(edit != nil) }
        .onChange(of: revision) {
            guard let edit, edit.scope.workspace == workspace.currentWorkspaceID,
                  edit.id == account.id else { return }
            synced = AccountMetadataDraft(account, workspace: edit.scope.workspace, revision: revision)
        }
        .managementFocusRestore(coveredBy: edit != nil)
        .sheet(item: $edit) { initial in
            AccountMetadataEditor(client: client, initial: initial, currentWorkspace: {
                workspace.isConnected ? workspace.currentWorkspaceID : nil
            }, synced: $synced, completion: completion)
        }
    }

    private func checkPermission() async {
        guard !workspace.isPreview, eligible else { permission = ""; return }
        permission = await RecordNotifications.shared.localPermission()
    }
}

struct AccountMetadataEditor: View {
    let currentWorkspace: () -> UUID?
    let client: ComponentClient
    @Binding var synced: AccountMetadataDraft?
    let completion: () -> Void
    @Environment(\.dismiss) private var dismiss
    @ViewState private var fields: AccountMetadataFields
    private var draft: AccountMetadataDraft { fields.draft }
    @ViewState private var discard = false
    @ViewState private var saving = false
    @ViewState private var failed = false

    init(client: ComponentClient, initial: AccountMetadataDraft, currentWorkspace: @escaping () -> UUID?,
         synced: Binding<AccountMetadataDraft?> = .constant(nil), completion: @escaping () -> Void) {
        self.currentWorkspace = currentWorkspace
        self.client = client
        self._synced = synced
        self.completion = completion
        _fields = ViewState(initialValue: AccountMetadataFields(initial))
    }

    static var purposes: [DesktopOption<AccountCategory?>] {
        [DesktopOption<AccountCategory?>(nil, L10n.text("Uncategorized"))] +
            AccountCategory.allCases.map { DesktopOption<AccountCategory?>($0, $0.localizedTitle) }
    }

    private var dirty: Bool { draft != fields.base }
    private var current: Bool {
        currentWorkspace() == fields.base.scope.workspace && client.revision == fields.base.scope.revision
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            DesktopSectionHeader(L10n.text("Edit account details"))
            let day = draft.expectedExpiry.flatMap(AccountExpiryDay.init)
            Form {
                VStack(alignment: .leading, spacing: 6) {
                    DesktopEditableField(L10n.text("Display name"), text: $fields.name.value, kind: .name,
                                         onRevert: { [previous = fields.name] in fields.revertName(to: previous) })
                        .accessibilityIdentifier("account-display-name")
                    if AccountDisplayName.validated(draft.name) == nil {
                        Text(L10n.text("Use a single line with 1 to 120 characters.")).desktopUIFont(.callout)
                            .foregroundStyle(DesktopWarning())
                    }
                    SettingsConflictNotice(field: $fields.name, label: L10n.text("Display name"),
                                           summary: fields.name.latest)
                }
                VStack(alignment: .leading, spacing: 6) {
                    DesktopPicker(L10n.text("Purpose"), selection: $fields.category.value, options: Self.purposes)
                        .accessibilityIdentifier("account-purpose")
                    SettingsConflictNotice(field: $fields.category, label: L10n.text("Purpose"),
                                           summary: fields.category.latest?.localizedTitle ?? L10n.text("Uncategorized"))
                }
                VStack(alignment: .leading, spacing: 6) {
                    if let day {
                        SettingsField(L10n.text("Estimated expiry")) {
                            DatePicker(L10n.text("Estimated expiry"), selection: Binding(
                                get: { day.pickerDate }, set: { fields.expiry.value = AccountExpiryDay.day($0, in: .gmt) }),
                                displayedComponents: [.date])
                                .labelsHidden()
                                .environment(\.timeZone, .gmt)
                                .environment(\.calendar, Calendar(identifier: .gregorian))
                                .desktopSelectionControl().accessibilityIdentifier("account-expiry")
                        }
                        Button(L10n.text("Clear estimated date")) { fields.expiry.value = nil }
                    } else {
                        Button(L10n.text("Set estimated expiry…")) {
                            fields.expiry.value = AccountExpiryDay.day(.now, in: .current)
                        }
                    }
                    Text(L10n.text("The date is for reminders only. It won’t change your credentials or disconnect this account."))
                        .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                    SettingsConflictNotice(field: $fields.expiry, label: L10n.text("Estimated expiry"),
                                           summary: fields.expiry.latest ?? L10n.text("None"))
                }
                if day != nil || fields.reminder.conflict {
                    VStack(alignment: .leading, spacing: 6) {
                        if day != nil {
                            Toggle(L10n.text("Remind me 7 days in advance"), isOn: $fields.reminder.value)
                                .toggleStyle(.switch).accessibilityIdentifier("account-reminder")
                        }
                        SettingsConflictNotice(field: $fields.reminder, label: L10n.text("Remind me 7 days in advance"))
                    }
                }
            }.formStyle(.desktopSettings).disabled(saving)
            if failed || (!current && !saving) {
                Text(L10n.text("The change could not be confirmed. Reload and check the current status."))
                    .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
            }
            SettingsActions(alignment: .trailing) {
                Button(L10n.text("Cancel"), action: requestClose)
                    .keyboardShortcut(.cancelAction).disabled(saving)
                    .accessibilityIdentifier("account-metadata-cancel")
                Button(L10n.text("Save")) { save() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.desktopFlatProminent)
                    .accessibilityIdentifier("account-metadata-save")
                    .disabled(!dirty || !draft.valid || fields.conflict || !current || client.busy || saving)
            }
        }
        .padding(14)
        .accountPanel(width: 480, height: 540)
        .managementFocusRestore(coveredBy: discard)
        .preference(key: SettingsDraftKey.self, value: dirty)
        .preference(key: SettingsBusyKey.self, value: saving || discard)
        .onChange(of: synced, initial: true) {
            if let synced {
                fields.receive(synced)
                if current { failed = false }
            }
        }
        .accountEditorExit(blocked: saving || discard, dirty: dirty, requestClose: requestClose)
        .alert(L10n.text("Discard unsaved changes?"), isPresented: $discard) {
            Button(L10n.text("Keep editing"), role: .cancel) {}
            Button(L10n.text("Discard changes"), role: .destructive) { close() }
        }
    }

    private func requestClose() {
        guard !saving, !discard else { return }
        if dirty { discard = true } else { close() }
    }

    private func close() {
        dismiss()
        if failed || !current { completion() }
    }

    private func save() {
        guard !saving, current, dirty, draft.valid, !fields.conflict, !client.busy else { return }
        let submitted = draft
        saving = true
        Task {
            do {
                try await submitted.save(client)
                guard currentWorkspace() == submitted.scope.workspace else { return }
                dismiss()
                completion()
                NotificationCenter.default.post(name: RecordNotifications.enabled, object: nil)
            } catch {
                saving = false
                failed = true
                completion()
            }
        }
    }
}
