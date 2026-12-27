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
        self.summary = Self.summary(item: item, area: area, hostName: hostName, client: client)
    }

    static func summary(item: ComponentJSON, area: Area, hostName: String?, client: ComponentClient?) -> String {
        var lines = [ccText("Remove “\(item.componentName)” from “\(area.name)”?",
                            "从「\(area.name)」移除「\(item.componentName)」？")]
        if let hostName { lines.append(ccText("Workspace host: \(hostName)", "工作区主机：\(hostName)")) }
        if let client {
            if client.installations.contains(where: { $0.componentName == item.componentName && $0.fieldID != item.fieldID }) {
                lines.append(item.sourceLabel)
                lines.append(item.fieldID)
            }
            let bindings = client.bindings.filter { $0.text("installation") == item.fieldID }
            let grants = Set(bindings.map(\.fieldID))
            let rules = client.rules.filter { grants.contains($0.text("binding")) }
            if !bindings.isEmpty {
                lines.append(ccText("Access to remove (\(bindings.count))", "将移除 \(bindings.count) 项访问权限"))
                for binding in bindings {
                    let entry = client.entryTitle(binding)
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
            if !rules.isEmpty {
                let titles = rules.map { $0.text("name") }.filter { !$0.isEmpty }.sorted()
                lines.append(ccText("Automations to remove (\(rules.count))", "将删除 \(rules.count) 条自动化"))
                if !titles.isEmpty { lines.append(titles.formatted(.list(type: .and).locale(L10n.locale))) }
            }
        }
        lines.append(ccText(
            "This Area and its projects lose access. Aides removes the component’s settings, permissions and related automations here, cancels pending approvals and clears any linked local mail drafts.",
            "此领域和下属项目将失去访问权限。此组件在这里的设置、权限、相关自动化和关联的本地邮件草稿将被清除，待审批请求将取消。"))
        lines.append(ccText(
            "The workspace installation, accounts, saved datasets, original files and other Areas are kept.",
            "工作区安装、账户、已保存的数据集、原文件和其他领域均保留。"))
        return lines.joined(separator: "\n")
    }

    func perform(client: ComponentClient, area: Area?, host: ComponentUpdateHost?) async throws {
        guard self.host == host, area?.id == areaID, area?.name == areaName,
              client.area == areaID, client.project == nil, client.supportsMembership,
              client.epoch == epoch, client.revision == revision, client.isMember(item),
              CenterAreaStatus.current(item, in: client) == item else {
            throw ServerError.response(status: 409, message: "Reload before saving.")
        }
        try await client.setMembership(item, joined: false, at: revision)
    }
}

struct AreaComponentRemovalButton: View {
    let client: ComponentClient
    let area: Area
    let item: ComponentJSON
    let workspace: Workspace?
    var onRemoved: (() -> Void)?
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

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button(role: .destructive) {
                failure = nil
                guard workspace == nil || host != nil, currentArea?.name == area.name,
                      let review = AreaComponentRemoval(client: client, area: area, item: item,
                                                        host: host, hostName: hostName) else {
                    failure = L10n.text("Reload before saving.")
                    return
                }
                request = review
            } label: {
                Text(verbatim: AreaComponentRemoval.label(area: area.name)).fixedSize(horizontal: false, vertical: true)
            }
            .buttonStyle(.desktopFlat)
            .disabled(performing || client.busy || !client.supportsMembership || client.project != nil)
            .accessibilityLabel(ccText("Remove \(item.componentName) from \(area.name)", "从「\(area.name)」移除「\(item.componentName)」"))
            .accessibilityIdentifier("context-remove-" + item.fieldID)
            if !client.supportsMembership {
                Text(L10n.text("Update the App Server to manage Area components."))
                    .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            }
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
                guard host == review.host else { return }
                onRemoved?()
                removed?(review.areaID, review.item.fieldID)
            } catch {
                guard host == review.host else { return }
                failure = L10n.error(error.localizedDescription)
            }
        }
    }
}
