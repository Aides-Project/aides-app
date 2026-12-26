import SwiftUI

/// The workspace subscription supplies invalidations. While a write, review or
/// scan owns the client, collapse all invalidations into a single blocked key.
/// Becoming idle always rechecks the latest stamp, even after a failed write.
struct ComponentRefreshKey: Equatable {
    let session: ChatSession?
    let connection: Int
    let blocked: Bool
    private let clientID: ObjectIdentifier?
    private let revision: Int?
    private let foreground: Int
    private let generation: Int

    @MainActor init(workspace: Workspace, client: ComponentClient?, blocked: Bool = false,
                    foreground: Int = 0, generation: Int = 0) {
        session = ChatSession(workspace)
        connection = workspace.connectionRevision
        clientID = client.map(ObjectIdentifier.init)
        self.blocked = session == nil || blocked || client?.busy != false
        revision = self.blocked ? nil : workspace.state.revision
        self.foreground = self.blocked ? 0 : foreground
        self.generation = self.blocked ? 0 : generation
    }
}

private struct ComponentRefresh: ViewModifier {
    let workspace: Workspace
    let client: ComponentClient?
    let blocked: Bool
    let languagesOnly: Bool
    let generation: Int
    let read: (@MainActor () async -> Void)?
    @Environment(\.scenePhase) private var phase
    @ViewState private var foreground = 0

    func body(content: Content) -> some View {
        let key = ComponentRefreshKey(workspace: workspace, client: client, blocked: blocked,
                                      foreground: foreground, generation: generation)
        content
            .onChange(of: phase) { if phase == .active { foreground += 1 } }
            .onChange(of: key.connection) { client?.invalidate() }
            .onChange(of: key.session, initial: true) { old, current in
                if old != current || current == nil { client?.invalidate() }
            }
            .task(id: key) {
                guard !key.blocked, let client, !client.busy, !Task.isCancelled,
                      key.session == ChatSession(workspace), key.connection == workspace.connectionRevision else { return }
                if let read { await read() }
                else { await client.refresh(languagesOnly: languagesOnly) }
            }
    }
}

extension View {
    /// This is a scoped reader, not an additional subscription or polling loop.
    func componentRefresh(_ workspace: Workspace, client: ComponentClient?,
                          blocked: Bool = false, languagesOnly: Bool = false, generation: Int = 0,
                          read: (@MainActor () async -> Void)? = nil) -> some View {
        modifier(ComponentRefresh(workspace: workspace, client: client, blocked: blocked,
                                  languagesOnly: languagesOnly, generation: generation, read: read))
    }
}
