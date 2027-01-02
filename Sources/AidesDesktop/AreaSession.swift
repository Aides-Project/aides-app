import AidesCore
import SwiftUI

/// The sidebar and the content pane share one read lease. Switching hosts,
/// devices or Areas invalidates the entire lease, including pending responses.
struct AreaScope: Equatable {
    let id: UUID
    let session: ChatSession
}

@Observable @MainActor
final class AreaSession {
    let scope: AreaScope
    let client: ComponentClient

    init(_ scope: AreaScope, workspace: Workspace) {
        self.scope = scope
        client = ComponentClient(workspace: workspace, area: scope.id)
    }

    #if DEBUG
    /// Exercise the full dashboard and its sheets against an isolated transport.
    /// Preview sessions never replace a connected workspace's client.
    init?(preview workspace: Workspace, client: ComponentClient) {
        guard workspace.isPreview, let session = ChatSession(workspace),
              let area = client.area, client.project == nil, client.chatProject == nil,
              workspace.state.areas.contains(where: { $0.id == area }) else { return nil }
        scope = AreaScope(id: area, session: session)
        self.client = client
    }
    #endif

    func invalidate() {
        client.invalidate()
    }
}

struct AreaSubscription: ViewModifier {
    let workspace: Workspace
    let scope: AreaScope?
    @Binding var lease: AreaSession?
    @Binding var navigation: WorkspaceNavigation

    private var active: AreaSession? { lease?.scope == scope ? lease : nil }

    func body(content: Content) -> some View {
        content
            .onChange(of: scope, initial: true) {
                #if DEBUG
                if workspace.isPreview, let lease, lease.scope == scope { return }
                #endif
                lease?.invalidate()
                lease = scope.map { AreaSession($0, workspace: workspace) }
            }
            .componentRefresh(workspace, client: active?.client, blocked: workspace.isPreview, publications: true)
            .onChange(of: active?.client.revision) {
                guard let active, active.client.revision != nil else { return }
                let ids = Set(active.client.displayPages("view").map(\.fieldID))
                navigation.reconcilePages(ids, in: active.scope.id)
            }
            .onDisappear { lease?.invalidate() }
    }
}
