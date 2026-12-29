import AidesCore
import CryptoKit
import SwiftUI

extension TurnSelection {
    /// The lookup switch is required for the one-turn subtask grant.
    /// Comparison requests themselves have no operation or additional sources.
    var isolatedComparison: Bool {
        guard delivery == nil, sharedSubagentInput == nil, lookup, subagents == true, permitsSubagents(local: false) else { return false }
        var sources = self
        sources.lookup = false
        sources.subagents = nil
        return sources.compatibleWithMessageOnly
    }
}

/// Editor state only. Never put this draft in a selection or retry record.
struct ChatComparisonReview: Identifiable {
    let id = UUID()
    let draft: ComparisonDraft
    let target: ChatTurnTarget
    let approval: ChatSubmissionApproval
    let recipient: String
    var supportsSeparateChecks = false
    let selection: ChatReviewBaseline
    let originalDigest: Data
    var localHost = false

    static func supported(by options: ContextOptions?, separate: Bool = false) -> Bool {
        options?.comparisonVersion == ComparisonDelivery.reviewVersion &&
            (!separate || options?.supportsSeparateChecks == true)
    }

    static var changed: String {
        ccText("Your draft was kept. Review the materials, recipient and permissions again.",
               "已保留草稿，请重新核对材料、接收方和授权。")
    }

    static var unsupported: String {
        ccText("This host cannot send the materials separately. Your draft was kept. Update the host or review your choices.",
               "此主机不支持分开发送材料。已保留草稿，请更新主机或调整选择。")
    }

    static func digest(_ text: String) -> Data { Data(SHA256.hash(data: Data(text.utf8))) }
}

/// Only the approved projection and a local equality check cross the
/// first-message creation boundary. This value is never encoded as a unit.
struct ChatComparisonGrant: Equatable {
    private let reviewID: UUID
    private let localHost: Bool
    private let target: ChatTurnTarget
    private let baseline: ChatReviewBaseline
    private let version: UUID?
    private let draftApproval: ApprovalMode?
    let originalDigest: Data
    let delivery: ComparisonDelivery
    let withheldIndices: [Int]
    var hasWithheld: Bool { !withheldIndices.isEmpty }
    var text: String { delivery.question(for: .answer) }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.reviewID == rhs.reviewID && lhs.delivery == rhs.delivery
    }

    init?(_ review: ChatComparisonReview, edited: ComparisonDraft) {
        guard review.draft.mode == .inline, edited.mode == .inline,
              review.approval.comparison == nil, review.approval.whole == nil, review.approval.shared == nil,
              review.approval.version == nil, review.approval.draft == nil,
              edited.block == nil,
              review.target.permitsOriginal(review.draft.question, localHost: review.localHost),
              edited.question.utf8.elementsEqual(review.draft.question.utf8),
              edited.originals.elementsEqual(review.draft.originals, by: { $0.utf8.elementsEqual($1.utf8) }),
              let result = edited.delivery, result.hasCopyReview,
              !result.separateChecks || review.supportsSeparateChecks else { return nil }
        reviewID = review.id
        localHost = review.localHost
        version = review.approval.version
        draftApproval = review.approval.draft
        target = review.target
        baseline = review.selection
        originalDigest = review.originalDigest
        delivery = result
        withheldIndices = edited.choices.indices.filter { edited.choices[$0] == .withheld }
    }

    func matchesApproval(_ approval: ChatSubmissionApproval) -> Bool {
        approval.shared == nil && approval.whole == nil && version == approval.version && draftApproval == approval.draft
    }

    func matchesOriginal(_ text: String) -> Bool {
        target.permitsOriginal(text, localHost: localHost) && originalDigest == ChatComparisonReview.digest(text)
    }

    @MainActor
    func permits(_ message: String, in workspace: Workspace, source: UUID, chat: UUID,
                 route: ChatModelRoute, attached: Bool) -> Bool {
        target.permitsReadOnlyChecks(in: workspace, source: source, chat: chat, route: route,
                                     attached: attached, baseline: baseline, localHost: localHost) &&
            workspace.turnSelections[source]?.isolatedComparison == true &&
            message.utf8.elementsEqual(text.utf8) && !message.trimmed.isEmpty
    }
}

struct ChatComparisonReviewSheet: View {
    let review: ChatComparisonReview
    let current: Bool
    let decide: (ChatComparisonGrant?) -> Void
    @ViewState private var draft: ComparisonDraft
    @ViewState private var reviewedContinuations = false
    @ViewState private var locateCopies = 0

    init(review: ChatComparisonReview, current: Bool, decide: @escaping (ChatComparisonGrant?) -> Void) {
        self.review = review
        self.current = current
        self.decide = decide
        _draft = ViewState(initialValue: review.draft)
    }

    private var requestSummary: String {
        let count = draft.separateChecks ? ccText(
            "3 requests, or 4 if coordination is needed while one check is pending.",
            "正常完成共 3 次请求。如需协调等待中的另一项，共 4 次。") : ccText(
            "2 requests if the main model works alone, or up to 5 in total with two subtasks.",
            "由主模型独立完成时共请求 2 次，分给两项子任务时合计最多 5 次。")
        let cost = review.target.route.kind.isLocal ? "" : ccText(
            " Requests to this cloud model may count toward your plan or incur charges.",
            "请求同一云端模型可能占用额度或产生费用。")
        return count + cost + ccText(" No other sources will be queried.", "本次不检索其他来源。")
    }

    var body: some View {
        let multiline = draft.originals.contains { $0.contains(where: \.isNewline) }
        let ready = (!multiline || reviewedContinuations) && ChatComparisonGrant(review, edited: draft) != nil
        return VStack(alignment: .leading, spacing: 12) {
            Text(ccText("Review what each subtask receives", "核对每项子任务收到的内容"))
                .desktopUIFont(.headline)
            Text(verbatim: ccText("Recipient ", "接收方 ") + review.recipient)
                .fixedSize(horizontal: false, vertical: true)
            ScrollViewReader { reader in
              ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    Text(verbatim: requestSummary)
                        .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                    ForEach(draft.originals.indices, id: \.self) { index in
                        let name = "I\(index + 1)"
                        Text(verbatim: ccText("\(name) assistant and main", "\(name) 助手和主答"))
                            .desktopUIFont(.body, weight: .medium)
                        Text(verbatim: draft.originals[index])
                            .desktopContentFont()
                            .textSelection(.enabled)
                            .lineLimit(nil)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("comparison-original-\(name)")
                    }
                    if multiline {
                        Text(verbatim: ccText(
                            "These originals include extra lines. To choose who gets a note, cancel and move it above both originals.",
                            "原文包含续行。要为某段附注另选接收方，请取消，将附注移到两份原文之前。"))
                            .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                            .fixedSize(horizontal: false, vertical: true)
                        Toggle(ccText("Include every line shown in both originals", "两份原文都按以上范围发送，含全部续行"),
                               isOn: $reviewedContinuations)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("comparison-check-lines")
                    }
                    ComparisonScopeEditor(draft: $draft, supportsSeparateChecks: review.supportsSeparateChecks)
                    if draft.hasWithheld {
                        Text(verbatim: ccText("The original draft will stay in this window on this Mac.",
                                              "原稿将留在本机的此窗口中。"))
                            .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .environment(\.comparisonCopyFocus, locateCopies)
              }
              .onChange(of: locateCopies) { _, _ in
                  reader.scrollTo(ComparisonCopyLocation.anchor, anchor: .center)
              }
            }
            if !current {
                Text(verbatim: ChatComparisonReview.changed).foregroundStyle(DesktopWarning())
            } else if draft.block != nil {
                Text(verbatim: ccText("Go back and review the question and both originals.",
                                      "请返回核对问题和两份原文。"))
                    .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
                    .fixedSize(horizontal: false, vertical: true)
            } else if draft.requiresWithholding && draft.choices.contains(nil) {
                Text(verbatim: ccText("Choose originals only or return to edit.", "请选择仅核对原文，或返回编辑。"))
                    .desktopUIFont(.callout).fixedSize(horizontal: false, vertical: true)
            } else if draft.disclosureConflict, let copy = draft.otherCopies.first {
                Text(verbatim: draft.copyNotice(copy, blocked: true))
                    .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
                    .fixedSize(horizontal: false, vertical: true)
            } else if draft.choices.contains(nil) {
                let remaining = draft.choices.filter { $0 == nil }.count
                Text(verbatim: ccText("Choose recipients for \(remaining) more.", "还有 \(remaining) 段待选择"))
                    .desktopUIFont(.callout)
            } else if draft.requiresCopyReview && !draft.copiesApproved && draft.previewDelivery != nil {
                ComparisonCopyLocation(request: $locateCopies)
            } else if ready {
                Text(verbatim: draft.reviewedSummary)
                    .desktopUIFont(.callout, weight: .medium)
                    .fixedSize(horizontal: false, vertical: true)
            } else if multiline && !reviewedContinuations {
                Text(verbatim: ccText("Review all lines of both originals first.", "请先确认两份原文的全部续行。"))
                    .desktopUIFont(.callout)
            } else if draft.block == nil {
                Text(verbatim: ccText("These materials cannot be sent as selected. Cancel to adjust the draft.",
                                      "当前材料无法按此范围发送。请取消并调整原稿。"))
                    .foregroundStyle(DesktopWarning())
            }
            HStack {
                Spacer()
                Button(L10n.text("Cancel")) { decide(nil) }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("comparison-cancel")
                Button(L10n.text("Send Once")) {
                    guard current, ready, let grant = ChatComparisonGrant(review, edited: draft) else { return }
                    decide(grant)
                }
                .buttonStyle(.desktopFlatProminent)
                .disabled(!current || !ready)
                .accessibilityIdentifier("comparison-send-once")
            }
        }
        .desktopUIFont(.body)
        .padding(16)
        .managementSheetSize()
        .privacySensitive()
    }
}
