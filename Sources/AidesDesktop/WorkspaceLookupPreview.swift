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
        case .document: ccText("Imported copy", "导入副本")
        case .file: ccText("Original file", "原始文件")
        case .external: L10n.text("Connected service")
        }
    }
}

/// Show the source's location once. The active filter is already visible
/// above the results, but the preview and composer must stand on their own.
struct WorkspaceSourceDetails {
    let location: String?
    let kind: String?
    let localOnly: Bool

    init(_ source: WorkspaceSource, in state: AppState, areaFilter: UUID? = nil,
         kindFilter: WorkspaceSourceKind? = nil) {
        let owner = source.area == nil ? L10n.text("Home") : state.areas.first { $0.id == source.area }?.name
        let project = state.projects.first { $0.id == source.project && $0.areaID == source.area }?.name
        let path = [areaFilter == nil ? owner : nil, project].compactMap { $0 }
            .filter { ModelContent.classify($0) != .credential }
        location = path.isEmpty ? nil : path.joined(separator: " › ")
        kind = source.kind == kindFilter ? nil : source.kind.lookupTitle
        localOnly = source.localOnly
    }
}

extension WorkspaceSource {
    func lookupLabel(in state: AppState, chronological: [WorkspaceSource]? = nil) -> String {
        let location = WorkspaceSourceDetails(self, in: state).location
        var title = kind.lookupTitle
        if kind == .message {
            switch messageAuthor {
            case .user: title = ccText("User message", "用户消息")
            case .assistant: title = ccText("Assistant reply", "助手回复")
            default: break
            }
            if let chronological, let index = chronological.firstIndex(of: self) {
                title = "\(index + 1)/\(chronological.count)  \(title)"
            }
        }
        if localOnly { title = "\(L10n.text("Local only"))  \(title)" }
        return location.map { "\(title) (\($0))" } ?? title
    }
}

struct WorkspaceSourceCaption: View {
    let details: WorkspaceSourceDetails
    var readOnly = false

    var body: some View {
        if details.kind != nil || details.location != nil || details.localOnly || readOnly {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) { fields }.fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .leading, spacing: 3) { fields }
            }.desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
        }
    }

    @ViewBuilder private var fields: some View {
        if let location = details.location { Text(verbatim: location) }
        if let kind = details.kind { Text(verbatim: kind) }
        if readOnly { Text(L10n.text("Read-only")) }
        if details.localOnly { Label(L10n.text("Local only"), systemImage: "lock") }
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
                actions()
                Text(verbatim: text).desktopContentFont().textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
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
    let chronological: [WorkspaceSource]?
    let remove: () -> Void
    @ViewState private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if source.kind == .message {
                Text(verbatim: source.lookupLabel(in: workspace.state, chronological: chronological)).desktopUIFont(.callout)
            } else {
                WorkspaceSourceCaption(details: .init(source, in: workspace.state), readOnly: true)
            }
            if let targetID {
                let targets = WorkspaceLookup.destinations(for: source, from: chat.areaID, in: workspace.state)
                if let destination = targets.first(where: { $0.id == targetID }) {
                    Label(WorkspaceLookup.destinationTitle(destination, in: targets), systemImage: "arrow.right")
                } else {
                    Text(ccText("The selected chat is unavailable.", "所选对话已不可用。"))
                        .foregroundStyle(DesktopWarning())
                }
            }
            ViewThatFits(in: .horizontal) {
                HStack { referenceActions }.fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .leading) { referenceActions }
            }
            if expanded {
                WorkspaceLookupPreview(workspace: workspace, source: source, chat: chat) { EmptyView() }
            }
        }.buttonStyle(.desktopFlat)
    }

    @ViewBuilder private var referenceActions: some View {
        Button(L10n.text(expanded ? "Hide content" : "Review content")) { expanded.toggle() }
        Button(L10n.text("Remove workspace reference"), action: remove)
    }
}

extension WorkspaceLookup {
    static func destinationTitle(_ item: Chat, in chats: [Chat]) -> String {
        let title = chatTitle(item)
        guard chats.contains(where: {
            $0.id != item.id && chatTitle($0).caseInsensitiveCompare(title) == .orderedSame
        }) else { return title }
        return "\(title) (\(item.id.uuidString.prefix(8)))"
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
    let backToResults: () -> Void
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
                    let link = HandoffNotice.Destination(chat: owner, message: source.id)
                    if source.kind == .message, let messageNavigation,
                       ChatMessageNavigation.resolve(link, in: workspace.state) != nil {
                        messageNavigation.open(link)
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
                    if source.kind == .message, let prior = workspace.turnSelections[draft.id]?.workspaceSources,
                       prior.count >= WorkspaceLookup.maximumSources {
                        Text(ccText("You’ve selected 8 messages. Remove one in the chat to choose another.",
                                    "已选 8 条消息。请在对话中移除一条后再选。"))
                    } else {
                        Text(L10n.text("Clear this workspace reference and search again."))
                    }
                } else {
                    VStack(alignment: .leading, spacing: 4) {
                        Label(draft.title.trimmed.isEmpty ? L10n.text("New Chat") : chatTitle(draft),
                              systemImage: "bubble.left")
                        Label(model.localPickerName, systemImage: target.route.kind.isLocal ? "desktopcomputer" : "cloud")
                        if !target.route.kind.isLocal {
                            Text(verbatim: workspace.state.billingLabel(for: model))
                            Text(ccText("Sending may share this reference with the cloud model.",
                                        "发送消息时，云端模型可能收到此引用的内容。"))
                        }
                    }.desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                    if requesting {
                        requestControls(target)
                    } else {
                        if source.kind == .message, let picks = choice?.workspaceSources {
                            let selected = workspace.turnSelections[draft.id]?.workspaceSources?.contains(source) == true
                            let ordered = WorkspaceMessageOrder.resolve(picks, in: workspace.state)
                            Text(verbatim: source.lookupLabel(in: workspace.state, chronological: ordered))
                                .desktopUIFont(.callout)
                            if ordered != nil {
                                Text(ccText("Numbered in original chat order.", "按原对话中的先后顺序编号。"))
                                    .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                            }
                            if selected {
                                Text(ccText("Already selected for this turn.", "本次已选用这条消息。"))
                                Button(L10n.text("Done"), action: close)
                            } else {
                                referenceButton
                                if picks.count < WorkspaceLookup.maximumSources {
                                    Button(ccText("Add and keep selecting", "加入并继续选择")) {
                                        attach(keepingOpen: true)
                                    }.accessibilityIdentifier("workspace-reference-next")
                                }
                            }
                            Text(ccText("Choose up to 8 messages from one chat for this turn. Long messages may be excerpted.",
                                        "本次可从同一对话选用最多 8 条消息。较长的消息可能只使用节选。"))
                                .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                        } else {
                            referenceButton
                        }
                        if WorkspaceLookup.canRequest(source, from: target.area) {
                            Button(L10n.text("Request a change…")) { requesting = true }
                                .accessibilityIdentifier("workspace-request")
                        }
                    }
                }
            } else {
                Text(L10n.text("Choose a model before sending"))
            }
            Divider()
        }.buttonStyle(.desktopFlat).disabled(workspace.isWorking)
    }

    private func requestControls(_ target: ChatTurnTarget) -> some View {
        let chats = WorkspaceLookup.destinations(for: source, from: target.area, in: workspace.state)
        let targets = chats.map { item in
            DesktopOption<UUID?>(item.id, WorkspaceLookup.destinationTitle(item, in: chats))
        }
        return VStack(alignment: .leading, spacing: 8) {
            DesktopPicker(L10n.text("Destination chat"), selection: $destination,
                          options: [DesktopOption<UUID?>(nil, L10n.text("From other Areas"))] + targets)
                .accessibilityIdentifier("workspace-request-target")
            Text(L10n.text("Describe the change in your message. The owning Area handles the request and any approvals."))
                .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            ViewThatFits(in: .horizontal) {
                HStack { requestActions }.fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .leading) { requestActions }
            }
        }
    }

    @ViewBuilder private var requestActions: some View {
        Button(L10n.text("Cancel")) { destination = nil; requesting = false }
        Button(L10n.text("Continue in chat")) { attach() }.buttonStyle(.desktopFlatProminent)
    }

    private var referenceButton: some View {
        Button(L10n.text("Reference in current chat")) { attach() }
            .buttonStyle(.desktopFlatProminent)
            .accessibilityIdentifier("workspace-reference")
    }

    private func attach(keepingOpen: Bool = false) {
        guard let choice, !workspace.isWorking else { return }
        workspace.turnSelections[draft.id] = choice
        if keepingOpen { backToResults() } else { close() }
    }
}
