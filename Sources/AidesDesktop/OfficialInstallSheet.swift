import AidesCore
import SwiftUI

extension EnvironmentValues {
    @Entry var reviewOfficialComponent: Binding<OfficialInstallRequest?> = .constant(nil)
}

/// Localized display text never becomes the package identity, a declaration
/// or part of the installation request. The signed entry remains the fallback.
struct OfficialInstallCopy: Equatable {
    let name: String
    let summary: String

    init(entry: ComponentJSON, projection: ComponentJSON?, locale: String) {
        let candidates = projection?.items("entries").filter { $0.fieldID == entry.fieldID } ?? []
        guard projection?.text("locale") == locale, candidates.count == 1, let copy = candidates.first,
              entry.text("repository") == "Aides-Project/comp-" + entry.fieldID,
              CenterMedia.matches(copy, entry: entry) else {
            name = entry.fieldName
            summary = entry.text("description")
            return
        }
        let title = copy.text("name").trimmed
        let description = copy.text("summary").trimmed
        name = title.isEmpty ? entry.fieldName : title
        summary = description.isEmpty ? entry.text("description") : description
    }
}

private struct OfficialMediaKey: Equatable {
    let request: OfficialArtworkRequest?
    let locale: String
}

struct OfficialInstallSheet: View {
    let workspace: Workspace
    let target: OfficialInstallRequest
    let onInstalled: ((String) -> Void)?
    let openArea: (UUID) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.displayScale) private var displayScale
    @ViewState private var media = CenterMedia()
    @ViewState private var resolvedArtwork: OfficialArtworkRequest?
    @Environment(\.componentSetupNavigation) private var setupNavigation
    @ViewState private var client: ComponentClient
    @ViewState private var host: ComponentUpdateHost?
    @ViewState private var session: ServerClient?
    @ViewState private var ticket: OfficialInstallTicket?
    @ViewState private var reload = UUID()
    @ViewState private var loading = true
    @ViewState private var writing = false
    @ViewState private var selectionChanged = false
    @ViewState private var error: String?
    @ViewState private var installed: ComponentSetupTarget?
    @ViewState private var setup: ComponentSetupTarget?
    @FocusState private var cancelFocused: Bool

    init(workspace: Workspace, target: OfficialInstallRequest, client: ComponentClient? = nil,
         onInstalled: ((String) -> Void)? = nil, openArea: @escaping (UUID) -> Void) {
        self.workspace = workspace
        self.target = target
        self.onInstalled = onInstalled
        self.openArea = openArea
        _client = ViewState(initialValue: client ?? ComponentClient(workspace: workspace, area: nil))
        _host = ViewState(initialValue: ComponentUpdateHost.current(workspace))
        _session = ViewState(initialValue: try? workspace.authenticated())
    }

    private var review: OfficialReview? { ticket?.review }
    private var current: Bool {
        guard let host, host == ComponentUpdateHost.current(workspace) else { return false }
        if let session, let active = try? workspace.authenticated() {
            return session.belongsToSameLease(as: active)
        }
        return workspace.isPreview && session == nil
    }

    private var artworkEntry: ComponentJSON? {
        guard current else { return nil }
        if let installed {
            guard installed.official, installed.valid(in: workspace) else { return nil }
            return media.entry(forInstallation: installed.id.uuidString, generation: installed.generation.uuidString)
        }
        return review?.artworkEntry(in: client.catalog)
    }

    var body: some View {
        let artwork = OfficialArtworkRequest(ticket: ticket, installed: installed, client: client, host: current ? host : nil)
        let refresh = ComponentRefreshKey(workspace: workspace, client: client, blocked: loading || writing)
        // Keep the client and its media session alive through the handoff to setup.
        VStack(spacing: 0) {
            if let setup {
                ComponentSetupFlow(workspace: workspace, target: setup, close: { dismiss() }) { area, page in
                    dismiss()
                    if let setupNavigation { setupNavigation.open(area, page) }
                    else { openArea(area) }
                }
            } else {
                // Setup replaces this content in the same sheet and owns its
                // own draft guard. Never leave a second dismiss handler behind.
                summary
                    .modalBackdropDismiss(lease: WorkspaceRouteLease(workspace),
                                          disabled: writing || client.busy)
                    .defaultFocus($cancelFocused, true)
                    .task(id: reload) { await load() }
                    .task(id: writing) { if writing, let ticket { await confirm(ticket) } }
            }
        }
        // Keep the inherited scope mounted even when its contents are revoked.
        // Switching ComponentSettings to a new local scope would discard edits.
        .environment(artwork != nil || setup != nil ? media : nil)
        .task(id: refresh) {
            guard !refresh.blocked, !Task.isCancelled else { return }
            await checkRevision()
        }
        .environment(\.componentArtworkPending, loading || writing || (artwork != nil && artwork != resolvedArtwork))
        .task(id: OfficialMediaKey(request: artwork, locale: ccText("en", "zh"))) {
            guard !Task.isCancelled else { return }
            guard let artwork else {
                // load() owns the new binding until the verified ticket is published.
                if !loading { media.reset() }
                resolvedArtwork = nil
                return
            }
            await artwork.load(client: client, media: media, scale: displayScale > 1 ? 2 : 1) {
                current ? host : nil
            }
            if !Task.isCancelled { resolvedArtwork = artwork }
        }
        .reviewSheetSize(width: 680, height: 640)
        .buttonStyle(.desktopFlat)
        .interactiveDismissDisabled(writing || client.busy)
        .onChange(of: ComponentUpdateHost.current(workspace)) { if !current { dismiss() } }
        .onChange(of: target) { dismiss() }
        .onDisappear {
            ticket = nil
            host = nil
            session = nil
            media.reset()
            client.invalidate()
        }
    }

    private var summary: some View {
        let entry = artworkEntry
        let copy = review?.entry.map {
            OfficialInstallCopy(entry: $0, projection: entry != nil && !verificationLost ? media.index : nil,
                                locale: ccText("en", "zh"))
        }
        return VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(spacing: 13) {
                        CenterArt(entry: entry, kind: "color", size: 32, fallback: review?.entry?.componentSymbol)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 4) {
                            ViewThatFits(in: .horizontal) {
                                HStack(alignment: .firstTextBaseline, spacing: 10) {
                                    headingText(copy)
                                    versionText
                                }.fixedSize(horizontal: true, vertical: false)
                                VStack(alignment: .leading, spacing: 3) {
                                    headingText(copy)
                                    versionText
                                }
                            }
                            Text(L10n.text("Official catalog")).desktopUIFont(.callout).foregroundStyle(ReviewSecondary())
                        }
                    }
                    if let error { Text(error).foregroundStyle(DesktopWarning()) }
                    if let review {
                        if verificationLost {
                            Label(L10n.text("Reload to verify the installed component before setup."),
                                  systemImage: "exclamationmark.triangle").foregroundStyle(DesktopWarning())
                        } else if review.request == nil || installed != nil {
                            Label(installed == nil ? review.statusLabel : L10n.text("Installed"),
                                  systemImage: installed == nil ? "info.circle" : "checkmark.circle")
                                .desktopUIFont(.headline)
                        }
                        if review.index.flag("cached") {
                            Text(L10n.error(review.index.text("reason"))).foregroundStyle(DesktopWarning())
                            Text(L10n.text("Catalog issued at \(review.index.text("issuedAt"))")).desktopUIFont(.caption)
                        }
                        if let item = review.entry, let copy { details(item, in: review, copy: copy) }
                    }
                }
                .desktopUIFont(.body)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 22).padding(.vertical, 20)
            }
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                if loading || writing {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text(writing ? L10n.text("Waiting for the workspace host to verify the installation…")
                                     : L10n.text("Checking the official catalog…"))
                            .desktopUIFont(.callout).fixedSize(horizontal: false, vertical: true)
                    }.accessibilityElement(children: .combine)
                }
                SettingsActions(alignment: .trailing) {
                    Button(dismissLabel) {
                        dismiss()
                    }
                    .keyboardShortcut(.cancelAction)
                    .focused($cancelFocused)
                    .accessibilityIdentifier("official-cancel")
                    .disabled(writing || client.busy)
                    if !loading, !writing, !selectionChanged, verificationLost || (installed == nil && review?.request == nil) {
                        Button(L10n.text("Reload")) { reload = UUID() }
                            .buttonStyle(.desktopFlatProminent)
                            .disabled(!current || client.busy)
                    } else if let installed {
                        Button(nextStep.title) {
                            guard current, installed.valid(in: workspace),
                                  ticket?.verifies(installed, in: client.catalog) == true else { return }
                            if nextStep == .manage, let onInstalled { onInstalled(installed.id.uuidString); dismiss() }
                            else { setup = installed }
                        }
                        .accessibilityIdentifier("official-configure")
                        .buttonStyle(.desktopFlatProminent)
                        .disabled(!current || verificationLost || client.busy)
                    } else if let review, review.request != nil {
                        Button(review.confirmLabel) {
                            guard !loading, !writing, current, ticket?.review.request != nil else { return }
                            writing = true
                        }
                            .accessibilityIdentifier("official-confirm")
                            .buttonStyle(.desktopFlatProminent)
                            .disabled(loading || writing || !current)
                    }
                }
            }.padding(.horizontal, 22).padding(.vertical, 15)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("official-review")
    }

    private func headingText(_ copy: OfficialInstallCopy?) -> some View {
        let name = copy?.name ?? target.id
        let heading: String
        if installed == nil, let review, review.request != nil {
            heading = ccText("\(review.actionLabel) \(name)?", "\(review.actionLabel)\(name)？")
        } else {
            heading = name
        }
        return Text(verbatim: heading).desktopUIFont(.title3, weight: .semibold).accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder private var versionText: some View {
        if let review, let version = review.versionSummary(installations: client.installations) {
            Text(verbatim: version).desktopUIFont(.callout).foregroundStyle(ReviewSecondary())
                .accessibilityLabel(L10n.text("Version")).accessibilityValue(version)
        }
    }

    private var verificationLost: Bool {
        guard let installed else { return review?.status == "installed" }
        return !installed.valid(in: workspace) || ticket?.verifies(installed, in: client.catalog) != true
    }

    private var nextStep: OfficialSetupStep {
        OfficialSetupStep(newInstallation: review?.status == "installable" && ticket?.verifiedReceipt != nil,
                          canManage: onInstalled != nil)
    }

    private var dismissLabel: String {
        if selectionChanged || verificationLost { return L10n.text("Done") }
        return installed == nil ? L10n.text("Cancel") : nextStep.dismissTitle
    }

    @ViewBuilder
    private func details(_ item: ComponentJSON, in review: OfficialReview, copy: OfficialInstallCopy) -> some View {
        let previous = client.installations.first { $0["id"] == review.request?["installation"] }
        let capabilities = item.items("capabilities")
        let changes = previous.flatMap { OfficialCapabilityChanges(installed: $0, proposed: capabilities) }
        let separate = client.installations.filter {
            $0["manifest"]?.fieldID == target.id && (!$0.isOfficial || $0["repositoryID"] != item["repositoryID"])
        }

        if !copy.summary.isEmpty {
            Text(verbatim: copy.summary).desktopContentFont()
        }
        VStack(alignment: .leading, spacing: 8) {
            ReviewField(title: workspace.isLocalMode ? L10n.text("Local workspace") : ccText("Remote workspace", "远程工作区"),
                        value: workspace.componentHostName)
                .accessibilityIdentifier("official-target")
            if review.status == "incompatible", !item.text("minAidesVersion").isEmpty {
                ReviewField(title: L10n.text("Requires Aides"), value: item.text("minAidesVersion"))
            }
        }
        if installed == nil, review.request != nil {
            Label(review.accessNotice, systemImage: "lock")
                .desktopUIFont(.callout).foregroundStyle(ReviewSecondary())
            if let previous { updateWarnings(previous, changes: changes) }
        }
        if !separate.isEmpty {
            Label(ccText("A separate copy shares this component ID. This action won't change that copy.",
                         "工作区另有同标识的组件。本次操作不会改动其他副本。"),
                  systemImage: "exclamationmark.triangle").foregroundStyle(DesktopWarning())
        }
        if installed == nil, !capabilities.isEmpty { impactSummary(ComponentImpact(capabilities)) }
        Divider()
        if !capabilities.isEmpty || previous != nil {
            permissionDetails(capabilities, changes: changes)
        }
        technicalDetails(item, in: review, separate: separate, copy: copy)
    }

    private func impactSummary(_ impact: ComponentImpact) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if !impact.sensitive.isEmpty {
                    Image(systemName: "exclamationmark.shield").foregroundStyle(DesktopWarning())
                        .accessibilityHidden(true)
                }
                Text(ccText("Possible actions after enabling", "启用后可能执行的操作"))
                    .desktopUIFont(.headline).accessibilityAddTraits(.isHeader)
            }
            if !impact.resourceNames.isEmpty {
                ReviewField(title: ccText("Resources", "涉及资源"),
                            value: impact.resourceNames.joined(separator: ccText(", ", "、")))
            }
            if !impact.dataActions.isEmpty {
                ReviewField(title: ccText("Data access", "数据访问"),
                            value: impact.dataActions.joined(separator: ccText(", ", "、")))
            }
            if !impact.outboundTargets.isEmpty {
                ReviewField(title: impact.effects.contains("outbound") ? ccText("Send data to", "外发目标")
                            : ccText("Network destinations", "网络目标"),
                            value: impact.outboundTargets.joined(separator: "\n"))
            }
            if !impact.executionTargets.isEmpty {
                ReviewField(title: ccText("Run programs", "执行程序"),
                            value: impact.executionTargets.joined(separator: "\n"))
            }
        }
        .accessibilityIdentifier("official-impact")
    }

    @ViewBuilder private func updateWarnings(_ previous: ComponentJSON, changes: OfficialCapabilityChanges?) -> some View {
        let ids = Set(previous.strings("memberAreas") + previous.strings("areas"))
        let names = workspace.state.areas.filter { ids.contains($0.id.uuidString) }.map(\.name)
        let affected = names + (names.count < ids.count ? [ccText("Unknown Area", "未知领域")] : [])
        VStack(alignment: .leading, spacing: 8) {
            if !affected.isEmpty {
                ReviewField(title: ccText("Affected Areas", "影响的领域"),
                            value: affected.joined(separator: ccText(", ", "、")))
            }
            Label(ccText("Changes beyond the version and translations can pause access until you review it.",
                         "除版本号和翻译外，其他变更可能暂停访问，需复核后才能恢复。"),
                  systemImage: "exclamationmark.triangle").foregroundStyle(DesktopWarning())
            Text(ccText("Choose files again for any affected file access.", "涉及文件访问时，需要重新选择受影响的文件。"))
            if let changes {
                if !changes.expandedAccess.isEmpty {
                    ReviewField(title: ccText("Added access requests", "新增权限请求"),
                                value: changes.expandedLabels.joined(separator: ccText(", ", "、")))
                } else if !changes.changed.isEmpty {
                    ReviewField(title: ccText("New or changed", "新增或变更"), value: actionCount(changes.changed.count))
                }
                if !changes.removed.isEmpty {
                    ReviewField(title: ccText("Removed", "移除"), value: actionCount(changes.removed.count))
                }
            } else {
                Text(ccText("Previous permissions are unavailable. Check the full permission list.",
                            "无法读取原有权限，请核对完整权限列表。"))
            }
        }
    }

    private func actionCount(_ count: Int) -> String {
        ccText(count == 1 ? "1 operation" : "\(count) operations", "\(count) 项操作")
    }

    private func permissionDetails(_ capabilities: [ComponentJSON], changes: OfficialCapabilityChanges?) -> some View {
        DisclosureGroup(L10n.text("Capabilities and permissions")) {
            VStack(alignment: .leading, spacing: 10) {
                if let changes, !changes.changed.isEmpty {
                    SettingsDetail(ccText("New or changed operations", "新增或变更的操作"),
                                   value: changes.changed.joined(separator: "\n"))
                }
                if let changes, !changes.removed.isEmpty {
                    SettingsDetail(ccText("Removed operations", "移除的操作"),
                                   value: changes.removed.joined(separator: "\n"))
                }
                if capabilities.isEmpty {
                    Text(ccText("No connector operations declared.", "未声明连接器操作。"))
                }
                ForEach(Array(capabilities.enumerated()), id: \.offset) { offset, op in
                    if offset > 0 { Divider() }
                    operationDetails(op)
                }
            }
            .padding(.top, 8)
        }
        .accessibilityIdentifier("official-permissions")
    }

    private func operationDetails(_ op: ComponentJSON) -> some View {
        let separator = ccText(", ", "、")
        return VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: op.text("connector") + "." + op.text("operation"))
                .desktopUIFont(.body, weight: .medium)
            ReviewField(title: ccText("Actions", "操作"),
                        value: ComponentImpact.labels(op.strings("effects")).joined(separator: separator))
            if !op.strings("resources").isEmpty {
                ReviewField(title: ccText("Resources", "资源"), value: op.strings("resources").joined(separator: separator))
            }
            if let connection = op["connection"]?.stringValue {
                ReviewField(title: ccText("Connection", "连接"), value: connection)
            }
            if let destination = op["destination"]?.stringValue {
                ReviewField(title: ccText("Destination", "目标地址"), value: destination)
            }
            if let program = op["program"]?.stringValue {
                ReviewField(title: ccText("Program", "程序"), value: program)
            }
            ReviewField(title: ccText("Adapter", "适配器"), value: op.text("adapter"))
            ReviewField(title: ccText("Available to", "可调用方"),
                        value: op.strings("availability").joined(separator: separator))
        }.desktopUIFont(.callout)
    }

    private func technicalDetails(_ item: ComponentJSON, in review: OfficialReview, separate: [ComponentJSON],
                                  copy: OfficialInstallCopy) -> some View {
        DisclosureGroup(L10n.text("Technical details")) {
            VStack(alignment: .leading, spacing: 8) {
                if copy.name != item.fieldName {
                    SettingsDetail(ccText("Signed name", "签名目录名称"), value: item.fieldName)
                }
                if !item.text("description").isEmpty, copy.summary != item.text("description") {
                    SettingsDetail(ccText("Signed description", "签名目录说明"), value: item.text("description"))
                }
                SettingsDetail(ccText("Host address", "主机地址"), value: workspace.address)
                SettingsDetail(ccText("Workspace ID", "工作区标识"), value: review.index.text("workspaceID"))
                if review.status != "incompatible", !item.text("minAidesVersion").isEmpty {
                    SettingsDetail(L10n.text("Requires Aides"), value: item.text("minAidesVersion"))
                }
                if let id = installed?.id.uuidString ?? review.request?["installation"]?.stringValue {
                    SettingsDetail(L10n.text("Installation"), value: id)
                }
                if let generation = installed?.generation.uuidString ?? review.request?["generation"]?.stringValue {
                    SettingsDetail(ccText("Generation", "安装代次"), value: generation)
                }
                if let id = item["repositoryID"]?.intValue {
                    SettingsDetail(L10n.text("Repository ID"), value: String(id))
                }
                if let revision = review.index["catalogRevision"]?.intValue {
                    SettingsDetail(ccText("Catalog revision", "目录修订号"), value: String(revision))
                }
                SettingsDetail("SHA-256", value: item.text("digest"))
                if !item.text("commit").isEmpty { SettingsDetail(ccText("Commit", "发布提交"), value: item.text("commit")) }
                ForEach(Array(item.items("entries").enumerated()), id: \.offset) { _, entry in
                    SettingsDetail(EntryKindLabels.title(entry.text("kind")), value: entry.fieldID)
                }
                ForEach(separate, id: \.fieldID) { other in
                    SettingsDetail(ccText("Separate installation", "其他安装实例"), value: other.fieldID)
                    SettingsDetail(L10n.text("Source"), value: other.text("source") == "github"
                                   ? other.text("repository") : L10n.text("Local"))
                }
                if let url = AidesSite.source(item.text("repository")) {
                    Link(item.text("repository"), destination: url).desktopLink()
                }
                if let url = AidesSite.marketplace(item.fieldID) {
                    Link(L10n.text("Marketplace"), destination: url).desktopLink()
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 8)
        }
        .accessibilityIdentifier("official-technical")
    }

    private func checkRevision() async {
        guard let ticket, !loading, !writing, !client.busy else { return }
        if let installed {
            await OfficialArtworkRequest.revalidate(ticket: ticket, installed: installed, client: client, media: media) {
                current && self.ticket === ticket && self.installed == installed
            }
            return
        }
        do {
            try await Task.sleep(for: .milliseconds(200))
            let stamp = try await client.request("revision")
            guard !Task.isCancelled, self.ticket === ticket, !writing, installed == nil else { return }
            if !current || stamp["revision"]?.intValue != ticket.review.revision { invalidateSelection() }
        } catch {
            guard !Task.isCancelled, self.ticket === ticket, !writing, installed == nil else { return }
            self.ticket = nil
            self.error = L10n.text("Reconnect in Settings → Server to manage components.")
        }
    }

    /// A pinned choice cannot be refreshed in place. Returning to the catalog
    /// lets the user see and select the new version or installation explicitly.
    private func invalidateSelection() {
        ticket = nil
        guard current else { dismiss(); return }
        selectionChanged = target.pin != nil
        error = selectionChanged
            ? ccText("The catalog or installation changed. Close this review and select the component again.",
                     "目录或安装记录已变化。请关闭此页，重新选择组件。")
            : ccText("The installation details changed. Reload to check the current status.",
                     "安装资料已变化。请重新载入以核对当前状态。")
    }

    private func load() async {
        guard current, let host else { dismiss(); return }
        loading = true
        defer { loading = false }
        error = nil
        selectionChanged = false
        installed = nil
        ticket = nil
        media.reset()
        resolvedArtwork = nil
        async let prepared: Void = media.prepare(locale: ccText("en", "zh"))
        await client.refresh(force: true)
        guard !Task.isCancelled else { return }
        guard current else { dismiss(); return }
        guard client.supportsMembership, let revision = client.revision else {
            error = client.message ?? L10n.text("Update the App Server to manage Area components.")
            return
        }
        do {
            let index = try await client.request("index")
            guard current, index["workspaceID"] == client.catalog?["workspaceID"],
                  index["revision"]?.intValue == revision, index.text("deviceID") == host.device.uuidString,
                  host.workspace == nil || UUID(uuidString: index.text("workspaceID")) == host.workspace
            else { throw OfficialInstallError.changed }
            let validated = try OfficialReview(index: index, target: target, device: host.device,
                                               installations: client.installations, revision: revision)
            let ticket = OfficialInstallTicket(validated)
            var installed: ComponentSetupTarget?
            if validated.status == "installed", let receipt = index["selections"]?[target.id],
               let row = validated.verifiedInstallation(receipt, catalog: client.catalog) {
                installed = ComponentSetupTarget(row, device: host.device, reset: host.reset, alternatives: client.installations)
            }
            let epoch = client.epoch
            await prepared
            guard !Task.isCancelled else { return }
            if let request = OfficialArtworkRequest(ticket: ticket, installed: installed, client: client,
                                                    host: current ? host : nil) {
                await request.prepareReview(client: client, media: media, entry: validated.entry,
                                            scale: displayScale > 1 ? 2 : 1) { current ? host : nil }
            }
            guard !Task.isCancelled else { return }
            guard current, client.epoch == epoch, client.revision == revision else { dismiss(); return }
            self.installed = installed
            self.ticket = ticket
        } catch OfficialInstallError.changed { invalidateSelection() }
        catch {
            guard !Task.isCancelled else { return }
            self.error = L10n.error(error.localizedDescription)
        }
    }

    private func confirm(_ ticket: OfficialInstallTicket) async {
        defer { writing = false }
        guard current, let host, self.ticket === ticket, installed == nil else { dismiss(); return }
        do {
            let row = try await ticket.submit(using: client) { current && self.ticket === ticket }
            guard current, self.ticket === ticket, !Task.isCancelled else { return }
            if ticket.review.status == "installable" {
                guard let receipt = ticket.verifiedReceipt,
                      let result = ComponentSetupTarget.resolve(receipt, in: client.installations,
                                                                device: host.device, reset: host.reset)
                else { throw OfficialInstallError.unverified }
                // Stay on the verified result until the user chooses an Area
                // or defers setup. Installing never grants an Area access.
                installed = result
                onInstalled?(row.fieldID)
            } else if let onInstalled {
                onInstalled(row.fieldID)
                dismiss()
            } else {
                installed = ComponentSetupTarget(row, device: host.device, reset: host.reset, alternatives: client.installations)
            }
        } catch OfficialInstallError.changed {
            invalidateSelection()
        } catch {
            guard !Task.isCancelled else { return }
            self.ticket = nil
            guard current else { dismiss(); return }
            let verify = L10n.text("Reload to verify the installed component before setup.")
            self.error = error is OfficialInstallError || error is CancellationError ? verify :
                L10n.error(error.localizedDescription) + " " + verify
        }
    }
}

enum OfficialSetupStep {
    case enable, manage

    init(newInstallation: Bool, canManage: Bool) {
        self = newInstallation || !canManage ? .enable : .manage
    }

    var title: String {
        self == .enable ? ccText("Enable in an Area", "在领域中启用") : ccText("Manage", "管理")
    }

    var dismissTitle: String {
        self == .enable ? ccText("Set up later", "稍后设置") : L10n.text("Done")
    }
}

extension OfficialInstallTicket {
    /// A review may open on an existing installation without ever submitting.
    /// Keep the original generation pinned across unrelated catalog changes.
    func verifies(_ target: ComponentSetupTarget?, in catalog: ComponentJSON?) -> Bool {
        guard let target, target.official, let entry = review.entry else { return false }
        let selection = review.status == "installed" ? review.index["selections"]?[entry.fieldID] : nil
        guard let receipt = verifiedReceipt ?? selection,
              let row = review.verifiedInstallation(receipt, catalog: catalog) else { return false }
        return target.matches(row)
    }
}

/// The parent center is paused during review and may never have loaded on a
/// deep link. Use the verified review index until a write changes the selection.
enum OfficialArtworkRequest: Equatable {
    case reviewed(ComponentJSON, ComponentUpdateHost, UUID)
    case installed(ComponentArtworkRequest, ComponentSetupTarget)

    @MainActor init?(ticket: OfficialInstallTicket?, installed: ComponentSetupTarget?,
                     client: ComponentClient, host: ComponentUpdateHost?) {
        guard let ticket, let host else { return nil }
        let review = ticket.review
        guard review.index.text("deviceID") == host.device.uuidString,
              host.workspace == nil || UUID(uuidString: review.index.text("workspaceID")) == host.workspace else { return nil }
        if let installed {
            guard installed.device == host.device, installed.reset == host.reset,
                  ticket.verifies(installed, in: client.catalog) else { return nil }
            if ticket.verifiedReceipt != nil || client.revision != review.revision {
                guard let request = ComponentArtworkRequest(client: client, host: host) else { return nil }
                self = .installed(request, installed)
                return
            }
        }
        guard ticket.verifiedReceipt == nil, review.artworkEntry(in: client.catalog) != nil else { return nil }
        self = .reviewed(review.index, host, client.epoch)
    }

    /// The parent client is separate from the Area editor. Refresh only its
    /// read lease, leaving the editor, original target and one-shot ticket intact.
    @MainActor static func revalidate(ticket: OfficialInstallTicket, installed: ComponentSetupTarget,
                                      client: ComponentClient, media: CenterMedia, current: () -> Bool) async {
        guard !Task.isCancelled, !client.busy else { return }
        guard current() else { media.reset(); return }
        await client.refresh()
        guard !Task.isCancelled else { return }
        if !current() || !ticket.verifies(installed, in: client.catalog) { media.reset() }
    }

    // Publish the verified heading and its authorized local pixels together.
    // No center request, installation or setup action depends on a network image.
    @MainActor func prepareReview(client: ComponentClient, media: CenterMedia, entry: ComponentJSON?,
                                  scale: Int, current: @MainActor () -> ComponentUpdateHost?) async {
        guard case let .reviewed(index, host, epoch) = self else { return }
        let locale = ccText("en", "zh")
        guard !Task.isCancelled, client.epoch == epoch, current() == host else { return }
        await media.bind(client: client, catalog: index, locale: locale, scale: scale, preloadDiscovery: false)
        guard !Task.isCancelled, client.epoch == epoch, current() == host,
              media.isBound(to: client, catalog: index, locale: locale) else { return }
        for file in media.references(for: entry, kind: "color", scale: scale) {
            guard !Task.isCancelled, client.epoch == epoch, current() == host else { return }
            if await media.pipeline.load(file, from: media, localOnly: true) != nil { break }
        }
    }

    @MainActor func load(client: ComponentClient, media: CenterMedia, scale: Int,
                         current: @MainActor () -> ComponentUpdateHost?) async {
        switch self {
        case let .installed(request, _):
            await request.load(client: client, media: media, scale: scale, current: current)
        case let .reviewed(index, host, epoch):
            let locale = ccText("en", "zh")
            guard !Task.isCancelled, client.epoch == epoch, current() == host else { return }
            if !media.isBound(to: client, catalog: index, locale: locale) {
                await media.prepare(locale: locale, scale: scale)
                await prepareReview(client: client, media: media, entry: nil, scale: scale, current: current)
            }
            guard !Task.isCancelled, client.epoch == epoch, current() == host,
                  media.isBound(to: client, catalog: index, locale: locale) else { return }
            await media.refresh()
        }
    }
}

extension OfficialReview {
    /// Presentation only. Keep the ticket, the install payload and confirmation
    /// process independent from artwork availability and media timing.
    func artworkEntry(in catalog: ComponentJSON?) -> ComponentJSON? {
        guard let catalog, let entry, catalog["workspaceID"] == index["workspaceID"],
              catalog["revision"]?.intValue == revision else { return nil }
        if status == "installed" {
            guard let receipt = index["selections"]?[entry.fieldID],
                  verifiedInstallation(receipt, catalog: catalog) != nil else { return nil }
        } else {
            guard status == "installable" || status == "available", request?["catalogEntry"] == entry else { return nil }
            if status == "available" {
                let rows = catalog.items("installations").filter { $0["id"] == request?["installation"] }
                guard rows.count == 1, let row = rows.first, row.isOfficial, !row.flag("invalid"),
                      row["generation"] == request?["generation"],
                      row["repositoryID"] == entry["repositoryID"] else { return nil }
            }
        }
        return entry
    }

    func versionSummary(installations: [ComponentJSON]) -> String? {
        guard let version = entry?["version"]?.stringValue, !version.isEmpty else { return nil }
        guard let id = request?["installation"],
              let old = installations.first(where: { $0["id"] == id })?["manifest"]?["version"]?.stringValue,
              !old.isEmpty, old != version else { return version }
        return old + " → " + version
    }

    var confirmLabel: String {
        status == "installable" ? ccText("Download and install", "下载并安装") : actionLabel
    }

    var accessNotice: String {
        if status == "installable" {
            return ccText("Installing grants no access. Review permissions when enabling in an Area.",
                          "安装不会授予访问权限。请在领域中启用时核对权限。")
        }
        return ccText("No new access is granted. Review any new permissions in the affected Areas.",
                      "本次操作不授予新权限。请在受影响的领域中核对新增权限。")
    }

    var actionLabel: String {
        switch status {
        case "repair": L10n.text("Repair")
        case "available": L10n.text("Update")
        default: L10n.text("Install")
        }
    }

    var statusLabel: String {
        switch status {
        case "installable": L10n.text("Ready to install")
        case "installed": L10n.text("Installed")
        case "repair": L10n.text("Repair this installation")
        case "available": L10n.text("Update available")
        case "withdrawn": L10n.text("No longer listed. Your existing data is unchanged.")
        case "incompatible": ccText("This version requires a newer Aides client or workspace host.", "此版本需要更新 Aides 客户端或工作区主机。")
        case "offline": ccText("Offline. This catalog is read-only.", "当前离线，缓存目录仅供查看。")
        case "unlisted": L10n.text("This component is not in the official catalog.")
        default: ccText("Installation blocked. Check the source and version, then reload.", "安装已阻止。请核对来源和版本后重新载入。")
        }
    }
}

private enum EntryKindLabels {
    static func title(_ kind: String) -> String {
        let labels = ["connector": "Connector", "skill": "Skill", "view": "Page", "widget": "Widget"]
        return L10n.lookup(labels[kind] ?? kind)
    }
}
