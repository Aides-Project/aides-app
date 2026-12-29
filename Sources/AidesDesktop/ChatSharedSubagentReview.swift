import AidesCore
import CryptoKit
import SwiftUI

extension ChatTurnTarget {
    // A local provider on a paired host is still off this Mac.
    func permitsOriginal(_ original: String, localHost: Bool) -> Bool {
        !CloudDeliveryRestriction.preventsSubmission(of: original, to: route.kind, localHost: localHost)
    }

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

/// A refusal in the user's question always precedes choosing a sharing
/// method. Material inside a recognized original cannot select a method.
enum ChatCheckReview {
    case direct, pair(ComparisonDraft), shared

    init(_ original: String) {
        let pair = ComparisonDraft.inline(original.trimmed)
        if let pair, pair.requiresWithholding || pair.block == .recipient { self = .pair(pair) }
        else if ComparisonIntent.decision(pair?.question ?? original) == .decline { self = .direct }
        else if let pair { self = .pair(pair) }
        else { self = .shared }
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
    fileprivate let sourceDigest: Data

    static var allowLabel: String {
        ccText("Allow full-message sharing", "仅本次允许按整条分工")
    }

    static var notice: String {
        ccText(
            "We couldn’t identify two separate originals. When you send this message, the planner, coordinator, every assistant and the main model can see this entire message. To keep the originals separate, go back and give each a heading.",
            "未识别出两份原文。继续按整条分工时，规划、协调、每位助手和主答都能看到本条全文。如需分开，请返回编辑，给两份原文分别加标题。")
    }

    static var cost: String {
        ccText("Cloud requests may count toward your plan or incur charges.", "云端请求可能占用额度或产生费用。")
    }

    fileprivate static func sources(_ selection: TurnSelection, in options: ContextOptions) -> Data? {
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
        ccText("This host cannot verify sharing a full message with subtasks. Your draft was kept. Update the host or turn off subtasks.",
               "此主机不支持核对整条分工授权。已保留草稿，请更新主机或关闭子任务。")
    }

    init?(original: String, target: ChatTurnTarget, approval: ChatSubmissionApproval,
          selection: TurnSelection, options: ContextOptions, recipient: String,
          localHost: Bool, protection: ComparisonDraftGuard) {
        guard !protection.active, approval.shared == nil, approval.whole == nil, approval.comparison == nil,
              approval.draft == nil, !original.trimmed.isEmpty, ComparisonDraft.inline(original.trimmed) == nil,
              !ComparisonIntent.declined(original), !ModelInputAudience.isRestricted(original),
              target.permitsOriginal(original, localHost: localHost),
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

/// Owned by one composer, only between the explicit picker action and
/// the next send attempt. Neither the draft nor a wire grant is retained.
struct ChatInlineSubagentChoice {
    private struct Stamp {
        let target: ChatTurnTarget
        let localHost: Bool
        let baseline: ChatReviewBaseline
        let version: UUID?
        let text, recipient, sources: Data

        init(_ review: ChatSharedSubagentReview) {
            target = review.target
            localHost = review.localHost
            baseline = review.baseline
            version = review.approval.version
            text = ChatComparisonReview.digest(review.original)
            recipient = ChatComparisonReview.digest(review.recipient)
            sources = review.sourceDigest
        }

        func matches(_ review: ChatSharedSubagentReview) -> Bool {
            target.sameReview(as: review.target) && localHost == review.localHost &&
                version == review.approval.version && baseline == review.baseline &&
                text == ChatComparisonReview.digest(review.original) &&
                recipient == ChatComparisonReview.digest(review.recipient) && sources == review.sourceDigest
        }
    }

    private var stamp: Stamp?
    var active: Bool { stamp != nil }
    mutating func clear() { stamp = nil }

    mutating func confirm(_ displayed: ChatSharedSubagentReview, current: ChatSharedSubagentReview?) {
        let shown = Stamp(displayed)
        stamp = current.map { shown.matches($0) } == true ? shown : nil
    }

    func stillValid(target: ChatTurnTarget?, localHost: Bool, original: String, recipient: String,
                    approval: ChatSubmissionApproval, selection: TurnSelection?, options: ContextOptions?) -> Bool {
        guard let stamp, stamp.target.sameReview(as: target), localHost == stamp.localHost,
              stamp.version == approval.version, approval.draft == nil,
              stamp.text == ChatComparisonReview.digest(original),
              stamp.recipient == ChatComparisonReview.digest(recipient),
              let selection, stamp.baseline.matches(selection) else { return false }
        // The toolbar briefly clears its catalog while refreshing. Send
        // still requires a fresh, complete review with the reloaded options.
        guard let options else { return true }
        return stamp.target.accepts(selection, in: options) &&
            stamp.sources == ChatSharedSubagentReview.sources(selection, in: options)
    }

    mutating func take(_ current: ChatSharedSubagentReview) -> ChatSharedSubagentGrant? {
        defer { clear() }
        guard stamp?.matches(current) == true else { return nil }
        return ChatSharedSubagentGrant(current)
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
                    Text(verbatim: ChatSubagentConsent.scope)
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
