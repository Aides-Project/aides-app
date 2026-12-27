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

    static var label: String { ccText("Remove from this Area", "从此领域移除") }

    static func label(area: String) -> String {
        ccText("Remove from \(area)…", "从「\(area)」移除…")
    }

    init?(client: ComponentClient, area: Area, item: ComponentJSON, host: ComponentUpdateHost?, hostName: String?) {
        guard client.project == nil, client.area == area.id, client.supportsMembership, !client.busy,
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
        case "view": ccText("Page: ", "页面：") + title
        case "skill": ccText("Skill: ", "技能：") + title
        case "widget": ccText("Widget: ", "小组件：") + title
        default: title
        }
        if binding["configuredEnabled"] == .bool(false) {
            return entry + ccText(" (already disabled)", "（已停用）")
        }
        if !client.canUseComponents(for: item) {
            return entry + ccText(" (inactive)", "（当前未生效）")
        }
        switch binding["enabled"]?.boolValue {
        case true: return entry
        case false: return entry + ccText(" (inactive)", "（当前未生效）")
        case nil: return entry + ccText(" (status unknown)", "（状态未核实）")
        }
    }

    static func summary(item: ComponentJSON, area: Area, hostName: String?, client: ComponentClient?) -> String {
        var lines = [ccText("Remove “\(item.componentName)” from “\(area.name)”?",
                            "从「\(area.name)」移除「\(item.componentName)」？")]
        if let hostName { lines.append(ccText("Workspace host: \(hostName)", "工作区主机：\(hostName)")) }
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
                lines.append(ccText("Dashboard widgets and saved layouts to remove: \(widgets.count)",
                                    "将移除 \(widgets.count) 项小组件及其仪表板布局。"))
            }
            if bindings.contains(where: { $0["connection"]?.stringValue != nil }) {
                lines.append(ccText("This Area loses access through these connections. Account sign-ins are kept.",
                                    "本领域将失去这些配置授予的连接访问权限，账户登录状态保留。"))
            }
            if !bindings.isEmpty {
                lines.append(ccText("Saved settings to remove (\(bindings.count))", "将移除 \(bindings.count) 项已保存的配置"))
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
                        : ccText("All \(selected.count) configured actions", "全部 \(selected.count) 项已配置操作")
                    let label = [entry, permissions].filter { !$0.isEmpty }.joined(separator: ccText(": ", "："))
                    if !label.isEmpty { lines.append(label) }
                }
            }
            if bindings.contains(where: { binding in
                let entry = binding.text("entry")
                return binding.text("kind") == "connector" &&
                    (MailConsent(rawValue: entry) != nil || ComponentMailProfile(rawValue: entry) != nil)
            }) {
                lines.append(ccText("Any local mail drafts linked to these settings will be deleted.",
                                    "与这些配置关联的本地邮件草稿将被删除。"))
            }
            if item["manifest"]?.fieldID == "mastodon",
               bindings.contains(where: { $0.text("kind") == "view" && $0.text("entry") == "mastodon" }) {
                lines.append(ccText("Any local Mastodon drafts linked to these settings will be deleted.",
                                    "与这些配置关联的本地 Mastodon 草稿将被删除。"))
            }
            if !rules.isEmpty {
                let titles = rules.map { $0.text("name") }.filter { !$0.isEmpty }.sorted()
                lines.append(ccText("Automations to remove (\(rules.count))", "将删除 \(rules.count) 条自动化"))
                if !titles.isEmpty { lines.append(titles.formatted(.list(type: .and).locale(L10n.locale))) }
            }
        }
        lines.append(ccText(
            "Settings, permissions and automations for this Area and its projects will be removed. Pending approvals will be cancelled. Actions already sent cannot be recalled.",
            "此组件在本领域和下属项目中的配置、权限与自动化将被移除，待审批请求将取消。已发出的操作无法撤回。"))
        lines.append(ccText(
            "The workspace installation, accounts, saved datasets, original files and other Areas are kept.",
            "工作区安装、账户、已保存的数据集、原文件和其他领域均保留。"))
        return lines.joined(separator: "\n")
    }

    func perform(client: ComponentClient, area: Area?, host: ComponentUpdateHost?) async throws {
        guard self.host == host, let area, area.id == areaID, area.name == areaName,
              client.area == areaID, client.project == nil, client.supportsMembership,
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
        guard client.area == areaID, client.project == nil, client.supportsMembership,
              UUID(uuidString: client.catalog?.text("workspaceID") ?? "") == workspaceID,
              let next = client.revision, next > revision,
              let row = CenterAreaStatus.current(item, in: client),
              let members = row["memberAreas"]?.arrayValue,
              client.catalog?["bindings"]?.arrayValue != nil,
              !client.bindings.contains(where: { $0.text("installation") == item.fieldID }) else { return false }
        return members.allSatisfy {
            guard let id = UUID(uuidString: $0.stringValue ?? "") else { return false }
            return id != areaID
        }
    }
}

/// All card actions, including the context menu and VoiceOver, open the
/// same confirmation. Only the destructive choice may send a leave request.
struct AreaComponentRemovalControl<Content: View>: View {
    let client: ComponentClient
    let area: Area
    let item: ComponentJSON
    let workspace: Workspace?
    let onRemoved: (() -> Void)?
    @ViewBuilder let content: (@escaping () -> Void, Bool) -> Content
    @Environment(\.areaComponentRemoved) private var removed
    @ViewState private var request: AreaComponentRemoval?
    @ViewState private var failure: String?
    @ViewState private var performing = false

    private var host: ComponentUpdateHost? { workspace.flatMap(ComponentUpdateHost.current) }
    private var hostName: String? { workspace?.componentHostName }
    private var currentArea: Area? {
        guard let workspace else { return area }
        return workspace.state.areas.first { $0.id == area.id }
    }

    private var enabled: Bool {
        !performing && request == nil && !client.busy && client.supportsMembership &&
            client.project == nil && client.area == area.id && (workspace == nil || host != nil)
    }

    private func ask() {
        guard enabled else { return }
        failure = nil
        guard currentArea?.name == area.name,
              let review = AreaComponentRemoval(client: client, area: area, item: item,
                                                host: host, hostName: hostName) else {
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
            onRemoved?()
            removed?(review.areaID, review.item.fieldID)
        }
    }
}

struct AreaComponentRemovalButton: View {
    let client: ComponentClient
    let area: Area
    let item: ComponentJSON
    let workspace: Workspace?
    var onRemoved: (() -> Void)?

    var body: some View {
        AreaComponentRemovalControl(client: client, area: area, item: item,
                                    workspace: workspace, onRemoved: onRemoved) { remove, enabled in
            Button(role: .destructive, action: remove) {
                Text(verbatim: AreaComponentRemoval.label(area: area.name)).fixedSize(horizontal: false, vertical: true)
            }
            .buttonStyle(.desktopFlat)
            .disabled(!enabled)
            .accessibilityLabel(ccText("Remove \(item.componentName) from \(area.name)", "从「\(area.name)」移除「\(item.componentName)」"))
            .accessibilityIdentifier("context-remove-" + item.fieldID)
        }
    }
}
