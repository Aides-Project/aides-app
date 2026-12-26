import AidesCore
import SwiftUI

extension EnvironmentValues {
    @Entry var reviewOfficialComponent: Binding<OfficialInstallRequest?> = .constant(nil)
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
                summary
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
        .task(id: artwork) {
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
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(spacing: 13) {
                        CenterArt(entry: artworkEntry, kind: "color", size: 32, fallback: review?.entry?.componentSymbol)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(verbatim: heading).desktopUIFont(.title3, weight: .semibold).accessibilityAddTraits(.isHeader)
                            Text(L10n.text("Official catalog")).desktopUIFont(.callout).foregroundStyle(ReviewSecondary())
                        }
                    }
                    if let error { Text(error).foregroundStyle(DesktopWarning()) }
                    if let review {
                        if review.request == nil || installed != nil {
                            Label(installed == nil ? review.statusLabel : L10n.text("Installed"),
                                  systemImage: installed == nil ? "info.circle" : "checkmark.circle")
                                .desktopUIFont(.headline)
                        }
                        if review.index.flag("cached") {
                            Text(L10n.error(review.index.text("reason"))).foregroundStyle(DesktopWarning())
                            Text(L10n.text("Catalog issued at \(review.index.text("issuedAt"))")).desktopUIFont(.caption)
                        }
                        if let item = review.entry { details(item, in: review) }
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
                    if !loading, !writing, installed == nil, ticket?.review.request == nil {
                        Button(L10n.text("Reload")) { reload = UUID() }
                    }
                    Button(installed == nil || onInstalled != nil ? L10n.text("Cancel") : L10n.text("Set up later")) {
                        dismiss()
                    }
                    .keyboardShortcut(.cancelAction)
                    .focused($cancelFocused)
                    .accessibilityIdentifier("official-cancel")
                    .disabled(writing || client.busy)
                    if let installed {
                        Button(onInstalled == nil ? L10n.text("Set up in an Area") : ccText("Manage", "管理")) {
                            if let onInstalled { onInstalled(installed.id.uuidString); dismiss() }
                            else { setup = installed }
                        }
                        .accessibilityIdentifier("official-configure")
                        .buttonStyle(.desktopFlatProminent)
                        .disabled(!current || !installed.valid(in: workspace) ||
                                  ticket?.verifies(installed, in: client.catalog) != true)
                    } else if let review, review.request != nil {
                        Button(review.actionLabel) {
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
        .accessibilityIdentifier("official-review")
    }

    private var heading: String {
        let name = review?.entry?.fieldName ?? target.id
        guard installed == nil, let review, review.request != nil else { return name }
        return ccText("\(review.actionLabel) \(name)?", "\(review.actionLabel)\(name)？")
    }

    @ViewBuilder private func fact(_ title: String, _ value: String) -> some View {
        ReviewField(title: title, value: value)
        Divider()
    }

    @ViewBuilder
    private func details(_ item: ComponentJSON, in review: OfficialReview) -> some View {
        let previous = client.installations.first { $0["id"] == review.request?["installation"] }
        let capabilities = item.items("capabilities")
        let effects = capabilities.flatMap { $0.strings("effects") }
        let version = item.text("version")
        let old = previous?["manifest"]?.text("version") ?? ""
        VStack(alignment: .leading, spacing: 10) {
            fact(ccText("Target host", "目标主机"), workspace.isLocalMode ? L10n.text("This Mac") : workspace.address)
            fact(L10n.text("Workspace"), String(review.index.text("workspaceID").prefix(8)))
            fact(L10n.text("Version"), old.isEmpty || old == version ? version : old + " → " + version)
            fact(L10n.text("Requires Aides"), item.text("minAidesVersion"))
            fact(L10n.text("Source"), item.text("repository"))
            if !effects.isEmpty {
                let operations = ["read", "create", "update", "delete", "execute", "outbound"].filter(effects.contains)
                fact(ccText("Possible actions", "可能的操作"), ComponentImpact.labels(operations).joined(separator: " · "))
            }
        }
        if !item.text("description").isEmpty { Text(verbatim: item.text("description")).desktopContentFont() }
        let impact = ComponentImpact(capabilities)
        if !impact.sensitive.isEmpty {
            Label(impact.sensitive.joined(separator: " · "), systemImage: "exclamationmark.shield")
                .foregroundStyle(DesktopWarning())
        }
        Label(ccText("Installation alone grants no access. Choose an Area and review permissions before enabling.", "仅安装不会授予访问权。请选择领域，核对权限后再启用。"), systemImage: "lock")
            .desktopUIFont(.callout).foregroundStyle(ReviewSecondary())
        if installed == nil, let previous {
            updateWarnings(previous, capabilities: capabilities)
        }
        ForEach(client.installations.filter {
            $0["manifest"]?.fieldID == target.id && (!$0.isOfficial || $0["repositoryID"] != item["repositoryID"])
        }, id: \.fieldID) { other in
            Label(L10n.text("Separate installation with the same ID · \(other.sourceLabel)"),
                  systemImage: "exclamationmark.triangle").foregroundStyle(DesktopWarning())
        }
        Divider()
        Text(L10n.text("Capabilities and permissions")).desktopUIFont(.headline)
        let entries = item.items("entries")
        if !entries.isEmpty { Text(EntryKindLabels.summary(entries)).desktopUIFont(.callout) }
        ForEach(Array(capabilities.enumerated()), id: \.offset) { _, op in
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: op.text("connector") + "." + op.text("operation") + " · " + EntryKindLabels.effects(op))
                    .desktopUIFont(.body, weight: .medium)
                let scope = op.strings("resources") + ["connection", "destination", "program"].compactMap { op[$0]?.stringValue }
                if !scope.isEmpty { Text(verbatim: scope.joined(separator: " · ")) }
                Text(verbatim: op.text("adapter") + " · " + op.strings("availability").joined(separator: ", "))
                    .foregroundStyle(ReviewSecondary())
            }.desktopUIFont(.callout)
        }
        technicalDetails(item, in: review)
    }

    @ViewBuilder private func updateWarnings(_ previous: ComponentJSON, capabilities: [ComponentJSON]) -> some View {
        Label(ccText("Changes beyond the version and translations can pause access until you review it.", "除版本号和翻译外，其他变更可能暂停访问，需复核后才能恢复。"),
              systemImage: "exclamationmark.triangle").foregroundStyle(DesktopWarning())
        Text(ccText("File access must be selected again for affected bindings.", "涉及文件访问的绑定需要重新选择文件。"))
        if let difference = OfficialCapabilityChanges(installed: previous, proposed: capabilities) {
            if !difference.changed.isEmpty {
                SettingsDetail(ccText("New or changed operations", "新增或变更的操作"), value: difference.changed.joined(separator: " · "))
            }
            if !difference.removed.isEmpty {
                SettingsDetail(ccText("Removed operations", "移除的操作"), value: difference.removed.joined(separator: " · "))
            }
        } else {
            Text(ccText("Previous declarations unavailable. Review all operations below.", "无法读取原有声明，请复核下列全部操作。"))
        }
    }

    private func technicalDetails(_ item: ComponentJSON, in review: OfficialReview) -> some View {
        DisclosureGroup(L10n.text("Technical details")) {
            VStack(alignment: .leading, spacing: 8) {
                SettingsDetail(L10n.text("Workspace"), value: review.index.text("workspaceID"))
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
                    Text(verbatim: entry.text("kind") + " · " + entry.fieldID)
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
            if !current || stamp["revision"]?.intValue != ticket.review.revision { dismiss() }
        } catch {
            guard !Task.isCancelled, self.ticket === ticket, !writing, installed == nil else { return }
            self.ticket = nil
            self.error = L10n.text("Reconnect in Settings → Server to manage components.")
        }
    }

    private func load() async {
        guard current, let host else { dismiss(); return }
        loading = true
        defer { loading = false }
        error = nil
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
        } catch OfficialInstallError.changed { dismiss() }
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
                installed = result
                setup = result
                onInstalled?(row.fieldID)
            } else if let onInstalled {
                onInstalled(row.fieldID)
                dismiss()
            } else {
                installed = ComponentSetupTarget(row, device: host.device, reset: host.reset, alternatives: client.installations)
            }
        } catch OfficialInstallError.changed {
            self.ticket = nil
            dismiss()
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
        case "incompatible": L10n.text("Update the App Server before installing this version.")
        case "offline": L10n.text("Offline catalog · Read only")
        case "unlisted": L10n.text("This component is not in the official catalog.")
        default: L10n.text("Update paused. Check the repository owner and release integrity.")
        }
    }
}

private enum EntryKindLabels {
    static func summary(_ entries: [ComponentJSON]) -> String {
        [("connector","Connector"),("skill","Skill"),("view","Page"),("widget","Widget")].compactMap { key, label in
            entries.contains(where: { $0.text("kind") == key }) ? L10n.lookup(label) : nil
        }.joined(separator: " · ")
    }

    static func effects(_ op: ComponentJSON) -> String {
        ComponentImpact.labels(op.strings("effects")).joined(separator: " · ")
    }
}
