import AidesCore
import SwiftUI

extension EnvironmentValues {
    // An installed row can arrive before the matching official index. Reserve
    // the icon's frame until the lookup finishes instead of flashing a symbol.
    @Entry var componentArtworkPending = false
}

extension View {
    /// Only component management surfaces opt in. Routine chat subscriptions
    /// and language synchronization do not start artwork requests.
    func componentArtwork(client: ComponentClient, workspace: Workspace) -> some View {
        modifier(ComponentArtworkScope(client: client, workspace: workspace))
    }
}

struct ComponentArtworkRequest: Equatable {
    let host: ComponentUpdateHost
    let epoch: UUID
    let workspaceID: UUID
    let revision: Int

    @MainActor init?(client: ComponentClient, host: ComponentUpdateHost?) {
        guard let host, let revision = client.revision, let catalog = client.catalog,
              let id = UUID(uuidString: catalog.text("workspaceID")),
              host.workspace == nil || host.workspace == id,
              client.installations.contains(where: {
                  !$0.flag("invalid") && OfficialInstallRequest.installed($0) != nil
              }) else { return nil }
        self.host = host
        self.epoch = client.epoch
        self.workspaceID = id
        self.revision = revision
    }

    @MainActor func load(client: ComponentClient, media: CenterMedia, scale: Int,
                         current: @MainActor () -> ComponentUpdateHost?) async {
        guard !Task.isCancelled, self == Self(client: client, host: current()) else { return }
        let locale = DesktopLocalization.shared.language.legacyCatalogTag
        async let prepared: Void = media.prepare(locale: locale, scale: scale)
        let index = try? await client.request("index")
        await prepared
        guard !Task.isCancelled, self == Self(client: client, host: current()) else { return }
        guard let index, index.text("deviceID") == host.device.uuidString,
              index.text("workspaceID") == workspaceID.uuidString,
              index["revision"]?.intValue == revision else { media.reset(); return }
        await media.bind(client: client, catalog: index, locale: locale, scale: scale, preloadDiscovery: false)
        guard !Task.isCancelled, self == Self(client: client, host: current()) else { return }
        await media.refresh()
    }
}

private struct ComponentArtworkScope: ViewModifier {
    let client: ComponentClient
    let workspace: Workspace
    @Environment(CenterMedia.self) private var inherited: CenterMedia?
    @Environment(\.displayScale) private var displayScale
    @ViewState private var local = CenterMedia()
    @ViewState private var activeHost: ComponentUpdateHost?
    @ViewState private var resolved: ComponentArtworkRequest?

    @ViewBuilder func body(content: Content) -> some View {
        if inherited != nil {
            content
        } else {
            let request = ComponentArtworkRequest(client: client, host: ComponentUpdateHost.current(workspace))
            content
                .environment(request != nil && request?.host == activeHost ? local : nil)
                .environment(\.componentArtworkPending, request != resolved && request != nil)
                .task(id: request) {
                    guard !Task.isCancelled else { return }
                    if activeHost != request?.host {
                        local.reset()
                        activeHost = request?.host
                        resolved = nil
                    }
                    guard let request else { return }
                    await request.load(client: client, media: local, scale: displayScale > 1 ? 2 : 1) {
                        ComponentUpdateHost.current(workspace)
                    }
                    if !Task.isCancelled { resolved = request }
                }
                .onDisappear { activeHost = nil; resolved = nil; local.reset() }
        }
    }
}
