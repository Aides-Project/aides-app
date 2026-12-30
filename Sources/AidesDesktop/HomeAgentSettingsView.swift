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

    static func reviewStatus(_ snapshot: HomeAgentSnapshot) -> String? {
        guard snapshot.settings.suggestions else { return nil }
        if !snapshot.settings.enabled { return L10n.text("Preference saved. Home Agent is off.") }
        if !snapshot.modelAvailable { return L10n.text("Preference saved. Model review needs a model on the host.") }
        if (snapshot.settings.pausedUntil ?? .distantPast) > .now {
            return L10n.text("Preference saved. Model review is paused.")
        }
        return nil
    }

    static var clearScope: String {
        L10n.text("This clears private Home conversations started on this Mac. On all devices it also clears event links, conversations that rely on them and item history, including follows and snoozes. Other devices keep unrelated private conversations. Original tasks and chats stay in place. Active items may reappear.")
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

    static func failure(_ error: Error, asking: Bool = false) -> String {
        if asking, case ServerError.response(429, _) = error {
            return L10n.text("The host model is busy. Your question is still here. Try again shortly.")
        }
        if asking, case ServerError.response(504, _) = error {
            return L10n.text("The host model took too long. Your question is still here. Try again.")
        }
        if case ServerError.response(409, _) = error {
            return L10n.text("Home has changed. Check the latest items and try again.")
        }
        return L10n.text("Couldn’t update Home. Check your connection and try again.")
    }
}

struct HomeAgentSettingsView: View {
    let workspace: Workspace
    let manageMemory: (() -> Void)?
    let manageModels: () -> Void
    @ViewState private var busy = false
    @ViewState private var failure: String?
    @ViewState private var cleared = false
    @ViewState private var clearing = false
    @ViewState private var disabling = false

    static func options(current: UUID?, models: [ModelProfile]) -> [DesktopOption<UUID?>] {
        let installed = models.filter { $0.kind == .mlx && $0.canRun && $0.connectionID == nil && !$0.model.isEmpty }
        var options: [DesktopOption<UUID?>] = [.init(nil, L10n.text("No local model"))]
        if let current, !installed.contains(where: { $0.id == current }) {
            options.append(.init(current, L10n.text("Model unavailable"), systemImage: "exclamationmark.circle", disabled: true))
        }
        return options + installed.map { .init($0.id, $0.localPickerName, systemImage: "cpu") }
    }

    var body: some View {
        Group {
            if !workspace.home.supported {
                Text(L10n.text("Update Aides on the workspace host to use Home Agent."))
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
                Toggle(L10n.text("Enable Home Agent"), isOn: Binding(get: { settings.enabled }, set: { enabled in
                    if enabled { change(snapshot) { $0.enabled = true } }
                    else { disabling = true }
                }))
                .accessibilityIdentifier("home-agent-enabled")
                .confirmationDialog(L10n.text("Turn off Home Agent for this workspace?"), isPresented: $disabling,
                                    titleVisibility: .visible) {
                    Button(L10n.text("Turn off Home Agent"), role: .destructive) {
                        change(snapshot) { $0.enabled = false }
                    }
                    Button(L10n.text("Cancel"), role: .cancel) {}
                } message: {
                    Text(L10n.text("Home stops checking for changes, answering questions and sending notifications on every device. Chats, approvals and reminders stay in place. Home keeps event links, snoozed items, follows and conversations, and rechecks access and expiration when you turn it back on."))
                }
            } header: {
                DesktopSectionHeader(L10n.text("Across this workspace"))
            } footer: {
                Text(L10n.text("The host checks for authorized changes even when Home isn’t open. Turning Home off stops checks, answers and Home notifications on all devices."))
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
                    Text(L10n.text("Pausing automatic chat lookup for the workspace, an Area, a project or a chat excludes those tasks from Home suggestions and answers."))
                    Text(L10n.text("If you revoke access or archive, permanently delete or forget a source, its related Home records can’t be restored."))
                    DisclosureGroup(L10n.text("How Home checks sources")) {
                        Text(L10n.text("Home hides affected records during a pause and rechecks access when you resume. Tasks limited to one message or selected material stay excluded. Page approvals and automations use their own permissions."))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    SettingsDetail(L10n.text("Workspace host"), value: HomeAgentCopy.hostName(in: workspace))
                        .accessibilityIdentifier("home-agent-host")
                    DesktopPicker(L10n.text("Home model"), selection: binding(snapshot, \.modelID),
                                  options: Self.options(current: settings.modelID, models: workspace.state.models))
                        .accessibilityIdentifier("home-agent-model")
                    SettingsActions {
                        if settings.modelID != nil && !snapshot.modelAvailable {
                            Text(L10n.text("Model unavailable")).foregroundStyle(DesktopWarning())
                        }
                        Button(L10n.text("Manage models"), action: manageModels)
                    }
                }
            } footer: {
                Text(L10n.text("The Home model runs on the workspace host. Questions don’t switch to the cloud. To check a specific item, choose “Ask about this” on the item."))
                    .fixedSize(horizontal: false, vertical: true)
            }
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    Toggle(L10n.text("Use the Home model to assess related changes"), isOn: binding(snapshot, \.suggestions))
                        .accessibilityIdentifier("home-agent-suggestions")
                    if let status = HomeAgentCopy.reviewStatus(snapshot) {
                        Text(verbatim: status)
                            .desktopUIFont(.callout)
                            .foregroundStyle(DesktopSecondary())
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("home-agent-review-status")
                    }
                    if settings.enabled {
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
                    }
                }
            } header: {
                DesktopSectionHeader(L10n.text("Proactive suggestions"))
            } footer: {
                Text(L10n.text("Turning off model review keeps confirmed items available. Pausing hides items and stops Home notifications on all devices."))
                    .fixedSize(horizontal: false, vertical: true)
                if !snapshot.taskListChoices.isEmpty {
                    Text(L10n.text("While paused, you can still choose “View tasks by status” in Home."))
                        .fixedSize(horizontal: false, vertical: true)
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
                DesktopSectionHeader(L10n.text("Show items in Home"))
            } footer: {
                Text(L10n.text("Choose “Why now?” to check a link or deadline. Hiding a category stops its suggestions, follow-ups and notifications on all devices. Permissions stay the same."))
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
                Text(L10n.text("This Mac may notify you when an event moves up to within an hour and its linked approval is still pending. Turning this off leaves the inbox and other devices unchanged."))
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
        var settings = snapshot.settings
        update(&settings)
        if !settings.enabled { settings.pausedUntil = nil }
        var request = HomeAgentAction(workspaceID: snapshot.workspaceID, action: .settings)
        request.settings = settings
        perform(request)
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
