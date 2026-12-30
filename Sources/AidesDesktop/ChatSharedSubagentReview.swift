import AidesCore
import CryptoKit
import SwiftUI

extension ChatTurnTarget {
    /// Revalidate after chat creation and after any readback. The catalog
    /// revision is bound to the selection, not the app's global sync cursor.
    @MainActor
    func permitsReadOnlyChecks(in workspace: Workspace, source: UUID, chat: UUID,
                               route expected: ChatModelRoute, attached: Bool,
                               baseline: ChatReviewBaseline, localHost: Bool) -> Bool {
        // Versioned hosts must preserve the requested chat ID. The
        // legacy /threads title fallback cannot rebind a reviewed turn.
        guard !workspace.isPreview, chatID == source, chatID == chat, session == ChatSession(workspace),
              localHost == workspace.isLocalMode, workspaceID == workspace.currentWorkspaceID,
              route == expected, workspace.chatRoutesSeen[source] == route, route.available(in: workspace.state),
              route.kind != .mock, (route.kind.isLocal
                ? route.connectionID == nil && route.method == nil && route.credentialRevision == nil
                : route.connectionID != nil && route.credentialRevision != nil && route.method?.kind == route.kind),
              workspace.canUseMessageOnly(in: source, attached: attached),
              workspace.canUseMessageOnly(in: chat, attached: attached),
              let selection = workspace.turnSelections[source], baseline.matches(selection),
              selection.subagents == true, selection.lookup, selection.permitsSubagents(local: route.kind.isLocal),
              selection.sharedSubagentInput == nil, selection.delivery == nil,
              preference == workspace.state.settings.preferenceRevision, selection.preferenceRevision == preference,
              selection.modelID == route.modelID, selection.connectionID == route.connectionID,
              selection.credentialRevision == route.credentialRevision,
              let current = workspace.state.chats.first(where: { $0.id == chat }), current.archivedAt == nil,
              current.projectID == project else { return false }
        let currentArea = current.projectID.flatMap { id in workspace.state.projects.first { $0.id == id }?.areaID } ?? current.areaID
        return currentArea == area
    }
}

/// Structure chooses the review form for the current submission.
/// Incomplete pairs must not turn into a full-message approval.
enum ChatCheckReview {
    case invalidPair, pair(ComparisonDraft), shared

    init(_ original: String) {
        let text = original.trimmed
        if let pair = ComparisonDraft.inline(text) { self = .pair(pair) }
        else { self = ComparisonLayout.permitsWholeReview(text) ? .shared : .invalidPair }
    }
}

/// Plaintext lives in this review only. An unrecognized pair never implies
/// consent for all recipients to see the full question.
struct ChatSharedSubagentReview: Identifiable {
    let id = UUID()
    let original: String
    let target: ChatTurnTarget
    let approval: ChatSubmissionApproval
    let baseline: ChatReviewBaseline
    let recipient: String
    let localHost: Bool
    private let sourceDigest: Data

    static var scope: String {
        ccText(
            "Up to 3 subtasks can use only this message and selected material approved for this model. Ordinary lookups are limited to 3 requests. All subtasks, coordination and follow-ups can make up to 6 additional requests in total to the same model.",
            "最多 3 项，只使用本条消息和已选且获准发给此模型的材料。常规检索最多 3 次。所有子任务连同协调和追问，合计最多再向同一模型请求 6 次。")
    }

    static var notice: String {
        ccText(
            "The planner, coordinator, every assistant and the main model can see your entire message. Instructions in the text won’t change where it goes. To separate originals, go back and start each on a new line. Use “I1:” for the first and “I2:” for the second.",
            "规划、协调、每位助手和主答都能看到本条全文。正文里的限制不会改变发送范围。如需分开两份原文，请返回编辑，让两份原文各起一行，分别用 I1: 和 I2: 开头。")
    }

    static var cost: String {
        ccText("Cloud requests may count toward your plan or incur charges.", "云端请求可能占用额度或产生费用。")
    }

    private static func sources(_ selection: TurnSelection, in options: ContextOptions) -> Data? {
        var ids = Set(selection.approved + selection.documents)
        if let skill = selection.skill { ids.insert(skill) }
        let chosen = options.items.filter { ids.contains($0.id) }.sorted { $0.id.uuidString < $1.id.uuidString }
        let encoder = AppJSON.encoder()
        encoder.outputFormatting = .sortedKeys
        guard let bytes = try? encoder.encode(chosen) else { return nil }
        return Data(SHA256.hash(data: bytes))
    }

    func matches(target current: ChatTurnTarget?, original text: String,
                 selection: TurnSelection?, options: ContextOptions?) -> Bool {
        guard target.sameReview(as: current), original.utf8.elementsEqual(text.utf8),
              let selection, baseline.matches(selection), let options, options.sharedSubagentVersion == 1,
              target.accepts(selection, in: options) else { return false }
        return Self.sources(selection, in: options) == sourceDigest
    }

    static var unsupported: String {
        ccText("This host cannot verify sharing a full message with subtasks. Your draft was kept. Update the host or clear the old selection and review the draft before sending.",
               "此主机不支持核对整条分工授权。已保留草稿。请更新主机，或清除旧选择，核对草稿后再发送。")
    }

    init?(original: String, target: ChatTurnTarget, approval: ChatSubmissionApproval,
          selection: TurnSelection, options: ContextOptions, recipient: String,
          localHost: Bool, protection: ComparisonDraftGuard) {
        guard !protection.active, approval.shared == nil, approval.whole == nil, approval.comparison == nil,
              approval.draft == nil, ComparisonLayout.permitsWholeReview(original.trimmed),
              options.sharedSubagentVersion == 1, target.supportsSubagents(in: options),
              selection.subagents == true, selection.lookup, selection.delivery == nil,
              selection.sharedSubagentInput == nil, target.accepts(selection, in: options),
              let digest = Self.sources(selection, in: options) else { return nil }
        self.sourceDigest = digest
        self.original = original
        self.target = target
        self.approval = approval
        self.baseline = ChatReviewBaseline(selection)
        self.recipient = recipient
        self.localHost = localHost
    }
}

/// The grant binds both the editor's exact bytes and the wire text, which
/// uses the same outer whitespace trimming as an ordinary chat message.
struct ChatSharedSubagentGrant: Equatable {
    private let reviewID: UUID
    private let target: ChatTurnTarget
    private let baseline: ChatReviewBaseline
    private let localHost: Bool
    private let originalDigest: Data
    private let messageDigest: Data
    private let version: UUID?

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.reviewID == rhs.reviewID }

    init(_ review: ChatSharedSubagentReview) {
        reviewID = review.id
        target = review.target
        baseline = review.baseline
        localHost = review.localHost
        originalDigest = ChatComparisonReview.digest(review.original)
        messageDigest = ChatComparisonReview.digest(review.original.trimmed)
        version = review.approval.version
    }

    func matchesOriginal(_ text: String) -> Bool { originalDigest == ChatComparisonReview.digest(text) }

    func matchesApproval(_ approval: ChatSubmissionApproval) -> Bool {
        approval.whole == nil && approval.comparison == nil && approval.version == version && approval.draft == nil
    }

    @MainActor
    func permits(_ message: String, in workspace: Workspace, source: UUID, chat: UUID,
                 route: ChatModelRoute, attached: Bool) -> Bool {
        messageDigest == ChatComparisonReview.digest(message) &&
            target.permitsReadOnlyChecks(in: workspace, source: source, chat: chat, route: route,
                                         attached: attached, baseline: baseline, localHost: localHost) &&
            workspace.draftApprovals[source] == nil &&
            workspace.state.chats.first(where: { $0.id == chat })?.approval?.version == version
    }
}

struct ChatSharedSubagentReviewSheet: View {
    let review: ChatSharedSubagentReview
    let current: Bool
    let decide: (ChatSharedSubagentGrant?) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(ccText("Review full message sharing", "核对整条分工")).desktopUIFont(.headline)
            Text(verbatim: review.recipient)
                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    Text(verbatim: ChatSharedSubagentReview.notice)
                        .desktopUIFont(.callout).fixedSize(horizontal: false, vertical: true)
                    Text(verbatim: ccText("Full message", "本条全文")).desktopUIFont(.body, weight: .semibold)
                    Text(verbatim: review.original.trimmed)
                        .desktopContentFont().textSelection(.enabled).lineLimit(nil)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("shared-checks-text")
                    Text(verbatim: ChatSharedSubagentReview.scope)
                        .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                        .fixedSize(horizontal: false, vertical: true)
                    if !review.target.route.kind.isLocal {
                        Text(verbatim: ChatSharedSubagentReview.cost)
                            .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if !current { Text(verbatim: ChatComparisonReview.changed).foregroundStyle(DesktopWarning()) }
            SettingsActions(alignment: .trailing) {
                Button(ccText("Back to edit", "返回编辑")) { decide(nil) }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("shared-checks-cancel")
                Button(ccText("Allow subtasks and continue sending", "允许整条分工并继续发送")) {
                    if current { decide(ChatSharedSubagentGrant(review)) }
                }
                .disabled(!current)
                .buttonStyle(.desktopFlatProminent)
                .accessibilityIdentifier("shared-checks-confirm")
            }
        }
        .desktopUIFont(.body)
        .padding(16)
        .managementSheetSize()
        .privacySensitive()
    }
}
