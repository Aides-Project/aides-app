import AidesCore
import SwiftUI

/// Resolve the same binding and grant as the page. A new installation or
/// grant must never be described using an old panel's still-open popover.
@MainActor
struct ComponentSourceDetails: Equatable {
    let label: String
    let summary: String
    let origin: String
    let installation: String
    let binding: String
    let apple: String?
    let explainAlbums: Bool

    init?(client: ComponentClient, page: ComponentJSON, epoch: UUID,
          device: @escaping @MainActor (UUID) -> String?) {
        guard epoch == client.epoch, client.areaEnabled, page.flag("enabled"),
              client.bindings.contains(page), !page.fieldID.isEmpty,
              let package = client.installations.first(where: { $0.fieldID == page.text("installation") }),
              !client.isPaused(package) else { return nil }
        let presentation = client.pagePresentation(page)
        guard !presentation.needsReview else { return nil }
        label = client.entryTitle(page)
        summary = presentation.sourceSummary
        origin = package.text("source") == "github" && !package.text("repository").isEmpty
            ? package.packageOrigin + "\n" + package.text("repository") : package.packageOrigin
        if page.text("kind") == "widget", (try? client.visibleWidget(matching: page)) == nil { return nil }
        installation = page.text("installation")
        binding = page.fieldID
        let connector = page["connector"].flatMap { id in client.bindings.first { $0["id"] == id } }
        apple = AppleBindingSummary.label(connector, page: page, deviceName: device)
        // The grant's human label is opaque. Do not split names on arrows
        // or infer an addressable Photos resource from the display string.
        explainAlbums = connector?["apple"]?.text("profile") == "apple.photos"
            && connector?.strings("operations").contains("addtoalbum") == true
    }
}

struct ComponentSourceButton: View {
    let workspace: Workspace
    let client: ComponentClient
    let binding: ComponentJSON
    var deviceLabel: String? = nil
    @ViewState private var opened: UUID?

    private var connected: Bool {
        workspace.isConnected && workspace.connectionError == nil && !workspace.hasPendingTransition
    }

    var body: some View {
        Button { opened = client.epoch } label: {
            Label(L10n.text("Source details"), systemImage: "info.circle")
        }
        .labelStyle(.iconOnly)
        .buttonStyle(DesktopIconButtonStyle())
        .help(L10n.text("Source details"))
        .accessibilityIdentifier("component-source-" + binding.fieldID)
        .desktopPopover(isPresented: Binding(
            get: { opened != nil }, set: { if !$0 { opened = nil } }
        )) {
            VStack(alignment: .leading, spacing: 10) {
                Text(L10n.text("Source details")).desktopUIFont(.headline)
                if !connected {
                    Text(L10n.text("Offline")).foregroundStyle(DesktopSecondary())
                } else if let opened, let source = details(epoch: opened) {
                    Text(verbatim: source.label).desktopUIFont(.body, weight: .medium)
                    if !source.summary.isEmpty && source.summary != source.label {
                        Text(verbatim: source.summary)
                    }
                    if let apple = source.apple { Text(verbatim: apple) }
                    if source.explainAlbums {
                        Text(L10n.text("The source album comes first. The arrow points to the receiving album."))
                            .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                    }
                    if let deviceLabel { field(L10n.text("Resource device"), deviceLabel) }
                    DisclosureGroup(ccText("Installation and binding", "安装与绑定信息")) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(verbatim: source.origin)
                            field(L10n.text("Installation ID"), source.installation)
                            field(L10n.text("Binding ID"), source.binding)
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }
                } else {
                    Text(L10n.text("Review required")).foregroundStyle(DesktopWarning())
                }
            }
            .textSelection(.enabled)
        }
        .onChange(of: binding) { opened = nil }
        .onChange(of: client.epoch) { opened = nil }
        .onChange(of: workspace.connectionRevision) { opened = nil }
        .onChange(of: workspace.workspaceResetRevision) { opened = nil }
    }

    private func details(epoch: UUID) -> ComponentSourceDetails? {
        ComponentSourceDetails(client: client, page: binding, epoch: epoch) { id in
            workspace.state.devices.contains(where: { $0.id == id }) ? workspace.deviceLabel(id) : nil
        }
    }

    private func field(_ name: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: name).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            Text(verbatim: value).fixedSize(horizontal: false, vertical: true)
        }
    }
}
