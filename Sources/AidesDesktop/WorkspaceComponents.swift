import AidesCore
import SwiftUI

/// Keep the selected workspace alive behind this sheet. A catalog response is
/// only useful on the device and workspace that requested it.
struct WorkspaceComponents: View {
    let workspace: Workspace
    @Binding var review: OfficialInstallRequest?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.componentSetupNavigation) private var navigation
    @ViewState private var installed = false
    @ViewState private var client: ComponentClient
    @ViewState private var query = ""
    @ViewState private var catalog: ComponentJSON?
    @ViewState private var failure: String?
    @ViewState private var reload = UUID()
    @FocusState private var searching: Bool

    init(workspace: Workspace, review: Binding<OfficialInstallRequest?>, client: ComponentClient? = nil) {
        self.workspace = workspace
        _review = review
        _client = ViewState(initialValue: client ?? ComponentClient(workspace: workspace, area: nil))
    }

    private var connected: Bool {
        workspace.isConnected && !workspace.isConnectionBusy && workspace.connectionError == nil &&
            !workspace.hasPendingTransition && workspace.deviceID != nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 5) {
                    Text(L10n.text("Components")).desktopUIFont(.title2, weight: .semibold)
                    if connected {
                        let host = workspace.isLocalMode ? L10n.text("This Mac") : workspace.address
                        let workspaceID = workspace.currentWorkspaceID ?? UUID(uuidString: client.catalog?.text("workspaceID") ?? "")
                        let identity = workspaceID.map { String($0.uuidString.prefix(8)) } ?? "—"
                        Text(verbatim: L10n.text("Workspace") + " · " + identity + "    " + L10n.text("App Server") + " · " + host)
                            .desktopUIFont(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                }
                Spacer()
                Button(L10n.text("Done")) { dismiss() }.keyboardShortcut(.cancelAction)
            }.padding(20)
            if connected {
                Picker(L10n.text("Components"), selection: $installed) {
                    Text(L10n.text("Official catalog")).tag(false)
                    Text(L10n.text("Installed")).tag(true)
                }
                .labelsHidden().pickerStyle(.segmented).frame(maxWidth: 370)
                .frame(maxWidth: .infinity).padding(.horizontal, 20).padding(.bottom, 12)
                Divider()
                if installed {
                    ComponentSettings(workspace: workspace)
                        .environment(\.reviewOfficialComponent, $review)
                } else {
                    directory.task(id: reload) { await load() }
                }
            } else {
                ContentUnavailableView(L10n.text("Not connected"), systemImage: "wifi.slash",
                    description: Text(L10n.text("Reconnect in Settings → Server to manage components.")))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .frame(minWidth: 480, idealWidth: 720, maxWidth: .infinity,
               minHeight: 360, idealHeight: 560, maxHeight: .infinity)
        .buttonStyle(.desktopFlat)
        .onChange(of: connected) {
            if !connected { client.invalidate(); catalog = nil; failure = nil }
        }
        .sheet(item: $review, onDismiss: { reload = UUID() }) { target in
            OfficialInstallSheet(workspace: workspace, target: target) { area in
                navigation?.open(area, .dashboard)
            }
        }
        .accessibilityIdentifier("workspace-component-manager")
    }

    private var directory: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                HStack {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField(L10n.text("Search components"), text: $query).focused($searching)
                    if !query.isEmpty { DesktopClearSearch(text: $query) { searching = true } }
                }.desktopInput(.search)
                Link(L10n.text("Marketplace"), destination: AidesSite.page("marketplace")).desktopLink()
                Button(L10n.text("Reload")) { reload = UUID() }
            }
            if let failure {
                ContentUnavailableView(L10n.text("Catalog unavailable"), systemImage: "exclamationmark.triangle",
                                       description: Text(failure))
            } else if let catalog {
                if catalog.flag("cached") {
                    Label(L10n.text("Offline catalog · Read only"), systemImage: "wifi.slash").foregroundStyle(DesktopWarning())
                    if !catalog.text("reason").isEmpty {
                        Text(L10n.error(catalog.text("reason"))).desktopUIFont(.callout)
                    }
                    Text(L10n.text("Catalog issued at \(catalog.text("issuedAt"))")).desktopUIFont(.caption)
                }
                let entries = catalog.items("entries").filter { row in
                    query.trimmed.isEmpty || [row.fieldName, row.fieldID, row.text("description"),
                        installedPackage(for: row)?.componentName ?? "", installedPackage(for: row)?.componentSummary ?? ""]
                        .contains { $0.localizedStandardContains(query.trimmed) }
                }
                if entries.isEmpty {
                    ContentUnavailableView(query.trimmed.isEmpty ? L10n.text("No published components yet.") :
                                            L10n.text("No matching components"), systemImage: "square.stack.3d.up")
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 14) {
                            ForEach(entries, id: \.fieldID) { entry in
                                directoryRow(entry, catalog)
                                Divider()
                            }
                        }
                    }
                    Text(L10n.text("Installation grants no access. Add a component to an Area before configuring it."))
                        .desktopUIFont(.callout).foregroundStyle(.secondary)
                }
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }.padding(20)
    }

    private func installedPackage(for entry: ComponentJSON) -> ComponentJSON? {
        client.installations.first {
            $0.isOfficial && !$0.flag("invalid") && $0["manifest"]?.fieldID == entry.fieldID &&
                $0["ownerID"] == entry["ownerID"] && $0["repositoryID"] == entry["repositoryID"] &&
                $0["manifest"]?["version"] == entry["version"] && !$0.text("digest").isEmpty &&
                $0["digest"] == entry["digest"]
        }
    }

    @ViewBuilder private func directoryRow(_ entry: ComponentJSON, _ catalog: ComponentJSON) -> some View {
        let installed = installedPackage(for: entry)
        let target = OfficialInstallRequest(id: entry.fieldID)
        let check = workspace.deviceID.flatMap { device in
            try? OfficialReview(index: catalog, target: target, device: device,
                                installations: client.installations, revision: client.revision ?? -1)
        }
        HStack(spacing: 14) {
            ComponentSymbol(entry.componentSymbol, size: 24).frame(width: 32)
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: (installed?.componentName ?? entry.fieldName) + " · " + entry.text("version")).desktopUIFont(.headline)
                Text(verbatim: installed?.componentSummary ?? entry.text("description")).desktopUIFont(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let url = AidesSite.marketplace(entry.fieldID) {
                    Link(L10n.text("View in Marketplace"), destination: url).desktopUIFont(.caption).desktopLink()
                }
            }
            Spacer(minLength: 2)
            VStack(alignment: .trailing, spacing: 5) {
                Button(L10n.text("Review component…")) { review = target }
                    .disabled(check == nil || catalog.flag("cached"))
                if let check, check.status != "installable", !catalog.flag("cached") {
                    Text(check.statusLabel).desktopUIFont(.caption).foregroundStyle(.secondary)
                        .multilineTextAlignment(.trailing).frame(maxWidth: 155, alignment: .trailing)
                }
            }
        }
    }

    private func load() async {
        catalog = nil
        failure = nil
        await client.refresh(force: true)
        guard !Task.isCancelled else { return }
        guard let device = workspace.deviceID, let revision = client.revision, client.supportsMembership else {
            failure = client.message ?? L10n.text("Update the App Server to manage Area components.")
            return
        }
        do {
            let index = try await client.request("index")
            guard connected, workspace.deviceID == device,
                  index["revision"]?.intValue == revision,
                  index["workspaceID"] == client.catalog?["workspaceID"],
                  index.text("deviceID") == device.uuidString,
                  index["catalogRevision"]?.intValue != nil, index["cached"]?.boolValue != nil,
                  index["entries"]?.arrayValue != nil else { throw ServerError.invalidResponse }
            catalog = index
        } catch is CancellationError { return }
        catch { failure = L10n.error(error.localizedDescription) }
    }
}
