import AidesCore
import SwiftUI

struct ChatMessageNavigation: Sendable {
    let open: @MainActor @Sendable (HandoffNotice.Destination) -> Void

    static func resolve(_ link: HandoffNotice.Destination, in state: AppState) -> WorkspaceLocation? {
        let chats = state.chats.filter { $0.id == link.chat }
        guard chats.count == 1, let chat = chats.first,
              chat.messages.filter({ $0.id == link.message }).count == 1 else { return nil }
        return WorkspaceLocation.searchDestination(chat: link.chat, in: state)
    }
}

extension EnvironmentValues {
    @Entry var chatMessageNavigation: ChatMessageNavigation?
}

struct ChatMessageJump: Equatable {
    let id = UUID()
    let link: HandoffNotice.Destination
}

extension HandoffNotice {
    // Generic reply recovery suggests a new message on failure. Never offer it
    // for a write whose delivery may already have succeeded.
    var showsTask: Bool {
        switch status {
        case .delivered, .processing, .awaitingApproval: incoming && destination != nil
        default: false
        }
    }

    var progressLabel: String {
        switch status {
        case .delivered: L10n.text("Request delivered")
        case .needsModel: L10n.text("Waiting for a model")
        case .needsAuthorization: L10n.text("Waiting for authorization")
        case .awaitingApproval: L10n.text("Waiting for approval")
        case .processing: L10n.text("Processing request")
        case .interrupted: L10n.text("Request interrupted before delivery to the service")
        case .completed: L10n.text("Change completed")
        case .declined: L10n.text("Request declined")
        case .cancelled: L10n.text("Request cancelled")
        case .failed: L10n.text("Request failed")
        case .unknown: L10n.text("Outcome unknown. Check the original before making another request.")
        }
    }

    var actionLabel: String? {
        switch action {
        case .shiftEvent: L10n.text("Reschedule an event")
        case .markRead: L10n.text("Mark a message as read")
        case .rename: L10n.text("Rename a file")
        case .pauseRule: L10n.text("Pause an automation")
        case nil: nil
        }
    }
}

struct ChatHandoffRow: View {
    let workspace: Workspace
    let chat: Chat
    let messageID: UUID
    let notice: HandoffNotice
    @Environment(\.chatMessageNavigation) private var navigation
    @ViewState private var confirmation: Start?

    private struct Start: Equatable {
        let id: UUID
        let route: ChatModelRoute
        let session: ChatSession
        let label: String
    }

    private var current: Bool {
        guard ChatSession(workspace) != nil,
              let row = workspace.state.chats.first(where: { $0.id == chat.id && $0.archivedAt == nil })?
                .messages.first(where: { $0.id == messageID }) else { return false }
        return row.handoff == notice
    }

    private var start: Start? {
        let state = workspace.state
        guard notice.incoming, let id = notice.pending, let session = ChatSession(workspace),
              let model = state.chatModels.first(where: { $0.id == (chat.modelID ?? state.settings.defaultModelID) }),
              let route = ChatModelRoute(model, in: state), !notice.requiresLocal || route.kind.isLocal else { return nil }
        let destination = route.kind.isLocal ? ModelHost.label(workspace) : state.billingLabel(for: model)
        return Start(id: id, route: route, session: session, label: model.localPickerName + "\n" + destination)
    }

    private var owner: String? {
        guard let destination = notice.destination,
              let location = ChatMessageNavigation.resolve(destination, in: workspace.state) else { return nil }
        switch location {
        case .home: return L10n.text("Home")
        case .area(let id): return workspace.state.areas.first { $0.id == id }?.name
        }
    }

    private var heading: String {
        let direction = L10n.text(notice.incoming ? "Aides handoff from" : "Sent to")
        return owner.map { direction + " " + $0 } ?? L10n.text("Aides handoff")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Label(heading, systemImage: "arrowshape.turn.up.right")
                .desktopUIFont(.body, weight: .medium)
            if let action = notice.actionLabel { Text(action) }
            Text(notice.progressLabel).foregroundStyle(DesktopSecondary())
            if current, let session = ChatSession(workspace) {
                if let link = notice.destination, owner != nil, let navigation {
                    Button(L10n.text(notice.incoming ? "View original message" : "View request")) {
                        guard current else { return }
                        navigation.open(link)
                    }.desktopLink().accessibilityIdentifier("handoff-open-message")
                }
                if notice.incoming, notice.pending != nil {
                    authorization
                } else if notice.incoming && notice.status == .interrupted && notice.destination != nil {
                    if let task = workspace.state.tasks.first(where: {
                        $0.chatID == chat.id && $0.inputMessageID == messageID && $0.status == .waiting
                    }), let sequence = workspace.taskProgress?[task.id]?.sequence {
                        Button(L10n.text("Resume request")) {
                            Task { await workspace.resume(task.id, after: sequence) }
                        }.buttonStyle(.desktopFlat)
                    }
                } else if notice.status == .unknown {
                    Button(L10n.text("Check recorded outcome")) {
                        Task { await workspace.refreshHandoff(session: session) }
                    }.buttonStyle(.desktopFlat)
                }
                if notice.incoming, !notice.showsTask, let waiting = workspace.state.tasks.first(where: {
                    $0.chatID == chat.id && $0.inputMessageID == messageID && $0.status == .waiting
                }) {
                    Button(L10n.text("Cancel run")) {
                        Task {
                            guard ChatSession(workspace) == session, current else { return }
                            await workspace.cancel(waiting.id)
                        }
                    }.desktopLink()
                }
            }
        }
        .desktopUIFont(.callout)
        .fixedSize(horizontal: false, vertical: true)
        .disabled(workspace.isWorking)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(notice.incoming ? "handoff-request" : "handoff-receipt")
        .onChange(of: start) { confirmation = nil }
    }

    @ViewBuilder private var authorization: some View {
        if let candidate = start {
            Text(verbatim: candidate.label).foregroundStyle(DesktopSecondary())
            Button(L10n.text("Continue request…")) { confirmation = candidate }
                .buttonStyle(.desktopFlat)
                .accessibilityIdentifier("handoff-continue")
                .alert(L10n.text("Use this model for this request?"), isPresented: Binding(
                    get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }
                ), presenting: confirmation) { item in
                    Button(L10n.text("Cancel"), role: .cancel) {}
                    Button(L10n.text(item.route.kind.isLocal ? "Continue" : "Allow cloud use once")) {
                        guard current, item == start else { return }
                        Task { await workspace.startHandoff(item.id, route: item.route, session: item.session) }
                    }
                } message: { item in
                    let note = item.route.kind.isLocal
                        ? L10n.text("Allow access to the requested source for this task. Changes still require their usual approvals.")
                        : L10n.text("Allow this cloud model to use the request and permitted context once. Changes still require their usual approvals.")
                    Text(verbatim: item.label + "\n" + note)
                }
        } else {
            Text(L10n.text(notice.requiresLocal ? "Choose a local model to use this source." :
                "Select a model in this chat to continue the request."))
        }
    }
}
