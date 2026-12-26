import AidesCore
import SwiftUI

extension WorkspaceSourceKind {
    var lookupTitle: String {
        switch self {
        case .memory: L10n.text("Memory")
        case .message: L10n.text("Message")
        case .record: L10n.text("Record")
        case .rule: L10n.text("Rule")
        case .run: L10n.text("Run")
        case .document: L10n.text("Document")
        case .file: L10n.text("File")
        case .external: L10n.text("Connected service")
        }
    }
}

extension WorkspaceSource {
    func lookupLabel(in state: AppState) -> String {
        let owner = area == nil ? L10n.text("Home") : state.areas.first { $0.id == area }?.name
        let projectName = state.projects.first { $0.id == project }?.name
        return [owner, projectName, kind.lookupTitle, L10n.text("Read-only"), localOnly ? L10n.text("Local only") : nil]
            .compactMap { $0 }.joined(separator: " · ")
    }
}

/// The same read and revalidation path is used in search and in the composer.
/// The preview never goes into TurnSelection, user text or persistent history.
struct WorkspaceLookupPreview<Actions: View>: View {
    let workspace: Workspace
    let source: WorkspaceSource
    let chat: Chat
    @ViewBuilder let actions: () -> Actions
    @ViewState private var loaded: Lease?
    @ViewState private var text: String?
    @ViewState private var retry = 0

    private struct Lease: Equatable {
        let source: WorkspaceSource
        let session: ChatSession
        let chat: UUID
        let revision: Int
        let retry: Int
    }

    private var lease: Lease? {
        guard let session = ChatSession(workspace), workspace.currentWorkspaceID == source.workspace,
              WorkspaceLookup.owns(source, in: workspace.state), WorkspaceLookup.wellFormed(source) else { return nil }
        return Lease(source: source, session: session, chat: chat.id, revision: workspace.state.revision, retry: retry)
    }

    var body: some View {
        let stamp = lease
        VStack(alignment: .leading, spacing: 12) {
            if stamp == nil || (stamp == loaded && text == nil) {
                Text(L10n.text("This source is unavailable or has changed. Search again."))
                if stamp != nil { Button(L10n.text("Retry")) { retry += 1 } }
            } else if stamp == loaded, let text {
                Text(verbatim: text).desktopContentFont().textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Divider()
                actions()
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .task(id: stamp) {
            loaded = nil
            text = nil
            guard let stamp else { return }
            let result: ContextEvidence? = try? await workspace.authenticated().post(
                ["context", "preview", source.id.uuidString, String(source.version)],
                body: WorkspacePreviewRequest(draft: OptionsRequest(chat), source: source))
            guard !Task.isCancelled, stamp == lease else { return }
            text = result?.text
            loaded = stamp
        }
    }
}

struct WorkspaceLookupReference: View {
    let workspace: Workspace
    let source: WorkspaceSource
    let chat: Chat
    let targetID: UUID?
    let remove: () -> Void
    @ViewState private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: source.lookupLabel(in: workspace.state))
            if let targetID, let destination = workspace.state.chats.first(where: { $0.id == targetID }) {
                Label(chatTitle(destination), systemImage: "arrow.right")
            }
            HStack {
                Button(L10n.text(expanded ? "Hide content" : "Review content")) { expanded.toggle() }
                Button(L10n.text("Remove workspace reference"), action: remove)
            }
            if expanded {
                WorkspaceLookupPreview(workspace: workspace, source: source, chat: chat) { EmptyView() }
            }
        }
    }
}

struct WorkspaceLookupActions: View {
    let workspace: Workspace
    let source: WorkspaceSource
    let draft: Chat
    let composing: Bool
    let options: ContextOptions
    let current: () -> Bool
    let close: () -> Void
    let openChat: (UUID) -> Void
    @Environment(\.chatMessageNavigation) private var messageNavigation
    @ViewState private var requesting = false
    @ViewState private var destination: UUID?

    private var model: ModelProfile? {
        workspace.state.chatModels.first { $0.id == draft.modelID }
    }

    private var target: ChatTurnTarget? {
        guard composing else { return nil }
        return ChatTurnTarget(workspace, chat: draft, model: model)
    }

    private var choice: TurnSelection? {
        guard current(), let target, target.workspaceID == source.workspace else { return nil }
        let existing = workspace.turnSelections[draft.id] ?? target.initialSelection(options.revision)
        guard target.accepts(existing, in: options),
              let next = WorkspaceLookup.attaching(source, to: existing, destination: requesting ? destination : nil,
                                                   from: target.area, in: workspace.state),
              target.accepts(next, in: options) else { return nil }
        return next
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let owner = source.chat,
               WorkspaceLocation.searchDestination(chat: owner, in: workspace.state) != nil {
                Button(L10n.text("Open source chat")) {
                    guard current(), WorkspaceLookup.owns(source, in: workspace.state) else { return }
                    if source.kind == .message, let messageNavigation {
                        messageNavigation.open(.init(chat: owner, message: source.id))
                    } else {
                        openChat(owner)
                    }
                }
            }
            if !composing {
                Text(L10n.text("Open a chat to reference this source."))
            } else if let target, let model {
                if source.localOnly && !target.route.kind.isLocal {
                    Text(L10n.text("Choose a local model to use this source."))
                } else if choice == nil {
                    Text(L10n.text("Clear this workspace reference and search again."))
                } else {
                    Text(verbatim: chatTitle(draft) + " · " + model.name)
                        .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                    if requesting {
                        requestControls(target)
                    } else {
                        Button(L10n.text("Reference in current chat")) { attach() }
                            .buttonStyle(.desktopFlatProminent)
                            .accessibilityIdentifier("workspace-reference")
                        if WorkspaceLookup.canRequest(source, from: target.area) {
                            Button(L10n.text("Request a change…")) { requesting = true }
                                .accessibilityIdentifier("workspace-request")
                        }
                    }
                }
            } else {
                Text(L10n.text("Choose a model before sending"))
            }
        }.disabled(workspace.isWorking)
    }

    private func requestControls(_ target: ChatTurnTarget) -> some View {
        let chats = WorkspaceLookup.destinations(for: source, from: target.area, in: workspace.state)
        let targets = chats.map { item in
            let title = chatTitle(item)
            let duplicate = chats.contains { $0.id != item.id && chatTitle($0) == title }
            let label = duplicate ? title + " · " + item.id.uuidString.prefix(8) : title
            return DesktopOption<UUID?>(item.id, label)
        }
        return VStack(alignment: .leading, spacing: 8) {
            DesktopPicker(L10n.text("Destination chat"), selection: $destination,
                          options: [DesktopOption<UUID?>(nil, L10n.text("From other Areas"))] + targets)
                .accessibilityIdentifier("workspace-request-target")
            Text(L10n.text("Describe the change in your message. The owning Area handles the request and any approvals."))
                .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            HStack {
                Button(L10n.text("Cancel")) { destination = nil; requesting = false }
                Button(L10n.text("Continue in chat")) { attach() }.buttonStyle(.desktopFlatProminent)
            }
        }
    }

    private func attach() {
        guard let choice, !workspace.isWorking else { return }
        workspace.turnSelections[draft.id] = choice
        close()
    }
}
