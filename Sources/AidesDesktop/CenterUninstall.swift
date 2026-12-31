import AidesCore
import SwiftUI

/// Both entry points confirm the installed generation. Display copy and a newer
/// signed catalog entry are never authority for removing a workspace installation.
@MainActor
struct CenterUninstallReview {
    enum Origin { case installed, manage }

    let scope: CenterManagementScope
    let summary: String
    private let navigation: UUID
    private let origin: Origin

    init?(_ item: CenterItem, from origin: Origin, in model: CenterModel) {
        guard let package = item.installation,
              let scope = CenterManagementScope(package, host: .current(model.workspace), client: model.client)
        else { return nil }
        self.scope = scope
        self.origin = origin
        navigation = model.navigationID
        summary = Self.summary(scope.package, in: model)
        guard isCurrent(in: model) else { return nil }
    }

    func isCurrent(in model: CenterModel) -> Bool {
        guard model.connected, !model.client.busy, !model.loading, !model.checking,
              model.navigationID == navigation, model.client.area == nil, model.client.project == nil,
              scope.matches(host: .current(model.workspace), client: model.client),
              let row = CenterAreaStatus.current(scope.package, in: model.client),
              Self.summary(row, in: model) == summary else { return false }
        switch origin {
        case .installed: return model.page == .installed && model.current == nil
        case .manage: return model.tab == .manage && model.current?.installation?["id"] == row["id"]
        }
    }

    private static func summary(_ package: ComponentJSON, in model: CenterModel) -> String {
        let manifest = package["manifest"]
        let name = manifest?.fieldName ?? package.componentName
        let display = name == package.componentName ? name : package.componentName + " (" + name + ")"
        let version = manifest?.text("version") ?? ""
        let source = package.isOfficial ? L10n.text("Official") :
            (package.text("source") == "local" ? L10n.text("Local import") : L10n.text("Community"))
        var lines = [display + " " + version, L10n.text("Workspace host") + "  " + model.hostName,
                     L10n.text("Source  ") + source]
        if !package.isOfficial, package.text("source") == "github" { lines.append(package.text("repository")) }
        let others = model.client.installations.filter { $0.fieldID != package.fieldID }
        if others.contains(where: { $0["manifest"]?.fieldName == name || $0.componentName == package.componentName }) {
            let short = String(package.fieldID.prefix(8))
            let ambiguous = others.contains { $0.fieldID.hasPrefix(short) }
            lines.append(L10n.text("Installation  ") + (ambiguous ? package.fieldID : short))
        }
        // "areas" includes Areas whose datasets are still managed here, even
        // when the component no longer appears in their sidebar.
        let affected = Set(package.strings("memberAreas") + package.strings("areas"))
        let names = affected.map { id in
            guard let area = model.workspace.state.areas.first(where: { $0.id.uuidString == id }) else { return id }
            let duplicate = model.workspace.state.areas.contains { $0.id != area.id && $0.name == area.name }
            return duplicate ? area.name + " (" + id + ")" : area.name
        }.sorted()
        if !names.isEmpty {
            lines.append(L10n.text("Affected Areas  ") + names.joined(separator: L10n.text(", ", id: "list.separator")))
        }
        if let count = package["bindingCount"]?.intValue, count > 0 {
            lines.append(L10n.text("Configurations to remove  ") + String(count))
        }
        let connections = model.client.connections.filter { $0.text("installation") == package.fieldID }
        if !connections.isEmpty {
            lines.append(L10n.text("Connections to remove  ") + String(connections.count))
        }
        // Use the installed generation, never the website or a replacement offer.
        // Detached account records can still own drafts even after a disconnect.
        let entries = Set(manifest?.items("connectors").map(\.fieldID) ?? [])
        let definitions = package["connectors"]?.objectValue
        let declared = manifest?["connectors"]
        let manifestKnown = manifest?.objectValue != nil && (declared == nil || declared?.arrayValue != nil)
        let complete = !package.flag("invalid") && manifestKnown && !entries.contains("") &&
            definitions?.count == entries.count && model.client.catalog?["connections"]?.arrayValue != nil &&
            entries.allSatisfy { key in
                guard let fields = definitions?[key]?.objectValue else { return false }
                return fields["connections"] == nil || fields["connections"]?.arrayValue != nil
            }
        let external = !connections.isEmpty || definitions?.values.contains { !$0.items("connections").isEmpty } == true
        let mail = entries.union(connections.map { $0.text("entry") }).contains {
            MailConsent(rawValue: $0) != nil || ComponentMailProfile(rawValue: $0) != nil
        }
        lines.append(L10n.text("All Areas lose this component, its permissions and automations. Associated caches are deleted."))
        if mail || !complete || connections.contains(where: { $0.text("entry").isEmpty }) {
            lines.append(L10n.text("Any local mail drafts linked to this installation will be deleted."))
        }
        if external || !complete || mail {
            lines.append(L10n.text("Any linked connections are removed. If you granted third-party access, revoke it separately with the provider."))
        }
        if package.isRetiredInstallation {
            lines.append(L10n.text("Datasets, imported copies and original files stay."))
            lines.append(package.retirementUninstallNotice)
        } else {
            lines.append(L10n.text("Datasets, imported copies and original files stay. Set up access again after reinstalling."))
        }
        return lines.joined(separator: "\n")
    }

    func confirm(in model: CenterModel) async {
        guard isCurrent(in: model) else { return }
        let receipt = try? await scope.perform(.uninstall, host: .current(model.workspace), inventory: model.client)
        guard scope.session == ComponentUpdateHost.current(model.workspace) else { return }
        // A lost receipt may follow a successful commit. Reconcile once and
        // never resend a destructive request. CenterModel reconciles navigation.
        await model.load()
        guard scope.session == ComponentUpdateHost.current(model.workspace) else { return }
        if let current = model.client.catalog?["workspaceID"], current != scope.workspaceID { return }
        if receipt?.flag("cleanupPending") == true {
            model.uninstallIssue = L10n.text("Connection cleanup is pending. Check Settings → Accounts.")
        } else if model.client.revision == nil || model.client.installations.contains(where: { $0.fieldID == scope.package.fieldID }) {
            model.uninstallIssue = L10n.text("Could not confirm the uninstall. Reload Installed before trying again.")
        } else if receipt == nil {
            model.uninstallIssue = L10n.text("The component is no longer installed. Check Settings → Accounts to verify connection cleanup.")
        }
    }
}

struct CenterUninstallButton: View {
    let item: CenterItem
    let origin: CenterUninstallReview.Origin
    @Environment(CenterModel.self) private var model
    @ViewState private var review: CenterUninstallReview?

    var body: some View {
        let list = origin == .installed
        let full = L10n.text("Uninstall from Workspace…")
        Button(role: .destructive) {
            guard let request = CenterUninstallReview(item, from: origin, in: model) else {
                model.uninstallIssue = L10n.text("This installation changed. Reopen the component to continue.")
                return
            }
            review = request
        } label: {
            Text(verbatim: list ? L10n.text("Uninstall…") : full)
                .desktopUIFont(list ? .callout : .body)
                .fixedSize(horizontal: false, vertical: true)
        }
        .buttonStyle(.desktopFlat)
        .controlSize(list ? .small : .regular)
        .disabled(!model.connected || model.loading || model.client.busy || model.checking || model.client.revision == nil)
        .accessibilityLabel(full + " " + item.name)
        .accessibilityIdentifier(list ? "center-uninstall-" + item.shortID : "center-uninstall")
        .onChange(of: model.navigationID) { review = nil }
        .onChange(of: item.id) { review = nil }
        .onChange(of: model.client.revision) { review = nil }
        .onChange(of: ComponentUpdateHost.current(model.workspace)) { review = nil }
        .alert(L10n.text("Uninstall from the workspace?"),
               isPresented: Binding(get: { review != nil }, set: { if !$0 { review = nil } }),
               presenting: review) { request in
            Button(L10n.text("Uninstall"), role: .destructive) { Task { await request.confirm(in: model) } }
                .disabled(!request.isCurrent(in: model))
            Button(L10n.text("Cancel"), role: .cancel) {}.keyboardShortcut(.defaultAction)
        } message: { request in
            Text(verbatim: request.summary)
        }
    }
}
