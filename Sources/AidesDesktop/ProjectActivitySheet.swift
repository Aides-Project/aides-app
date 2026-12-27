import AidesCore
import SwiftUI

struct ProjectActivityHeading: View {
    let project: Project
    let close: () -> Void

    var body: some View {
        HStack {
            Label(project.name, systemImage: "folder").desktopUIFont(.headline)
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button(L10n.text("Close"), action: close).keyboardShortcut(.cancelAction)
        }
    }
}

/// Opening a project starts one scoped reader. Collapsed or unopened projects
/// never fan out into separate catalog requests or workspace subscriptions.
struct ProjectActivitySheet: View {
    let workspace: Workspace
    let session: ChatSession
    let area: UUID
    let project: UUID
    let openChat: (UUID) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @ViewState private var client: ComponentClient
    @ViewState private var inbox: ComponentReceiptInbox?

    init(workspace: Workspace, session: ChatSession, area: UUID, project: UUID, openChat: @escaping (UUID) -> Void) {
        self.workspace = workspace
        self.session = session
        self.area = area
        self.project = project
        self.openChat = openChat
        _client = ViewState(initialValue: ComponentClient(workspace: workspace, area: area, project: project))
    }

    private var current: Project? {
        guard ChatSession(workspace) == session else { return nil }
        return workspace.state.projects.first { $0.id == project && $0.areaID == area }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let current {
                ProjectActivityHeading(project: current) { dismiss() }
                if let error = client.message {
                    Text(error).textSelection(.enabled)
                    Button(L10n.text("Reload")) { Task { await client.refresh(force: true) } }
                } else if let inbox, inbox.isCurrent {
                    ComponentReceipts(workspace: workspace, inbox: inbox,
                        feed: AreaRunFeed(workspace: workspace, area: area, project: project)) { chat in
                        guard self.current != nil, workspace.state.chats.contains(where: {
                            $0.id == chat && $0.projectID == project && $0.areaID == area && $0.archivedAt == nil
                        }) else { return }
                        dismiss()
                        openChat(chat)
                    }
                } else {
                    ProgressView().controlSize(.small)
                }
            }
        }
        .desktopUIFont(.body)
        .buttonStyle(.desktopFlat)
        .background { ActivityServiceReader(workspace: workspace, area: current?.areaID, inbox: inbox) }
        .padding(24)
        .frame(minWidth: 420, idealWidth: 640, maxWidth: 800, minHeight: 320, idealHeight: 510, maxHeight: 760,
               alignment: .topLeading)
        .privacySensitive()
        .componentRefresh(workspace, client: client, blocked: current == nil)
        .onChange(of: current?.id, initial: true) { if current == nil { client.invalidate(); dismiss() } }
        .task(id: ReadKey(epoch: client.epoch, revision: workspace.state.revision, active: phase == .active)) {
            guard current != nil, client.revision != nil, phase == .active else { return }
            if inbox?.isCurrent != true { inbox = ComponentReceiptInbox(client: client) }
            guard let inbox else { return }
            while !Task.isCancelled && inbox.isCurrent {
                await inbox.reload()
                do { try await Task.sleep(for: .seconds(inbox.items.isEmpty ? 10 : 2)) } catch { return }
            }
        }
        .task(id: inbox?.items.compactMap(\.expires).min()) {
            guard let inbox, let date = inbox.items.compactMap(\.expires).min() else { return }
            do { try await Task.sleep(for: .seconds(max(0, date.timeIntervalSinceNow))) } catch { return }
            inbox.discardExpired()
        }
        .modalBackdropDismiss(lease: WorkspaceRouteLease(workspace))
        .onDisappear { client.invalidate() }
    }

    private struct ReadKey: Equatable {
        let epoch: UUID
        let revision: Int
        let active: Bool
    }
}
