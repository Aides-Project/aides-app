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
    var inbox: ComponentReceiptInbox?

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
        inbox = nil
    }

    func readActivity() async {
        guard client.revision != nil else { inbox = nil; return }
        if inbox?.isCurrent != true { inbox = ComponentReceiptInbox(client: client) }
        await inbox?.reload()
    }
}

struct AreaSubscription: ViewModifier {
    let workspace: Workspace
    let scope: AreaScope?
    @Binding var lease: AreaSession?
    @Binding var navigation: WorkspaceNavigation
    @Environment(\.scenePhase) private var phase

    private var active: AreaSession? { lease?.scope == scope ? lease : nil }

    func body(content: Content) -> some View {
        content
            .onChange(of: scope, initial: true) {
                lease?.invalidate()
                lease = scope.map { AreaSession($0, workspace: workspace) }
            }
            .componentRefresh(workspace, client: active?.client, blocked: workspace.isPreview)
            .onChange(of: active?.client.revision) {
                guard let active, active.client.revision != nil else { return }
                let ids = Set(active.client.displayPages("view").map(\.fieldID))
                navigation.reconcilePages(ids, in: active.scope.id)
            }
            .task(id: ActivityKey(epoch: active?.client.epoch, stamp: active?.client.activityStamp,
                                  reading: navigation.page == .activity, visible: phase == .active)) {
                guard let active, phase == .active, active.client.revision != nil else { return }
                while !Task.isCancelled {
                    await active.readActivity()
                    let checking = navigation.page == .activity && active.inbox?.items.contains {
                        $0.status == .waiting || $0.modelRunning
                    } == true
                    do { try await Task.sleep(for: .seconds(checking ? 2 : 20)) } catch { return }
                }
            }
            .task(id: active?.inbox?.items.compactMap(\.expires).min()) {
                guard let active, let date = active.inbox?.items.compactMap(\.expires).min() else { return }
                do { try await Task.sleep(for: .seconds(max(0, date.timeIntervalSinceNow))) } catch { return }
                active.inbox?.discardExpired()
            }
            .background { ActivityServiceReader(workspace: workspace, area: active?.scope.id, inbox: active?.inbox) }
            .onDisappear { lease?.invalidate() }
    }

    private struct ActivityKey: Equatable { let epoch: UUID?; let stamp: UUID?; let reading: Bool; let visible: Bool }
}

struct AreaRunFeed {
    struct Row: Identifiable {
        let summary: RunSummary
        let chat: Chat
        let unknown: Bool
        var id: UUID { summary.id }
        var title: String { L10n.lookup(unknown ? "Result unknown" : summary.status.rawValue.capitalized) }
        var needsAttention: Bool { summary.status == .waiting || unknown }
    }
    var rows: [Row] = []
    var pending: Int { rows.filter(\.needsAttention).count }

    @MainActor init(workspace: Workspace, area: UUID, project: UUID? = nil) {
        if let project, !workspace.state.projects.contains(where: { $0.id == project && $0.areaID == area }) { return }
        let chats = Dictionary(workspace.state.chats.compactMap { chat in
            chat.areaID == area && chat.projectID == project && chat.archivedAt == nil ? (chat.id, chat) : nil
        }, uniquingKeysWith: { first, _ in first })
        guard !chats.isEmpty else { return }
        for task in workspace.state.tasks.reversed() {
            guard let id = task.chatID, let chat = chats[id], task.isReply(in: id),
                  task.hasOperations == true || task.isPendingReply || task.status == .waiting || task.status == .failed else { continue }
            let unknown = workspace.taskProgress?[task.id]?.reason == .deliveryUnknown ||
                task.researchFailure == RunSummary.researchOutcomeUnknown
            rows.append(Row(summary: task, chat: chat, unknown: unknown))
        }
        rows.sort { lhs, rhs in
            if lhs.needsAttention != rhs.needsAttention { return lhs.needsAttention }
            return lhs.summary.updatedAt > rhs.summary.updatedAt
        }
    }
}
