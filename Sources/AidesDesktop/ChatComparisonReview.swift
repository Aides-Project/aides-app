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
    var team: ChatTeamChoice? = nil

    static func supported(by options: ContextOptions?, separate: Bool = false) -> Bool {
        options?.comparisonVersion == ComparisonDelivery.reviewVersion &&
            (!separate || options?.supportsSeparateChecks == true)
    }

    static var changed: String {
        L10n.text("Your draft was kept. Review the materials, recipient and permissions again.")
    }

    static var unsupported: String {
        L10n.text("This host cannot send the materials separately. Your draft was kept. Update the host or review your choices.")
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
    private let team: ChatTeamChoice?
    var reviewedSelection: TurnSelection? { team?.selection }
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
              review.team.map({ $0.selection.isolatedComparison && review.selection.matches($0.selection) }) != false,
              review.approval.comparison == nil, review.approval.whole == nil, review.approval.shared == nil,
              review.approval.version == nil, review.approval.draft == nil,
              edited.question.utf8.elementsEqual(review.draft.question.utf8),
              edited.originals.elementsEqual(review.draft.originals, by: { $0.utf8.elementsEqual($1.utf8) }),
              let result = edited.delivery, result.hasCopyReview,
              !result.separateChecks || review.supportsSeparateChecks else { return nil }
        reviewID = review.id
        team = review.team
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
        originalDigest == ChatComparisonReview.digest(text)
    }

    @MainActor
    func permits(_ message: String, in workspace: Workspace, source: UUID, chat: UUID,
                 route: ChatModelRoute, attached: Bool) -> Bool {
        target.permitsReadOnlyChecks(in: workspace, source: source, chat: chat, route: route,
                                     attached: attached, baseline: baseline, localHost: localHost, team: team) &&
            (reviewedSelection ?? workspace.turnSelections[source])?.isolatedComparison == true &&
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
        let count = draft.separateChecks ? L10n.text("3 requests, or 4 if coordination is needed while one check is pending.") : L10n.text("2 requests if the main model works alone, or up to 5 in total with two subtasks.")
        let cost = review.target.route.kind.isLocal ? "" : L10n.text(" Requests to this cloud model may count toward your plan or incur charges.")
        return count + cost + L10n.text(" No other sources will be queried.")
    }

    var body: some View {
        let multiline = draft.originals.contains { $0.contains(where: \.isNewline) }
        let ready = (!multiline || reviewedContinuations) && ChatComparisonGrant(review, edited: draft) != nil
        return VStack(alignment: .leading, spacing: 12) {
            Text(L10n.text("Review what each subtask receives"))
                .desktopUIFont(.headline)
            Text(verbatim: L10n.text("Recipient ") + review.recipient)
                .fixedSize(horizontal: false, vertical: true)
            ScrollViewReader { reader in
              ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    Text(verbatim: requestSummary)
                        .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                    ForEach(draft.originals.indices, id: \.self) { index in
                        let name = "I\(index + 1)"
                        Text(verbatim: L10n.text("\(name) assistant and main"))
                            .desktopUIFont(.body, weight: .medium)
                        Text(verbatim: draft.originals[index])
                            .desktopContentFont()
                            .textSelection(.enabled)
                            .lineLimit(nil)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("comparison-original-\(name)")
                    }
                    if multiline {
                        Text(verbatim: L10n.text("These originals include extra lines. To choose who gets a note, cancel and move it above both originals."))
                            .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                            .fixedSize(horizontal: false, vertical: true)
                        Toggle(L10n.text("Include every line shown in both originals"),
                               isOn: $reviewedContinuations)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("comparison-check-lines")
                    }
                    ComparisonScopeEditor(draft: $draft, supportsSeparateChecks: review.supportsSeparateChecks)
                    if draft.hasWithheld {
                        Text(verbatim: L10n.text("The original draft will stay in this window on this Mac."))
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
            } else if draft.choices.contains(nil) {
                let remaining = draft.choices.filter { $0 == nil }.count
                Text(verbatim: L10n.text("Choose recipients for \(remaining) more."))
                    .desktopUIFont(.callout)
            } else if draft.requiresCopyReview && !draft.copiesApproved && draft.previewDelivery != nil {
                ComparisonCopyLocation(request: $locateCopies)
            } else if ready {
                Text(verbatim: draft.reviewedSummary)
                    .desktopUIFont(.callout, weight: .medium)
                    .fixedSize(horizontal: false, vertical: true)
            } else if multiline && !reviewedContinuations {
                Text(verbatim: L10n.text("Review all lines of both originals first."))
                    .desktopUIFont(.callout)
            } else {
                Text(verbatim: L10n.text("These materials cannot be sent as selected. Cancel to adjust the draft."))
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
