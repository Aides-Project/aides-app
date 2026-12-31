import AidesCore
import SwiftUI

/// Never store the extra lookup/split choice in the editor. Other windows,
/// ordinary Send and later messages must keep seeing the unmodified selection.
struct ChatTeamChoice {
    let baseline: ChatReviewBaseline
    let selection: TurnSelection
    private let lastMessage: UUID?
    private let opening: Bool

    init?(target: ChatTurnTarget, previous: TurnSelection?, chat: Chat, options: ContextOptions,
          location: ChatReferenceLocation = .transcript) {
        guard chat.role == .task, chat.id == target.chatID, chat.modelID == target.route.modelID,
              previous?.subagents == nil, previous?.isEditableSubagentSelection != false,
              previous.map({ target.accepts($0, in: options) }) != false else { return nil }
        var selected = previous ?? target.initialSelection(options.revision)
        selected.lookup = true
        selected.subagents = true
        guard target.accepts(selected, in: options, continuing: true) else { return nil }
        baseline = ChatReviewBaseline(previous)
        selection = selected
        lastMessage = chat.messages.last?.id
        if case .firstMessage = location { opening = true } else { opening = false }
    }

    func matches(_ chat: Chat) -> Bool {
        chat.role == .task && chat.messages.last?.id == lastMessage &&
            (chat.modelID == selection.modelID || (opening && chat.modelID == nil && chat.messages.isEmpty))
    }
}

extension ChatSubmissionApproval {
    var reviewedSelection: TurnSelection? {
        whole?.choice ?? shared?.reviewedSelection ?? comparison?.reviewedSelection
    }
}

/// The plus-menu action requests a review, never a send. The only host call
/// before consent is for catalog metadata, with no message or attachment.
struct ChatTeamRequest: Identifiable {
    let id = UUID()
    let target: ChatTurnTarget
    let original: String
    let recipient: String
    let approval: ChatSubmissionApproval
    let location: ChatReferenceLocation
    let protection: ComparisonDraftGuard
    let localHost: Bool
    let previous: TurnSelection?
    var shown: ContextOptions?

    enum Review {
        case shared(ChatSharedSubagentReview)
        case comparison(ChatComparisonReview)
        case unavailable(String)
    }

    /// An eligible subset can change without moving the catalog cursor.
    /// Names, versions and eligibility must match the user's prior preview.
    func matchesSources(_ options: ContextOptions?) -> Bool {
        guard let previous else { return true }
        var ids = Set(previous.approved + previous.documents)
        if let skill = previous.skill { ids.insert(skill) }
        guard !ids.isEmpty else { return true }
        guard let shown, let options else { return false }
        return ChatReviewOptions.unchanged(ids, from: shown, to: options)
    }

    @MainActor func current(in workspace: Workspace, chat: Chat, target current: ChatTurnTarget?,
                            text: String, guardState: ComparisonDraftGuard, attached: Bool) -> Bool {
        workspace.acceptsCurrentInput && !workspace.isPreview && localHost == workspace.isLocalMode &&
            target == current && target.chatID == chat.id && target.route.modelID == chat.modelID &&
            workspace.chatRoutesSeen[chat.id] == target.route && location.matches(chat, in: workspace) &&
            approval == workspace.submissionApproval(for: chat) && protection == guardState &&
            original.utf8.elementsEqual(text.utf8) && workspace.canUseMessageOnly(in: chat.id, attached: attached) &&
            !workspace.hasChange(in: chat.id) && !workspace.hasRetiredName(in: chat.id) &&
            !workspace.hasRetiredSources(in: chat.id) && ChatReviewBaseline(previous).matches(workspace.turnSelections[chat.id])
    }

    func review(chat: Chat, options: ContextOptions) -> Review {
        guard target.supportsSubagents(in: options, continuing: true) else {
            return .unavailable(ccText(
                "Draft kept. This host can’t verify read-only subtasks for this message. Update the host and try again.",
                "草稿已保留。当前主机不支持核对本次只读分工，请更新主机后重试。"))
        }
        guard matchesSources(options) else { return .unavailable(ChatComparisonReview.changed) }
        guard !original.trimmed.isEmpty, approval.changeChoice == nil, approval.draft == nil,
              approval.shared == nil, approval.comparison == nil, approval.whole == nil,
              let team = ChatTeamChoice(target: target, previous: previous, chat: chat, options: options, location: location)
        else { return .unavailable(Self.incompatible) }
        switch ChatCheckReview(original) {
        case .invalidPair:
            return .unavailable(Self.invalidPair)
        case .pair(let pair):
            guard protection.active, approval.version == nil, team.selection.isolatedComparison else {
                return .unavailable(Self.incompatible)
            }
            guard ChatComparisonReview.supported(by: options) else {
                return .unavailable(ChatComparisonReview.unsupported)
            }
            return .comparison(ChatComparisonReview(
                draft: pair, target: target, approval: approval, recipient: recipient,
                supportsSeparateChecks: options.supportsSeparateChecks == true,
                selection: ChatReviewBaseline(team.selection), originalDigest: ChatComparisonReview.digest(original),
                localHost: localHost, team: team))
        case .shared:
            guard let review = ChatSharedSubagentReview(
                original: original, target: target, approval: approval, selection: team.selection,
                options: options, recipient: recipient, localHost: localHost, protection: protection, team: team)
            else { return .unavailable(Self.incompatible) }
            return .shared(review)
        }
    }

    static var invalidPair: String {
        ccText("Draft kept. Start the originals on separate lines with I1: and I2: and include text after each label.",
               "草稿已保留。请让两份原文各起一行，分别以 I1: 和 I2: 开头。两个标记后都要有正文。")
    }

    static var incompatible: String {
        ccText("Draft kept. Review this message separately from incompatible sources, attachments and actions.",
               "草稿已保留。请将本次分工与不兼容的来源、附件和操作分开核对。")
    }
}

struct ChatTeamReviewSheet: View {
    let request: ChatTeamRequest
    let chat: Chat
    let current: Bool
    let load: @MainActor () async throws -> ContextOptions
    let decide: (ChatSubmissionApproval?) -> Void
    @ViewState private var review: ChatTeamRequest.Review?

    var body: some View {
        Group {
            switch review {
            case .shared(let value):
                ChatSharedSubagentReviewSheet(review: value, current: current) { grant in
                    guard let grant else { decide(nil); return }
                    var result = request.approval
                    result.shared = grant
                    decide(result)
                }
            case .comparison(let value):
                ChatComparisonReviewSheet(review: value, current: current) { grant in
                    guard let grant else { decide(nil); return }
                    var result = request.approval
                    result.comparison = grant
                    decide(result)
                }
            case .unavailable(let notice):
                message(notice)
            case nil:
                message(nil)
            }
        }
        .task(id: request.id) {
            guard review == nil else { return }
            guard current else { review = .unavailable(ChatComparisonReview.changed); return }
            do {
                let options = try await load()
                guard !Task.isCancelled else { return }
                review = request.review(chat: chat, options: options)
            } catch {
                guard !Task.isCancelled else { return }
                review = .unavailable(ccText(
                    "Couldn’t verify the host or materials. Your draft was kept. Reconnect and try again.",
                    "无法核对主机或材料。草稿已保留，请重新连接后再试。"))
            }
        }
    }

    private func message(_ notice: String?) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            if let notice {
                Text(verbatim: notice).fixedSize(horizontal: false, vertical: true)
            } else {
                ProgressView(ccText("Checking the host and materials…", "正在核对主机和材料…"))
            }
            Button(ccText("Back to edit", "返回编辑")) { decide(nil) }
                .keyboardShortcut(.cancelAction)
        }
        .desktopUIFont(.body)
        .padding(18)
        .managementSheetSize()
    }
}
