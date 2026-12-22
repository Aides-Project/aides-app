import AidesCore
import SwiftUI

extension EnvironmentValues {
    @Entry var reviewOfficialComponent: Binding<OfficialInstallRequest?> = .constant(nil)
}

struct OfficialInstallSheet: View {
    let workspace: Workspace
    let target: OfficialInstallRequest
    let openArea: (UUID) -> Void
    @Environment(\.dismiss) private var dismiss
    @ViewState private var client: ComponentClient
    @ViewState private var review: OfficialReview?
    @ViewState private var busy = false
    @ViewState private var error: String?
    @ViewState private var installed: ComponentSetupTarget?
    @ViewState private var setup: ComponentSetupTarget?
    @Environment(\.componentSetupNavigation) private var setupNavigation
    @ViewState private var finished = false

    init(workspace: Workspace, target: OfficialInstallRequest, client: ComponentClient? = nil, openArea: @escaping (UUID) -> Void) {
        self.workspace = workspace
        self.target = target
        self.openArea = openArea
        _client = ViewState(initialValue: client ?? ComponentClient(workspace: workspace, area: nil))
    }

    var body: some View {
        Group {
            if let setup {
                ComponentSetupFlow(workspace: workspace, target: setup, close: { dismiss() }) { area, page in
                    dismiss()
                    if let setupNavigation { setupNavigation.open(area, page) }
                    else { openArea(area) }
                }
            } else {
                summary
            }
        }
        .frame(width: 610, height: 500)
        .buttonStyle(.desktopFlat)
        .interactiveDismissDisabled(client.busy)
        .task { await load() }
        .onDisappear { client.invalidate() }
    }

    private var summary: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                ComponentSymbol(review?.entry?.componentSymbol ?? ComponentSymbol.fallback, size: 24)
                PageHeading(review?.entry?.fieldName ?? target.id, description: L10n.text("Official catalog"))
                if let item = review?.entry {
                    Text(verbatim: item.text("version")).monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }.padding(.horizontal, 22).padding(.vertical, 16)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 13) {
                    if let error { Text(error).foregroundStyle(DesktopWarning()) }
                    if let review {
                        Label(finished ? L10n.text("Installed") : review.statusLabel,
                              systemImage: installed != nil ? "checkmark.circle" : "info.circle")
                            .desktopUIFont(.title3, weight: .semibold)
                        if review.index.flag("cached") {
                            Text(L10n.error(review.index.text("reason"))).foregroundStyle(DesktopWarning())
                            Text(L10n.text("Catalog issued at \(review.index.text("issuedAt"))")).desktopUIFont(.caption)
                        }
                        if let item = review.entry { details(item, in: review) }
                    }
                }
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 22).padding(.vertical, 16)
            }
            Divider()
            VStack(alignment: .leading, spacing: 12) {
                Label(L10n.text("Installation grants no access. Add a component to an Area before configuring it."),
                      systemImage: "lock")
                    .desktopUIFont(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    if busy { ProgressView().controlSize(.small) }
                    if installed == nil { Button(L10n.text("Reload")) { Task { await load() } }.disabled(busy) }
                    Spacer()
                    Button(installed == nil ? L10n.text("Cancel") : L10n.text("Set up later")) { dismiss() }
                        .keyboardShortcut(.cancelAction).disabled(client.busy)
                    if let installed {
                        Button(L10n.text("Set up in an Area")) { setup = installed }
                            .accessibilityIdentifier("official-configure")
                            .buttonStyle(.desktopFlatProminent)
                            .disabled(!installed.valid(in: workspace) || busy)
                    } else if let review, let request = review.request, !finished {
                        Button(review.actionLabel) {
                            Task { await confirm(request, revision: review.revision) }
                        }
                        .accessibilityIdentifier("official-confirm")
                        .buttonStyle(.desktopFlatProminent)
                        .disabled(busy)
                    }
                }
            }.padding(.horizontal, 22).padding(.vertical, 14)
        }
    }

    @ViewBuilder
    private func details(_ item: ComponentJSON, in review: OfficialReview) -> some View {
        Text(verbatim: item.text("description")).fixedSize(horizontal: false, vertical: true)
        let impact = ComponentImpact(item.items("capabilities"))
        if !impact.sensitive.isEmpty {
            Label(impact.sensitive.joined(separator: " · "), systemImage: "exclamationmark.shield")
                .foregroundStyle(DesktopWarning()).fixedSize(horizontal: false, vertical: true)
        }
        VStack(alignment: .leading, spacing: 8) {
            LabeledContent(L10n.text("Source")) {
                if let url = AidesSite.source(item.text("repository")) {
                    Link(item.text("repository"), destination: url).desktopLink()
                }
            }
            LabeledContent(L10n.text("App Server"), value: workspace.isLocalMode
                           ? L10n.text("This Mac") : workspace.address)
            LabeledContent(L10n.text("Workspace"), value: String(review.index.text("workspaceID").prefix(8)))
            LabeledContent(L10n.text("Requires Aides"), value: item.text("minAidesVersion"))
        }
        .desktopUIFont(.callout)
        if !finished, review.request?["installation"] != nil {
            Label(L10n.text("Updating pauses affected bindings until you review them."),
                  systemImage: "exclamationmark.triangle").foregroundStyle(DesktopWarning())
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
        Text(EntryKindLabels.summary(entries)).desktopUIFont(.callout)
        ForEach(Array(item.items("capabilities").enumerated()), id: \.offset) { _, op in
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: op.text("operation") + " · " + EntryKindLabels.effects(op))
                    .desktopUIFont(.body, weight: .medium)
                let scope = op.strings("resources") + ["connection", "destination", "program"].compactMap { op[$0]?.stringValue }
                if !scope.isEmpty { Text(verbatim: scope.joined(separator: " · ")).textSelection(.enabled) }
                Text(verbatim: op.text("adapter") + " · " + op.strings("availability").joined(separator: ", "))
                    .foregroundStyle(.secondary)
            }.desktopUIFont(.callout).fixedSize(horizontal: false, vertical: true)
        }
        DisclosureGroup(L10n.text("Technical details")) {
            VStack(alignment: .leading, spacing: 8) {
                SettingsDetail(L10n.text("Workspace"), value: review.index.text("workspaceID"))
                if let id = installed?.id.uuidString ?? review.request?["installation"]?.stringValue {
                    SettingsDetail(L10n.text("Installation"), value: id)
                }
                if let id = item["repositoryID"]?.intValue {
                    SettingsDetail(L10n.text("Repository ID"), value: String(id))
                }
                SettingsDetail("SHA-256", value: item.text("digest"))
                ForEach(Array(entries.enumerated()), id: \.offset) { _, entry in
                    Text(verbatim: entry.text("kind") + " · " + entry.fieldID)
                }
                if let url = AidesSite.marketplace(item.fieldID) { Link(L10n.text("Marketplace"), destination: url) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 8)
        }
    }

    private func load() async {
        guard !busy, let device = workspace.deviceID else { return }
        busy = true
        defer { busy = false }
        error = nil
        installed = nil
        finished = false
        review = nil
        await client.refresh(force: true)
        guard client.supportsMembership, let revision = client.revision else {
            error = client.message ?? L10n.text("Update the App Server to manage Area components.")
            return
        }
        do {
            let index = try await client.request("index")
            let validated = try OfficialReview(index: index, target: target, device: device, installations: client.installations, revision: revision)
            guard workspace.deviceID == device else { throw CancellationError() }
            guard index["workspaceID"] == client.catalog?["workspaceID"] else { throw ServerError.invalidResponse }
            review = validated
            if validated.status == "installed", let receipt = index["selections"]?[target.id] {
                installed = ComponentSetupTarget.resolve(receipt, in: client.installations,
                    device: device, reset: workspace.workspaceResetRevision)
            }
        } catch is CancellationError { return }
        catch { self.error = L10n.error(error.localizedDescription) }
    }

    private func confirm(_ request: ComponentClient.Payload, revision: Int) async {
        guard !busy, !finished, review?.request == request else { return }
        busy = true
        defer { busy = false }
        do {
            let device = workspace.deviceID
            let reset = workspace.workspaceResetRevision
            let receipt = try await client.change("install", request, at: revision)
            guard device == workspace.deviceID, reset == workspace.workspaceResetRevision else { throw CancellationError() }
            finished = true
            if let instance = ComponentSetupTarget.resolve(receipt, in: client.installations, device: device, reset: reset),
               let row = client.installations.first(where: instance.matches), row.isOfficial,
               row["repositoryID"] == review?.entry?["repositoryID"], row["manifest"]?.fieldID == target.id,
               row["digest"] == review?.entry?["digest"] {
                installed = instance
            } else {
                error = L10n.text("Reload to verify the installed component before setup.")
            }
        } catch is CancellationError { return }
        catch {
            // A changed target or an uncertain transport result requires another read.
            // Never replay the POST or leave a stale confirmation button enabled.
            self.error = L10n.error(error.localizedDescription)
            review = nil
        }
    }
}

extension OfficialReview {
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
