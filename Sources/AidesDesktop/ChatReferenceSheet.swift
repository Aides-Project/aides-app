import AidesCore
import SwiftUI

extension Workspace {
    /// Check before offering an editor action and again at request time.
    /// Restricted drafts still show the selected items and their removal controls.
    func canStageReference(in id: UUID, message: Bool = false) -> Bool {
        let selection = turnSelections[id]
        return !hasRetiredSources(in: id) && !hasRetiredName(in: id) && !nameDrafts.contains(id) &&
            !hasChange(in: id) && selection?.acceptsIndividualReference != false &&
            (!message || selection?.selectedOnly != true)
    }
}

enum ChatReferenceLocation: Equatable {
    case transcript
    case firstMessage(created: UUID?)

    @MainActor func matches(_ chat: Chat, in workspace: Workspace) -> Bool {
        let live = workspace.state.chats.first { $0.id == chat.id }
        if let live {
            guard live.archivedAt == nil, live.areaID == chat.areaID,
                  live.projectID == chat.projectID, live.role == chat.role else { return false }
        }
        switch self {
        case .transcript:
            return live != nil && live?.modelID == chat.modelID
        case .firstMessage(let created):
            guard chat.role == .task, chat.messages.isEmpty, chat.modelID != nil,
                  workspace.pendingSubmission(in: chat.id) == nil,
                  workspace.pendingFollowUps[chat.id] == nil,
                  !workspace.state.tasks.contains(where: { $0.chatID == chat.id }) else { return false }
            guard let created else { return live == nil }
            // Options and previews name the draft's ID. Never reinterpret
            // an unrelated empty chat or a host-assigned ID as this draft.
            return created == chat.id && live?.messages.isEmpty == true && live?.modelID == nil
        }
    }
}

/// A single item chosen in the editor, on a document page, or in this transcript.
/// There is no path from this review to a different resource or a tool grant.
@MainActor
struct ChatReferenceRequest: Identifiable {
    enum Origin {
        case message(Message)
        case catalog(TurnOption, ContextOptions)
    }

    let id = UUID()
    let target: ChatTurnTarget
    let origin: Origin
    let mention: ComposerMention?
    let baseline: ChatReviewBaseline
    let location: ChatReferenceLocation

    init?(message: Message, target: ChatTurnTarget?, workspace: Workspace) {
        guard let target, target.route.kind.isLocal, ChatTurnSources.mayReference(message),
              workspace.canStageReference(in: target.chatID, message: true),
              workspace.state.chats.contains(where: {
                  $0.id == target.chatID && $0.archivedAt == nil && $0.messages.contains(message)
              }) else { return nil }
        self.target = target
        origin = .message(message)
        location = .transcript
        mention = nil
        baseline = ChatReviewBaseline(workspace.turnSelections[target.chatID])
    }

    init?(review: TurnReview, target: ChatTurnTarget?, sources: ChatTurnSources, chat: Chat, workspace: Workspace,
          location: ChatReferenceLocation = .transcript) {
        guard let target, target == sources.loaded, target.chatID == chat.id,
              location.matches(chat, in: workspace),
              let options = sources.options, review.revision == options.revision else { return nil }
        self.location = location
        let previous = workspace.turnSelections[chat.id]
        let referencingMessage = previous?.reference == review.id && review.mention == nil
        guard workspace.canStageReference(in: chat.id, message: referencingMessage) else { return nil }
        self.target = target
        baseline = ChatReviewBaseline(previous)
        mention = review.mention
        if referencingMessage {
            guard target.route.kind.isLocal,
                  let message = chat.messages.first(where: { $0.id == review.id }),
                  ChatTurnSources.mayReference(message) else { return nil }
            origin = .message(message)
        } else {
            guard let item = options.items.first(where: { $0.id == review.id }),
                  sources.reviewItem(item, mention: review.mention) == review else { return nil }
            origin = .catalog(item, options)
        }
    }

    var title: String {
        switch origin {
        case .message: L10n.text("Reference one message")
        case .catalog(let item, _): item.displayTitle
        }
    }

    func current(in workspace: Workspace, chat: Chat, model: ModelProfile?, draft: String) -> Bool {
        guard chat.id == target.chatID, chat.archivedAt == nil,
              target == ChatTurnTarget(workspace, chat: chat, model: model),
              baseline.matches(workspace.turnSelections[chat.id]),
              workspace.canStageReference(in: chat.id), mention?.isCurrent(in: draft) != false else { return false }
        guard location.matches(chat, in: workspace), target.route.modelID == chat.modelID else { return false }
        if case .message(let message) = origin {
            return workspace.state.chats.contains { $0.id == chat.id && $0.messages.contains(message) }
        }
        return true
    }

    func validCatalog(_ options: ContextOptions) -> Bool {
        guard case let .catalog(item, shown) = origin else { return true }
        return ChatReviewOptions.unchanged([item.id], from: shown, to: options)
    }

    func choice(in workspace: Workspace, options: ContextOptions, preview: String, attached: Bool) -> TurnSelection? {
        let previous = workspace.turnSelections[target.chatID]
        guard baseline.matches(previous), !workspace.isWorking, validCatalog(options),
              ModelContent.classify(preview) != .credential,
              previous?.acceptsIndividualReference != false else { return nil }
        if let previous, !target.accepts(previous, in: options) { return nil }
        var next = previous ?? target.initialSelection(options.revision)
        switch origin {
        case .message(let message):
            guard target.route.kind.isLocal, next.selectedOnly != true,
                  message.text.utf8.elementsEqual(preview.utf8),
                  ChatTurnSources.availableReference(message.id, in: workspace.state, chatID: target.chatID)
            else { return nil }
            next.reference = message.id
        case .catalog(let item, _):
            guard item.canChoose(local: target.route.kind.isLocal, preview: preview, selection: next) else { return nil }
            if item.kind == .skill {
                if let old = next.skill, old != item.id { next.remove(old) }
                next.skill = item.id
            } else if !next.documents.contains(item.id) {
                next.documents.append(item.id)
            }
            if !next.approved.contains(item.id) { next.approved.append(item.id) }
        }
        guard target.accepts(next, in: options),
              ChatTurnSources.availableReference(next.reference, in: workspace.state, chatID: target.chatID),
              WorkspaceLookup.available(next, from: target.area, in: workspace.state),
              workspace.selectedMaterialIssue(next, in: target.chatID, attached: attached) == nil else { return nil }
        return next
    }
}

struct ChatReferenceSheet: View {
    let workspace: Workspace
    let chat: Chat
    let model: ModelProfile?
    let request: ChatReferenceRequest
    let draft: String
    let attached: Bool
    let current: Bool
    let consume: (ComposerMention) -> Void
    @Environment(\.dismiss) private var dismiss
    @ViewState private var preview: String?
    @ViewState private var catalog: ContextOptions?
    @ViewState private var failed = false

    private var live: Bool {
        current && request.current(in: workspace, chat: chat, model: model, draft: draft)
    }

    private var choice: TurnSelection? {
        guard live, let catalog, let preview else { return nil }
        return request.choice(in: workspace, options: catalog, preview: preview, attached: attached)
    }

    private var actionLabel: String {
        if case .catalog(let item, _) = request.origin, item.kind == .skill,
           let previous = workspace.turnSelections[chat.id]?.skill, previous != item.id {
            return ccText("Replace skill", "替换草稿中的技能")
        }
        return ccText("Add to draft", "加入草稿")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            DesktopSectionHeader(request.title)
            if let model {
                Text(verbatim: model.kind.isLocal
                    ? model.name + ccText(" on " + ModelHost.label(workspace),
                                         "（在" + ModelHost.label(workspace) + "上运行）")
                    : ccText("Cloud recipient ", "云端接收方 ") + model.name + "\n" + workspace.state.billingLabel(for: model))
                    .desktopUIFont(.body, weight: .semibold).fixedSize(horizontal: false, vertical: true)
            }
            if !live || failed || (preview != nil && choice == nil && !workspace.isWorking) {
                Text(verbatim: ccText("This reference can’t be used with the current selection. Remove it or choose it again.",
                                      "此引用无法用于当前选择。请移除或重新选择。"))
                    .foregroundStyle(DesktopWarning()).fixedSize(horizontal: false, vertical: true)
                Spacer()
            } else if let preview {
                ScrollView {
                    Text(verbatim: preview).desktopContentFont().textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                Text(verbatim: ccText("Adding this item to the draft won’t send it. It will go to the model with this message.",
                                      "加入草稿不会发送。发送消息时，这一项会一同交给模型。"))
                    .desktopUIFont(.callout).foregroundStyle(DesktopSecondary()).fixedSize(horizontal: false, vertical: true)
            } else {
                ProgressView()
                Spacer()
            }
            SettingsActions {
                Button(L10n.text("Cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("chat-cancel-reference")
                Button(actionLabel) {
                    guard let choice else { return }
                    workspace.turnSelections[chat.id] = choice
                    if let mention = request.mention { consume(mention) }
                    dismiss()
                }
                .accessibilityIdentifier("chat-add-reference")
                .disabled(choice == nil)
            }
        }
        .padding(20).reviewSheetSize(width: 560, height: 420).privacySensitive().modalBackdropDismiss()
        .task(id: request.id) {
            guard live else { return }
            do {
                let options: ContextOptions
                if workspace.isPreview {
                    if case .catalog(_, let original) = request.origin { options = original }
                    else { options = ContextOptions(revision: 0, items: []) }
                } else {
                    options = try await workspace.authenticated().post(
                        ["context", "options"], body: OptionsRequest(chat, locale: ccText("en", "zh-Hans")))
                }
                guard !Task.isCancelled, live, request.validCatalog(options) else { failed = true; return }
                let text: String
                switch request.origin {
                case .message(let message): text = message.text
                case .catalog(let item, _):
                    if workspace.isPreview { text = item.preview }
                    else {
                        let evidence: ContextEvidence = try await workspace.authenticated().post(
                            ["context", "preview", item.id.uuidString, String(options.revision)], body: OptionsRequest(chat))
                        text = evidence.text
                    }
                }
                guard !Task.isCancelled, live, ModelContent.classify(text) != .credential else { failed = true; return }
                catalog = options
                preview = text
            } catch { if !Task.isCancelled { failed = true } }
        }
    }
}
