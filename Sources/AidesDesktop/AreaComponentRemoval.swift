import AidesCore
import SwiftUI

private enum AreaComponentRemovedKey: EnvironmentKey {
    static let defaultValue: (@MainActor @Sendable (UUID, String) -> Void)? = nil
}

extension EnvironmentValues {
    var areaComponentRemoved: (@MainActor @Sendable (UUID, String) -> Void)? {
        get { self[AreaComponentRemovedKey.self] }
        set { self[AreaComponentRemovedKey.self] = newValue }
    }
    @Entry var areaFeatureRequest: UUID?
}

/// A leave confirmation authorizes only this exact Area, lease and package.
@MainActor
struct AreaComponentRemoval {
    let areaID: UUID
    let areaName: String
    let item: ComponentJSON
    let revision: Int
    let host: ComponentUpdateHost?
    let epoch: UUID
    let summary: String
    private let workspaceID: UUID
    private let hostName: String?

    static var label: String { L10n.text("Remove from this Area") }

    static func label(area: String) -> String {
        L10n.text("Remove from \(area)…")
    }

    init?(client: ComponentClient, area: Area, item: ComponentJSON, host: ComponentUpdateHost?, hostName: String?) {
        guard client.project == nil, client.area == area.id, client.membershipProjectionComplete, !client.busy,
              client.catalog?["bindings"]?.arrayValue != nil,
              let revision = client.revision, client.isMember(item),
              CenterAreaStatus.current(item, in: client) == item,
              let id = UUID(uuidString: client.catalog?.text("workspaceID") ?? ""),
              host?.workspace == nil || host?.workspace == id else { return nil }
        self.areaID = area.id
        self.areaName = area.name
        self.item = item
        self.revision = revision
        self.host = host
        self.epoch = client.epoch
        self.workspaceID = id
        self.hostName = hostName
        self.summary = Self.summary(item: item, area: area, hostName: hostName, client: client)
    }

    // The host retires every saved entry, including choices the user already
    // disabled. An inactive projection alone does not mean the user turned it off.
    private static func setting(_ binding: ComponentJSON, item: ComponentJSON, client: ComponentClient) -> String {
        let nickname = binding["widgetLayout"]?.text("name").trimmed ?? ""
        let title = nickname.isEmpty ? client.entryTitle(binding) : nickname
        let entry: String = switch binding.text("kind") {
        case "view": L10n.text("Page: ") + title
        case "skill": L10n.text("Skill: ") + title
        case "widget": L10n.text("Widget: ") + title
        default: title
        }
        if binding["configuredEnabled"] == .bool(false) {
            return entry + L10n.text(" (already disabled)")
        }
        if !client.canUseComponents(for: item) {
            return entry + L10n.text(" (inactive)")
        }
        switch binding["enabled"]?.boolValue {
        case true: return entry
        case false: return entry + L10n.text(" (inactive)")
        case nil: return entry + L10n.text(" (status unknown)")
        }
    }

    static func summary(item: ComponentJSON, area: Area, hostName: String?, client: ComponentClient?) -> String {
        var lines = [L10n.text("Remove “\(item.componentName)” from “\(area.name)”?")]
        if let hostName { lines.append(L10n.text("Workspace host: \(hostName)")) }
        if let client, client.area == area.id, client.project == nil {
            if client.installations.contains(where: { $0.componentName == item.componentName && $0.fieldID != item.fieldID }) {
                lines.append(item.sourceLabel)
                lines.append(item.fieldID)
            }
            let bindings = client.bindings.filter { $0.text("installation") == item.fieldID }
            let grants = Set(bindings.map(\.fieldID).filter { !$0.isEmpty })
            let rules = client.rules.filter { grants.contains($0.text("binding")) }
            let widgets = bindings.filter { $0.text("kind") == "widget" && $0.items("projects").isEmpty }
            if !widgets.isEmpty {
                lines.append(L10n.text("Dashboard widgets and saved layouts to remove: \(widgets.count)"))
            }
            if bindings.contains(where: { $0["connection"]?.stringValue != nil }) {
                lines.append(L10n.text("This Area loses access through these connections. Account sign-ins are kept."))
            }
            if !bindings.isEmpty {
                lines.append(L10n.text("Saved settings to remove (\(bindings.count))"))
                for binding in bindings {
                    let entry = setting(binding, item: item, client: client)
                    let selected = Set(binding.strings("operations"))
                    let definitions = item["connectors"]?[binding.text("entry")]?.items("operations") ?? []
                    let actions = definitions.compactMap { operation -> String? in
                        guard selected.contains(operation.fieldID), !operation.text("name").isEmpty else { return nil }
                        return item.componentCopy.resolve(operation.fieldName)
                    }
                    let permissions = actions.count == selected.count
                        ? actions.formatted(.list(type: .and).locale(L10n.locale))
                        : L10n.text("All \(selected.count) configured actions")
                    let label = [entry, permissions].filter { !$0.isEmpty }.joined(separator: L10n.text(": "))
                    if !label.isEmpty { lines.append(label) }
                }
            }
            if bindings.contains(where: { binding in
                let entry = binding.text("entry")
                return binding.text("kind") == "connector" &&
                    (MailConsent(rawValue: entry) != nil || ComponentMailProfile(rawValue: entry) != nil)
            }) {
                lines.append(L10n.text("Any local mail drafts linked to these settings will be deleted."))
            }
            if item["manifest"]?.fieldID == "mastodon",
               bindings.contains(where: { $0.text("kind") == "view" && $0.text("entry") == "mastodon" }) {
                lines.append(L10n.text("Any local Mastodon drafts linked to these settings will be deleted."))
            }
            if !rules.isEmpty {
                let titles = rules.map { $0.text("name") }.filter { !$0.isEmpty }.sorted()
                lines.append(L10n.text("Automations to remove (\(rules.count))"))
                if !titles.isEmpty { lines.append(titles.formatted(.list(type: .and).locale(L10n.locale))) }
            }
        }
        lines.append(L10n.text("Settings, permissions and automations for this Area and its projects will be removed. Pending approvals will be cancelled. Actions already sent cannot be recalled."))
        lines.append(L10n.text("The workspace installation, accounts, saved datasets, original files and other Areas are kept."))
        if item.isRetiredInstallation {
            lines.append(L10n.text("Once removed, this component can’t be added back to this Area. It no longer accepts new permissions."))
        }
        return lines.joined(separator: "\n")
    }

    func perform(client: ComponentClient, area: Area?, host: ComponentUpdateHost?) async throws {
        guard self.host == host, let area, area.id == areaID, area.name == areaName,
              client.area == areaID, client.project == nil, client.membershipProjectionComplete,
              client.catalog?["bindings"]?.arrayValue != nil,
              !client.busy, UUID(uuidString: client.catalog?.text("workspaceID") ?? "") == workspaceID,
              client.epoch == epoch, client.revision == revision, client.isMember(item),
              CenterAreaStatus.current(item, in: client) == item,
              summary == Self.summary(item: item, area: area, hostName: hostName, client: client) else {
            throw ServerError.response(status: 409, message: "Reload before saving.")
        }
        try await client.setMembership(item, joined: false, at: revision)
        guard verifiedRemoval(in: client) else { throw ServerError.invalidResponse }
    }

    // A missing membership projection or a replaced installation is not
    // proof of removal. A lost reply can still have a complete readback.
    func verifiedRemoval(in client: ComponentClient) -> Bool {
        guard client.area == areaID, client.project == nil, client.membershipProjectionComplete,
              UUID(uuidString: client.catalog?.text("workspaceID") ?? "") == workspaceID,
              let next = client.revision, next > revision,
              let row = CenterAreaStatus.current(item, in: client), !client.isMember(row),
              client.catalog?["bindings"]?.arrayValue != nil else { return false }
        return !client.bindings.contains { $0.text("installation") == item.fieldID }
    }
}

/// All card actions, including the context menu and VoiceOver, open the
/// same confirmation. Only the destructive choice may send a leave request.
struct AreaComponentRemovalControl<Content: View>: View {
    let client: ComponentClient
    let area: Area
    let item: ComponentJSON
    let workspace: Workspace
    let onRemoved: () -> Void
    @ViewBuilder let content: (@escaping () -> Void, Bool) -> Content
    @Environment(\.areaComponentRemoved) private var removed
    @ViewState private var request: AreaComponentRemoval?
    @ViewState private var failure: String?
    @ViewState private var performing = false

    private var host: ComponentUpdateHost? { ComponentUpdateHost.current(workspace) }
    private var currentArea: Area? {
        workspace.state.areas.first { $0.id == area.id }
    }

    private var enabled: Bool {
        !performing && !client.busy && client.supportsMembership &&
            client.project == nil && client.area == area.id && host != nil
    }

    private func ask() {
        guard enabled, request == nil else { return }
        failure = nil
        guard currentArea?.name == area.name,
              let review = AreaComponentRemoval(client: client, area: area, item: item,
                                                host: host, hostName: workspace.componentHostName) else {
            failure = L10n.text("Reload before saving.")
            return
        }
        request = review
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            content(ask, enabled)
            if let failure {
                Text(verbatim: failure).desktopUIFont(.callout).foregroundStyle(DesktopWarning())
                    .fixedSize(horizontal: false, vertical: true)
                Button(L10n.text("Reload")) {
                    self.failure = nil
                    Task { await client.refresh(force: true) }
                }.buttonStyle(.desktopFlat)
            }
        }
        .preference(key: SettingsBusyKey.self, value: performing || request != nil)
        .onChange(of: host) { request = nil; failure = nil }
        .onChange(of: client.epoch) { request = nil }
        .alert(L10n.text("Remove from Area?"), isPresented: Binding(
            get: { request != nil }, set: { if !$0 { request = nil } }), presenting: request) { review in
            Button(AreaComponentRemoval.label, role: .destructive) { confirm(review) }
            Button(L10n.text("Cancel"), role: .cancel) {}.keyboardShortcut(.defaultAction)
        } message: { Text(verbatim: $0.summary) }
    }

    private func confirm(_ review: AreaComponentRemoval) {
        guard !performing, !client.busy else { return }
        performing = true
        Task {
            defer { performing = false }
            do {
                try await review.perform(client: client, area: currentArea, host: host)
            } catch {
                guard host == review.host else { return }
                guard !(error is CancellationError), review.verifiedRemoval(in: client) else {
                    failure = L10n.error(error.localizedDescription)
                    return
                }
            }
            guard host == review.host, currentArea?.id == review.areaID else { return }
            onRemoved()
            removed?(review.areaID, review.item.fieldID)
        }
    }
}
