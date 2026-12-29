import AidesCore
import SwiftUI

/// This marker belongs to the editor and survives changes of recipient,
/// selection and text. It carries no permission or original material.
struct ComparisonDraftGuard: Equatable {
    private(set) var id: UUID?
    var active: Bool { id != nil }
    mutating func protect() { if id == nil { id = UUID() } }
    mutating func release() { id = nil }

    func accepts(_ approval: ChatSubmissionApproval, original: String) -> Bool {
        if let whole = approval.whole {
            return approval.comparison == nil && id == whole.guardID && whole.matchesOriginal(original)
        }
        if let scoped = approval.comparison { return active && scoped.matchesOriginal(original) }
        return !active
    }
}

/// A full draft can be sent only via the existing message-only route. This
/// sheet owns the plaintext. The approval contains equality checks only.
struct ChatWholeReview: Identifiable {
    let id = UUID()
    let guardID: UUID
    let original: String
    let target: ChatTurnTarget
    let approval: ChatSubmissionApproval
    let baseline: ChatReviewBaseline
    let recipient: String

    init?(guardID: UUID?, original: String, target: ChatTurnTarget, approval: ChatSubmissionApproval,
          selection: TurnSelection?, recipient: String, localHost: Bool) {
        guard let guardID, !original.trimmed.isEmpty, approval.comparison == nil, approval.whole == nil,
              approval.draft == nil,
              (target.route.kind.isLocal && localHost) || !CloudDeliveryRestriction.applies(to: original) else { return nil }
        if var remainder = selection {
            remainder.lookup = false
            guard remainder.compatibleWithMessageOnly else { return nil }
        }
        self.guardID = guardID
        self.original = original
        self.target = target
        self.approval = approval
        baseline = ChatReviewBaseline(selection)
        self.recipient = recipient
    }
}

struct ChatWholeGrant: Equatable {
    private let reviewID: UUID
    let guardID: UUID
    private let target: ChatTurnTarget
    private let baseline: ChatReviewBaseline
    private let originalDigest: Data
    private let messageDigest: Data
    private let version: UUID?
    private let approvalDraft: ApprovalMode?
    let choice: TurnSelection

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.reviewID == rhs.reviewID }

    init?(_ review: ChatWholeReview, options: ContextOptions) {
        let selection = review.target.messageOnlySelection(options.revision)
        guard options.supportsMessageOnly == true, review.target.accepts(selection, in: options) else { return nil }
        reviewID = review.id
        guardID = review.guardID
        target = review.target
        baseline = review.baseline
        version = review.approval.version
        approvalDraft = review.approval.draft
        originalDigest = ChatComparisonReview.digest(review.original)
        messageDigest = ChatComparisonReview.digest(review.original.trimmed)
        choice = selection
    }

    func matchesOriginal(_ text: String) -> Bool { originalDigest == ChatComparisonReview.digest(text) }

    func matchesApproval(_ approval: ChatSubmissionApproval) -> Bool {
        approval.comparison == nil && approval.version == version && approval.draft == approvalDraft
    }

    @MainActor func permits(_ text: String, workspace: Workspace, source: UUID, chat: UUID,
                            route: ChatModelRoute, attached: Bool) -> Bool {
        guard source == target.chatID, route == target.route, route.available(in: workspace.state),
              workspace.chatRoutesSeen[source] == route, target.session == ChatSession(workspace),
              workspace.currentWorkspaceID == target.workspaceID, !workspace.isPreview,
              workspace.state.settings.preferenceRevision == target.preference,
              baseline.matches(workspace.turnSelections[source]),
              workspace.canUseMessageOnly(in: source, attached: attached),
              workspace.canUseMessageOnly(in: chat, attached: attached),
              messageDigest == ChatComparisonReview.digest(text),
              (route.kind.isLocal && workspace.isLocalMode) || !CloudDeliveryRestriction.applies(to: text),
              let room = workspace.state.chats.first(where: { $0.id == chat }),
              room.projectID == target.project, room.archivedAt == nil else { return false }
        let area = room.projectID.flatMap { id in workspace.state.projects.first { $0.id == id }?.areaID } ?? room.areaID
        return area == target.area
    }
}

struct ChatWholeReviewSheet: View {
    let review: ChatWholeReview
    let current: Bool
    let load: () async throws -> ContextOptions
    let decide: (ChatWholeGrant?) -> Void
    @ViewState private var grant: ChatWholeGrant?
    @ViewState private var checked = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(ccText("Review the full draft", "核对整份原稿")).desktopUIFont(.headline)
            Text(verbatim: review.recipient).textSelection(.enabled)
            Text(verbatim: ccText(
                "This model will receive all text below, including anything previously left out. Only this message will be used, without subtasks.",
                "该模型将收到下方全部文字，包括先前未发送的内容。仅使用本条消息，不分配子任务。"))
                .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            ScrollView {
                Text(verbatim: review.original.trimmed).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if !current {
                Text(verbatim: ChatComparisonReview.changed).foregroundStyle(DesktopWarning())
            } else if checked && grant == nil {
                Text(L10n.text("This host cannot guarantee a reply limited to this message."))
                    .foregroundStyle(DesktopWarning())
            }
            SettingsActions {
                Button(ccText("Keep draft", "保留草稿")) { decide(nil) }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("comparison-whole-keep")
                Button(ccText("Send full draft once", "本次发送整稿")) {
                    if current, let grant { decide(grant) }
                }
                .disabled(!current || grant == nil)
                .buttonStyle(.desktopFlatProminent)
                .accessibilityIdentifier("comparison-whole-confirm")
            }
        }
        .desktopUIFont(.body)
        .padding(16)
        .managementSheetSize()
        .privacySensitive()
        .task(id: review.id) {
            guard current else { return }
            if let options = try? await load(), !Task.isCancelled {
                grant = ChatWholeGrant(review, options: options)
            }
            checked = true
        }
    }
}
