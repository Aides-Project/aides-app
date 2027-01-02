import AidesCore
import SwiftUI

extension HomeAgentItem.Kind {
    var preferenceTitle: String {
        switch self {
        case .approval: L10n.text("Waiting for approval")
        case .waiting: L10n.text("Tasks waiting for you")
        case .connection: L10n.text("Connection issues")
        case .meeting: L10n.text("Schedule changes")
        case .automation: L10n.text("Automation issues")
        case .dependency: L10n.text("Changes from another Area")
        }
    }
}

enum HomeAgentCopy {
    @MainActor static func hostName(in workspace: Workspace) -> String {
        if workspace.isLocalMode { return L10n.text("This Mac") }
        guard let id = workspace.files.board.host, workspace.state.devices.contains(where: { $0.id == id })
        else { return L10n.text("Unknown") }
        if id == workspace.deviceID { return L10n.text("This Mac") }
        let label = workspace.deviceLabel(id, includeHost: false)
        guard ModelContent.classify(label) == .ordinary, !label.contains("://") else { return L10n.text("Unknown") }
        return L10n.text("\(label) (another Mac)")
    }

    static var clearScope: String {
        L10n.text("This clears private Home conversations started on this Mac. On all devices it also clears event links, conversations that rely on them and item history, including follows and snoozes. Other devices keep unrelated private conversations. Your personal agent chat, other chats and original tasks stay in place. Active items may reappear.")
    }

    static func time(_ date: Date) -> String {
        date.formatted(.dateTime.hour().minute().locale(L10n.locale))
    }

    static func when(_ value: Date) -> String {
        Calendar.current.isDateInToday(value) ? time(value) : date(value)
    }

    static func date(_ date: Date) -> String {
        date.formatted(.dateTime.month(.abbreviated).day().hour().minute().locale(L10n.locale))
    }

    static func failure(_ error: Error) -> String {
        if case ServerError.response(409, _) = error {
            return L10n.text("Home has changed. Check the latest items and try again.")
        }
        return L10n.text("Couldn’t update Home. Check your connection and try again.")
    }
}

struct HomeAgentSettingsView: View {
    let workspace: Workspace
    let manageMemory: (() -> Void)?
    @ViewState private var busy = false
    @ViewState private var failure: String?
    @ViewState private var cleared = false
    @ViewState private var clearing = false
    @ViewState private var disabling = false

    var body: some View {
        Group {
            if !workspace.home.supported {
                Text(L10n.text("Update Aides on the workspace host to use Home services."))
                    .fixedSize(horizontal: false, vertical: true)
            } else if let snapshot = workspace.home.snapshot {
                form(snapshot)
            } else if workspace.home.loadFailed {
                HomeAgentUnavailable(workspace: workspace)
            } else {
                ProgressView(L10n.text("Loading Home…")).controlSize(.small)
            }
        }
        .preference(key: SettingsBusyKey.self, value: busy)
        .onChange(of: WorkspaceRouteLease(workspace)) {
            failure = nil
            busy = false
            cleared = false
            clearing = false
            disabling = false
        }
    }

    private func form(_ snapshot: HomeAgentSnapshot) -> some View {
        let settings = snapshot.settings
        let paused = settings.pausedUntil.flatMap { $0 > .now ? $0 : nil }
        return Form {
            Section {
                SettingsDetail(L10n.text("Workspace host"), value: HomeAgentCopy.hostName(in: workspace))
                    .accessibilityIdentifier("home-agent-host")
                Toggle(L10n.text("Enable Home services"), isOn: Binding(get: { settings.enabled }, set: { enabled in
                    if enabled { change(snapshot) { $0.enabled = true } }
                    else { disabling = true }
                }))
                .accessibilityIdentifier("home-agent-enabled")
                .confirmationDialog(L10n.text("Turn off Home services for this workspace?"), isPresented: $disabling,
                                    titleVisibility: .visible) {
                    Button(L10n.text("Turn off Home services"), role: .destructive) {
                        change(snapshot) { $0.enabled = false }
                    }
                    Button(L10n.text("Cancel"), role: .cancel) {}
                } message: {
                    Text(L10n.text("Home checks and notifications stop on all devices. Task lists, private history and background research become unavailable in Home. Chats, approvals and reminders stay in place. Home keeps event links, snoozed items, follows and conversations, and rechecks access and expiration when you turn services back on."))
                }
            } header: {
                DesktopSectionHeader(L10n.text("Across this workspace"))
            } footer: {
                Text(L10n.text("The host checks for authorized changes even when Home isn’t open. Your personal agent chat stays available with Home services off."))
                    .fixedSize(horizontal: false, vertical: true)
            }
            Section {
                SettingsPairLayout {
                    DesktopSectionHeader(L10n.text("Home sources"))
                    Button(L10n.text("Open memory settings")) { manageMemory?() }
                        .disabled(manageMemory == nil)
                        .accessibilityIdentifier("home-agent-memory")
                }
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    Text(L10n.text("Pausing automatic chat lookup for the workspace, an Area, a project or a chat hides related tasks from Home reminders and task lists."))
                    Text(L10n.text("If you revoke access or archive, permanently delete or forget a source, its related Home records can’t be restored."))
                    DisclosureGroup(L10n.text("How Home checks sources")) {
                        Text(L10n.text("Home hides affected records during a pause and rechecks access when you resume. Tasks limited to one message or selected material stay excluded. Page approvals and automations use their own permissions."))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            if settings.enabled {
                Section {
                    SettingsActions {
                        if let paused {
                            Text(L10n.text("Paused until \(HomeAgentCopy.date(paused))"))
                            Button(L10n.text("Resume now")) { change(snapshot) { $0.pausedUntil = nil } }
                        } else {
                            Button(L10n.text("Pause for one hour")) {
                                change(snapshot) { $0.pausedUntil = Date.now.addingTimeInterval(3600) }
                            }
                        }
                    }
                } header: {
                    DesktopSectionHeader(L10n.text("Pause reminders"))
                } footer: {
                    Text(L10n.text("Pausing hides Home items and stops Home notifications on all devices. Pending approvals stay in place."))
                        .fixedSize(horizontal: false, vertical: true)
                    if !snapshot.taskListChoices.isEmpty {
                        Text(L10n.text("While paused, you can still choose “View tasks by status” in Home."))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            Section {
                ForEach(HomeAgentItem.Kind.allCases, id: \.self) { kind in
                    Toggle(kind.preferenceTitle, isOn: Binding(get: { !settings.muted.contains(kind) }, set: { enabled in
                        change(snapshot) {
                            if enabled { $0.muted.remove(kind) }
                            else { $0.muted.insert(kind) }
                        }
                    }))
                }
            } header: {
                DesktopSectionHeader(L10n.text("Item categories"))
            } footer: {
                Text(L10n.text("Turning off a category hides its items and stops its Home notifications on all devices. Permissions stay the same."))
                    .fixedSize(horizontal: false, vertical: true)
            }
            workspaceHistory(snapshot)
            Section {
                Toggle(L10n.text("Home notifications"), isOn: binding(snapshot, \.notifications))
                    .accessibilityIdentifier("home-agent-notifications")
                if settings.notifications {
                    if workspace.home.notificationPermission == "denied" {
                        Text(L10n.text("Allow notifications for Aides in System Settings.")).foregroundStyle(DesktopWarning())
                    } else if workspace.home.notificationPermission == "unavailable" {
                        Text(L10n.text("Notifications are unavailable on this Mac.")).foregroundStyle(DesktopWarning())
                    }
                }
            } header: {
                DesktopSectionHeader(L10n.text("On this Mac"))
            } footer: {
                Text(L10n.text("This Mac may notify you when an event moves up to within an hour and its linked approval is still pending. Turning this off only silences Home notifications on this Mac."))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .formStyle(.desktopSettings)
        .onChange(of: settings.version) {
            disabling = false
            clearing = false
        }
        .toggleStyle(.switch)
        .disabled(busy || workspace.home.isRechecking)
        .safeAreaInset(edge: .bottom) {
            if let failure {
                Text(verbatim: failure).foregroundStyle(DesktopWarning()).padding(.vertical, 8)
            }
        }
    }

    private func workspaceHistory(_ snapshot: HomeAgentSnapshot) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 8) {
                Text(verbatim: HomeAgentCopy.clearScope)
                    .desktopUIFont(.callout)
                    .foregroundStyle(DesktopSecondary())
                    .fixedSize(horizontal: false, vertical: true)
                Button(L10n.text("Clear Home data…"), role: .destructive) { clearing = true }
                    .accessibilityIdentifier("home-agent-clear")
                    .confirmationDialog(L10n.text("Clear Home data?"), isPresented: $clearing, titleVisibility: .visible) {
                        Button(L10n.text("Clear Home data"), role: .destructive) {
                            perform(.init(workspaceID: snapshot.workspaceID, action: .clear))
                        }
                        Button(L10n.text("Cancel"), role: .cancel) {}
                    } message: {
                        Text(verbatim: HomeAgentCopy.clearScope)
                    }
                if cleared { Text(L10n.text("Home data cleared.")) }
            }
        } header: {
            DesktopSectionHeader(L10n.text("Workspace Home data"))
        }
    }

    private func binding<T>(_ snapshot: HomeAgentSnapshot, _ key: WritableKeyPath<HomeAgentSettings, T>) -> Binding<T> {
        Binding(get: { snapshot.settings[keyPath: key] }, set: { value in
            change(snapshot) { $0[keyPath: key] = value }
        })
    }

    private func change(_ snapshot: HomeAgentSnapshot, _ update: (inout HomeAgentSettings) -> Void) {
        perform(Self.settingsChange(snapshot, update))
    }

    static func settingsChange(_ snapshot: HomeAgentSnapshot, _ update: (inout HomeAgentSettings) -> Void) -> HomeAgentAction {
        var settings = snapshot.settings
        update(&settings)
        if !settings.enabled { settings.pausedUntil = nil }
        var request = HomeAgentAction(workspaceID: snapshot.workspaceID, action: .settings)
        request.settings = settings
        return request
    }

    private func perform(_ action: HomeAgentAction) {
        let lease = WorkspaceRouteLease(workspace)
        guard !busy, !workspace.home.isRechecking, workspace.home.snapshot?.workspaceID == action.workspaceID else { return }
        busy = true
        failure = nil
        cleared = false
        Task {
            defer { if lease == WorkspaceRouteLease(workspace) { busy = false } }
            guard lease == WorkspaceRouteLease(workspace) else { return }
            do {
                try await workspace.home.perform(action)
                guard lease == WorkspaceRouteLease(workspace) else { return }
                cleared = action.action == .clear
            } catch {
                guard lease == WorkspaceRouteLease(workspace) else { return }
                failure = HomeAgentCopy.failure(error)
            }
        }
    }
}

struct HomeAgentUnavailable: View {
    let workspace: Workspace

    var body: some View {
        VStack(spacing: 10) {
            Text(L10n.text("Home is unavailable."))
            Button(L10n.text("Retry")) { Task { await workspace.home.refresh() } }
                .buttonStyle(.desktopFlat)
        }
    }
}
