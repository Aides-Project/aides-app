import AidesCore
import SwiftUI

/// The original is held only in this window. No permission survives restoration.
struct ComparisonOriginal {
    let text: String
    let withheld: [Int]
}

/// This marker belongs to the editor and survives changes of recipient,
/// selection and text. It carries no permission or original material.
struct ComparisonDraftGuard: Equatable {
    private(set) var id: UUID?
    var active: Bool { id != nil }
    mutating func protect() { if id == nil { id = UUID() } }
    private var lastDigest: Data?
    private var withheld = [Int]()

    mutating func remember(_ grant: ChatComparisonGrant) {
        lastDigest = grant.originalDigest
        withheld = grant.withheldIndices
    }

    func copy(_ text: String) -> ComparisonOriginal {
        .init(text: text, withheld: lastDigest == ChatComparisonReview.digest(text) ? withheld : [])
    }

    mutating func restore(_ original: ComparisonOriginal) {
        id = UUID()
        lastDigest = ChatComparisonReview.digest(original.text)
        withheld = original.withheld
    }

    mutating func release() { self = Self() }

    func accepts(_ approval: ChatSubmissionApproval, original: String) -> Bool {
        if let shared = approval.shared {
            return !active && shared.matchesApproval(approval) && shared.matchesOriginal(original)
        }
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
    static var wholeDraftNotice: String {
        ccText(
            "Sending the full draft will also send any text still in it that you previously kept on this Mac. Review the full text and confirm before sending.",
            "发送整稿时，草稿中原先仅留本机的内容也会一并发送。请先核对全文并确认发送。")
    }

    static var blockedNotice: String {
        ccText(
            "Not sent. Your draft is saved. Remove any selections and attachments you no longer need. Clearing selections won’t send the message.",
            "未发送，草稿已保留。请移除不需要的选择和附件。清除选择不会发送消息。") + "\n\n" + wholeDraftNotice
    }

    let id = UUID()
    let guardID: UUID
    let original: String
    let target: ChatTurnTarget
    let approval: ChatSubmissionApproval
    let baseline: ChatReviewBaseline
    let recipient: String
    let localHost: Bool
    let withheldRanges: [Range<String.Index>]
    let displayed: String

    init?(guardID: UUID?, original: String, target: ChatTurnTarget, approval: ChatSubmissionApproval,
          selection: TurnSelection?, recipient: String, localHost: Bool, previouslyWithheld: [Int] = []) {
        guard let guardID, !original.trimmed.isEmpty, approval.comparison == nil, approval.whole == nil, approval.shared == nil,
              approval.draft == nil else { return nil }
        if var remainder = selection {
            remainder.lookup = false
            guard remainder.compatibleWithMessageOnly else { return nil }
        }
        self.localHost = localHost
        self.guardID = guardID
        self.original = original
        let display = original.trimmed
        self.displayed = display
        var cursor = display.startIndex
        var ranges = [Range<String.Index>]()
        if !previouslyWithheld.isEmpty, let pair = ComparisonDraft.inline(display) {
            for (i, fragment) in pair.slots.enumerated() {
                guard let range = display.range(of: fragment, options: .literal, range: cursor..<display.endIndex) else {
                    ranges.removeAll()
                    break
                }
                if previouslyWithheld.contains(i) { ranges.append(range) }
                cursor = range.upperBound
            }
        }
        self.withheldRanges = ranges
        self.target = target
        self.approval = approval
        baseline = ChatReviewBaseline(selection)
        self.recipient = recipient
    }
}

struct ChatWholeGrant: Equatable {
    private let reviewID: UUID
    private let localHost: Bool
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
        localHost = review.localHost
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
        approval.comparison == nil && approval.shared == nil && approval.version == version && approval.draft == approvalDraft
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
              localHost == workspace.isLocalMode,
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

    private var fullText: AttributedString {
        var result = AttributedString()
        var cursor = review.displayed.startIndex
        for range in review.withheldRanges {
            result.append(AttributedString(review.displayed[cursor..<range.lowerBound]))
            var part = AttributedString(review.displayed[range])
            part.inlinePresentationIntent = .stronglyEmphasized
            part.underlineStyle = .single
            result.append(part)
            cursor = range.upperBound
        }
        result.append(AttributedString(review.displayed[cursor...]))
        return result
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(ccText("Review the full draft", "核对整份原稿")).desktopUIFont(.headline)
            Text(verbatim: review.recipient).textSelection(.enabled)
            Text(verbatim: ccText(
                "This model will receive all text below, including anything previously left out. Only this message will be used, without subtasks.",
                "该模型将收到下方全部文字，包括先前未发送的内容。仅使用本条消息，不分配子任务。"))
                .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            if !review.withheldRanges.isEmpty {
                let count = review.withheldRanges.count
                Text(verbatim: ccText(
                    count == 1 ? "The underlined part previously stayed on this Mac." : "\(count) underlined parts previously stayed on this Mac.",
                    "全文包含先前仅留本机的 \(count) 段，已加下划线。"))
                    .desktopUIFont(.callout, weight: .medium).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("comparison-whole-withheld")
            }
            ScrollView {
                Text(fullText).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if !current {
                Text(verbatim: ChatComparisonReview.changed).foregroundStyle(DesktopWarning())
            } else if checked && grant == nil {
                Text(L10n.text("This host cannot guarantee a reply limited to this message."))
                    .foregroundStyle(DesktopWarning())
            }
            SettingsActions {
                Button(ccText("Back to edit", "返回修改")) { decide(nil) }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("comparison-whole-keep")
                Button(ccText("Confirm and send full text", "确认并发送全文")) {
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
