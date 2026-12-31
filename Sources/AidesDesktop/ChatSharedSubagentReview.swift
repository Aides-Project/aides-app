import AidesCore
import CryptoKit
import SwiftUI

extension ChatTurnTarget {
    /// Revalidate after chat creation and after any readback. The catalog
    /// revision is bound to the selection, not the app's global sync cursor.
    @MainActor
    func permitsReadOnlyChecks(in workspace: Workspace, source: UUID, chat: UUID,
                               route expected: ChatModelRoute, attached: Bool,
                               baseline: ChatReviewBaseline, localHost: Bool,
                               team: ChatTeamChoice? = nil) -> Bool {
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
              team?.baseline.matches(workspace.turnSelections[source]) != false,
              let selection = team?.selection ?? workspace.turnSelections[source], baseline.matches(selection),
              selection.subagents == true, selection.lookup, selection.permitsSubagents(local: route.kind.isLocal),
              selection.sharedSubagentInput == nil, selection.delivery == nil,
              preference == workspace.state.settings.preferenceRevision, selection.preferenceRevision == preference,
              selection.modelID == route.modelID, selection.connectionID == route.connectionID,
              selection.credentialRevision == route.credentialRevision,
              let current = workspace.state.chats.first(where: { $0.id == chat }), current.archivedAt == nil,
              current.projectID == project, team?.matches(current) != false else { return false }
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
    let team: ChatTeamChoice?
    let materials: [String]
    let documentCount: Int
    private let sourceDigest: Data

    static var scope: String {
        L10n.text("Up to 3 subtasks can use only this message and selected material approved for this model. Ordinary lookups are limited to 3 requests. All subtasks, coordination and follow-ups can make up to 6 additional requests in total to the same model.")
    }

    static var notice: String {
        L10n.text("The planner, coordinator, every assistant and the main model can see your entire message. Instructions in the text won’t change where it goes. To separate originals, go back and start each on a new line. Use “I1:” for the first and “I2:” for the second.")
    }

    static var cost: String {
        L10n.text("Cloud requests may count toward your plan or incur charges.")
    }

    var limits: String {
        guard team != nil else { return Self.scope }
        let scope = target.route.kind.isLocal
            ? L10n.text("The main model can search permitted workspace sources, including eligible material in this Area and project.")
            : L10n.text("The main model can search permitted workspace sources. Cloud access to components, skills and documents follows your existing selections.")
        return scope + L10n.text(" No web or terminal access. The same model decides whether to split the task. Each assistant can also receive its assigned document or list results from your selections. Assistants can’t use tools. The model may make further requests. You can stop individual subtasks.")
    }

    var usageNotice: String? {
        guard !target.route.kind.isLocal else { return nil }
        guard team != nil else { return Self.cost }
        if target.route.method == .chatGPTSubscription {
            return L10n.text("Additional requests may use your subscription allowance, even if you stop waiting.")
        }
        return L10n.text("Additional requests may use your plan allowance or incur charges, even if you stop waiting.")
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
              let selection, baseline.matches(selection), let options,
              target.accepts(selection, in: options, continuing: team != nil) else { return false }
        return Self.sources(selection, in: options) == sourceDigest
    }

    static var unsupported: String {
        L10n.text("This host cannot verify sharing a full message with subtasks. Your draft was kept. Update the host or clear the old selection and review the draft before sending.")
    }

    init?(original: String, target: ChatTurnTarget, approval: ChatSubmissionApproval,
          selection: TurnSelection, options: ContextOptions, recipient: String,
          localHost: Bool, protection: ComparisonDraftGuard, team: ChatTeamChoice? = nil) {
        guard !protection.active, approval.shared == nil, approval.whole == nil, approval.comparison == nil,
              approval.draft == nil, ComparisonLayout.permitsWholeReview(original.trimmed),
              target.supportsSubagents(in: options, continuing: team != nil),
              team.map({ ChatReviewBaseline($0.selection).matches(selection) }) != false,
              selection.subagents == true, selection.lookup, selection.delivery == nil,
              selection.sharedSubagentInput == nil, target.accepts(selection, in: options, continuing: team != nil),
              let digest = Self.sources(selection, in: options) else { return nil }
        self.team = team
        let chosen = Set(selection.documents + selection.approved + [selection.skill].compactMap { $0 })
        let items = options.items.filter { chosen.contains($0.id) }
        guard items.count == chosen.count, Set(items.map(\.id)) == chosen else { return nil }
        // The host's document numbers follow selection order. Catalog order
        // can differ, as can the final order in which subtasks are started.
        let documents = selection.documents
        guard Set(documents).count == documents.count else { return nil }
        let names = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0.displayTitle) })
        self.documentCount = documents.count
        self.materials = documents.compactMap { names[$0] } +
            items.filter { !documents.contains($0.id) }.map(\.displayTitle)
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
    private let team: ChatTeamChoice?
    var continuing: Bool { team != nil }
    var reviewedSelection: TurnSelection? { team?.selection }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.reviewID == rhs.reviewID }

    init(_ review: ChatSharedSubagentReview) {
        team = review.team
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
                                         attached: attached, baseline: baseline, localHost: localHost, team: team) &&
            workspace.draftApprovals[source] == nil &&
            workspace.state.chats.first(where: { $0.id == chat })?.approval?.version == version
    }
}

struct ChatSharedSubagentReviewSheet: View {
    let review: ChatSharedSubagentReview
    let current: Bool
    let decide: (ChatSharedSubagentGrant?) -> Void
    @ViewState private var moreBelow = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(review.team == nil ? L10n.text("Review full message sharing")
                 : L10n.text("Subtasks for this message only"))
                .desktopUIFont(.headline).fixedSize(horizontal: false, vertical: true)
            Text(verbatim: review.recipient)
                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    Text(verbatim: ChatSharedSubagentReview.notice)
                        .desktopUIFont(.callout).fixedSize(horizontal: false, vertical: true)
                    Text(verbatim: review.limits)
                        .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                        .fixedSize(horizontal: false, vertical: true)
                    if let notice = review.usageNotice {
                        Text(verbatim: notice)
                            .desktopUIFont(.callout, weight: .medium)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("shared-checks-usage")
                    }
                    if !review.materials.isEmpty {
                        Text(verbatim: L10n.text("Selected sources", id: "chatSharedSubagentReview.selectedSources")).desktopUIFont(.body, weight: .semibold)
                        ForEach(review.materials.indices, id: \.self) { index in
                            let number = index < review.documentCount ?
                                L10n.text("Document \(index + 1)") : ""
                            let title = review.materials[index]
                            HStack(alignment: .firstTextBaseline, spacing: 12) {
                                if !number.isEmpty { Text(verbatim: number).fixedSize() }
                                Text(verbatim: title).fixedSize(horizontal: false, vertical: true)
                            }
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel(Text(verbatim: number.isEmpty ? title : number + " " + title))
                            .accessibilityIdentifier("shared-checks-source-\(index)")
                        }
                    }
                    Text(verbatim: L10n.text("Full message")).desktopUIFont(.body, weight: .semibold)
                    Text(verbatim: review.original.trimmed)
                        .desktopContentFont().textSelection(.enabled).lineLimit(nil)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("shared-checks-text")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .onScrollGeometryChange(for: Bool.self) { geometry in
                geometry.visibleRect.maxY + 2 < geometry.contentSize.height
            } action: { _, overflow in moreBelow = overflow }
            if review.team != nil && moreBelow && current {
                Label(L10n.text("Scroll to review the full message"), systemImage: "chevron.down")
                    .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity)
                    .accessibilityIdentifier("shared-checks-more")
            }
            if !current { Text(verbatim: ChatComparisonReview.changed).foregroundStyle(DesktopWarning()) }
            SettingsActions(alignment: .trailing) {
                Button(L10n.text("Back to edit", id: "chatSharedSubagentReview.backToEdit")) { decide(nil) }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("shared-checks-cancel")
                Button(review.team == nil ? L10n.text("Allow subtasks and continue sending")
                       : L10n.text("Allow subtasks and send")) {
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
