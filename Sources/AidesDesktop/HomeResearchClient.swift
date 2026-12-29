import AidesCore
import Foundation
import Observation

@MainActor
struct HomeResearchAPI {
    let preview: @MainActor (HomeResearchProposal) async throws -> HomeResearchReview
    let confirm: @MainActor (HomeResearchReview) async throws -> HomeResearchSummary
    let detail: @MainActor (HomeResearchReference) async throws -> HomeResearchDetail
    let cancel: @MainActor (HomeResearchReference) async throws -> HomeResearchSummary
    var search: (@MainActor (HomeResearchSourceRequest) async throws -> [HomeResearchMaterial])? = nil
    var comparePreview: (@MainActor (HomeResearchProposal) async throws -> HomeResearchReview)? = nil
    var compareConfirm: (@MainActor (HomeResearchReview) async throws -> HomeResearchSummary)? = nil
    var subagentPreview: (@MainActor (HomeResearchProposal) async throws -> HomeResearchReview)? = nil
    var subagentConfirm: (@MainActor (HomeResearchReview) async throws -> HomeResearchSummary)? = nil

    static func server(_ client: ServerClient) -> Self {
        let path = ["home", "research"]
        let compare = path + ["compare"]
        let subagents = compare + ["scoped"]
        return Self(preview: { try await client.post(path + ["preview"], body: $0) },
                    confirm: { try await client.post(path + ["confirm"], body: $0) },
                    detail: { try await client.post(path + ["detail"], body: $0) },
                    cancel: { try await client.post(path + ["cancel"], body: $0) },
                    search: { try await client.post(compare + ["search"], body: $0) },
                    comparePreview: { try await client.post(compare + ["preview"], body: $0) },
                    compareConfirm: { try await client.post(compare + ["confirm"], body: $0) },
                    subagentPreview: { try await client.post(subagents + ["preview"], body: $0) },
                    subagentConfirm: { try await client.post(subagents + ["confirm"], body: $0) })
    }
}

extension AppState {
    func researchRoute(_ id: UUID?) -> ChatModelRoute? {
        guard let model = models.first(where: { $0.id == id }), model.kind == .chatGPT,
              canUse(model, interactively: false), let route = ChatModelRoute(model, in: self),
              route.method == .chatGPTSubscription, route.credentialRevision != nil else { return nil }
        return route
    }

    func researchChat(_ id: UUID?) -> Chat? {
        guard let id, WorkspaceLocation.searchDestination(chat: id, in: self) != nil else { return nil }
        return chats.first { $0.id == id }
    }
}

extension HomeResearchSummary {
    func belongs(workspace: UUID, device: UUID) -> Bool {
        reference.workspaceID == workspace &&
            inputMessageID == ChatSubmission.messageID(device: device, chat: chatID, request: reference.requestID)
    }

    func original(in state: AppState) -> HandoffNotice.Destination? {
        let target = HandoffNotice.Destination(chat: chatID, message: inputMessageID)
        guard ChatMessageNavigation.resolve(target, in: state) != nil,
              state.tasks.contains(where: {
                  $0.id == id && $0.chatID == chatID && $0.inputMessageID == inputMessageID
              }) else { return nil }
        return target
    }
}

private extension HomeResearchMaterial {
    // Swift String equality treats canonically equivalent Unicode as equal.
    // The user confirmed the exact bytes displayed in this order.
    func matches(_ other: Self) -> Bool {
        source == other.source && title.utf8.elementsEqual(other.title.utf8) &&
            text.utf8.elementsEqual(other.text.utf8)
    }

    func destination(in state: AppState) -> HandoffNotice.Destination? {
        guard let chat = source.chat else { return nil }
        let target = HandoffNotice.Destination(chat: chat, message: source.id)
        guard ChatMessageNavigation.resolve(target, in: state) != nil,
              let message = state.chats.first(where: { $0.id == chat })?.messages.first(where: { $0.id == source.id }),
              message.role == .user, message.text.utf8.elementsEqual(text.utf8) else { return nil }
        return target
    }
}

/// Window-local and independent of both composers. Keep the user's own draft
/// on Back. Receipts and reports are valid only in a live device projection.
@MainActor @Observable
final class HomeResearchDraft {
    enum Page: Equatable { case compose, list, task(HomeResearchReference) }
    private(set) var page = Page.compose
    var presented = false
    var question = "" {
        didSet {
            if !question.utf8.elementsEqual(oldValue.utf8) {
                if !question.trimmed.utf8.elementsEqual(oldValue.trimmed.utf8) {
                    restrictedQuestion = false
                    hostRejectedRecipients = false
                }
                edit()
            }
        }
    }
    var chatID: UUID? { didSet { if chatID != oldValue { clearSources() } } }
    var modelID: UUID? { didSet { if modelID != oldValue { clearSources() } } }
    private(set) var comparing = false
    private(set) var subagents: HomeSubagentConsent?
    // This copy never crosses the connection. Only the explicitly routed
    // selections can appear in a request or in an acceptance receipt.
    private(set) var comparisonDraft: ComparisonDraft? {
        didSet { routedSelection = comparisonDraft?.delivery }
    }
    private var routedSelection: ComparisonDelivery?
    private(set) var sharingID = UUID()
    private(set) var needsSharingChoice = false
    private(set) var needsCheckChoice = false
    var query = "" {
        didSet {
            if !query.utf8.elementsEqual(oldValue.utf8) {
                edit()
                searchID = nil
                results = nil
            }
        }
    }
    private(set) var review: HomeResearchReview?
    // Keep a host-only restriction on the unchanged question even if the user
    // reselects a source, edits the search or switches delegation off.
    private var restrictedQuestion = false
    private var hostRejectedRecipients = false
    var audienceConflict: Bool {
        guard comparing && page == .compose else { return false }
        if hostRejectedRecipients { return true }
        if let comparisonDraft { return comparisonDraft.block == .recipient }
        return restrictedQuestion
    }
    private var otherFailure: String?
    private(set) var failure: String? {
        get {
            guard audienceConflict, otherFailure == nil else { return otherFailure }
            if subagents != nil {
                return L10n.text("No model request was sent. Review who can see each part and remove anything that cannot be sent to the main model.")
            }
            return L10n.text("No request was sent to the model. Direct comparison sends the full question and both messages. Go back and remove text meant for a specific recipient.")
        }
        set { otherFailure = newValue }
    }
    private(set) var delegationConflict = false
    private(set) var localDeliveryConflict = false
    private(set) var cancelling = false
    private struct Submission {
        let requestID: UUID
        let route: ChatModelRoute
        let contextRevision: Int
        let subagents: HomeSubagentConsent?
        let submittedQuestion: String
        let originalQuestion: String
        let withheld: Bool
    }
    var submittedQuestion: String? { submission?.submittedQuestion }
    private var submission: Submission?
    var pending: UUID? { submission?.requestID }
    private(set) var busy = false
    private var lease: HomeAgentClient.ResearchLease?
    private var previewID: UUID?
    private var expires = Date.distantPast
    private var detail: HomeResearchDetail?
    private var detailID: UUID?
    private var loaded: DetailKey?
    private var searchID: UUID?
    private var scope: SearchScope?
    private var results: [HomeResearchMaterial]?
    private var chosen: [HomeResearchMaterial] = []

    struct Projection: Equatable {
        let home: Int
        let state: Int
        let comparison: Bool
        let subagentVersion: Int?
    }

    struct DetailKey: Equatable {
        let projection: Projection
        let summary: HomeResearchSummary
    }

    private struct SearchScope: Equatable {
        let projection: Projection
        let chat: UUID
        let route: ChatModelRoute
        let preferenceRevision: Int
    }

    func current(in workspace: Workspace) -> Bool {
        guard let lease, workspace.home.researchLease == lease,
              workspace.currentWorkspaceID == lease.workspaceID,
              workspace.deviceID == lease.deviceID, ChatSession(workspace) != nil else { return false }
        return true
    }

    func projection(in workspace: Workspace) -> Projection? {
        guard current(in: workspace), let snapshot = workspace.home.snapshot else { return nil }
        return .init(home: snapshot.revision, state: workspace.state.revision,
                     comparison: snapshot.researchComparison == true, subagentVersion: snapshot.researchSubagentVersion)
    }

    func comparisonAvailable(in workspace: Workspace) -> Bool {
        projection(in: workspace)?.comparison == true
    }

    func subagentsAvailable(in workspace: Workspace) -> Bool {
        guard let stamp = projection(in: workspace), stamp.comparison,
              stamp.subagentVersion == ComparisonDelivery.reviewVersion, let lease,
              let api = workspace.home.researchAPI(for: lease) else { return false }
        return api.subagentPreview != nil && api.subagentConfirm != nil
    }

    // Availability of the no-planning route is not a revision of the two
    // signed sources. Check it separately so a choice never reorders them.
    func separateChecksAvailable(in workspace: Workspace) -> Bool {
        subagentsAvailable(in: workspace) && workspace.home.snapshot?.researchSeparateChecks == true
    }

    private func requireCheckChoice() {
        previewID = nil
        review = nil
        sharingID = UUID()
        needsCheckChoice = true
        if !localDeliveryConflict && !audienceConflict {
            failure = L10n.text("This host can’t run separate checks. Your selections are unchanged. Choose how to continue.")
        }
    }

    func chooseChecks(separately: Bool, in workspace: Workspace) {
        guard needsCheckChoice, !busy, pending == nil, presented, page == .compose, comparing,
              subagents == .v2, subagentsAvailable(in: workspace),
              !separately || separateChecksAvailable(in: workspace),
              var value = comparisonDraft, matchesDraft(value, in: workspace) else { return }
        value.setCopiesApproved(false)
        value.separateChecks = separately
        needsCheckChoice = false
        sharingID = UUID()
        applyCheckChoice(value)
    }

    func setSubagents(_ enabled: Bool, in workspace: Workspace) {
        guard !busy, pending == nil, presented, page == .compose, comparing,
              !enabled || selection(in: workspace).count == 2 else { return }
        guard !enabled || subagentsAvailable(in: workspace) else {
            requireScopedHost()
            return
        }
        let blocked = localDeliveryConflict
        let fullQuestionNeedsReview = comparisonDraft.map { $0.hasWithheld || routedSelection == nil } ?? false
        edit()
        needsSharingChoice = !enabled && fullQuestionNeedsReview
        if enabled {
            subagents = .v2
            comparisonDraft = ComparisonDraft(question: question, originals: selection(in: workspace).map(\.text), mode: .home)
        }
        if blocked || CloudDeliveryRestriction.applies(to: question.trimmed) {
            requireLocalProcessing()
        } else if !enabled, HomeComparisonAudience.isRestricted(question.trimmed, planning: false) {
            restrictedQuestion = true
        }
    }

    func updateComparisonDraft(_ value: ComparisonDraft, id: UUID, in workspace: Workspace) {
        guard id == sharingID, !busy, pending == nil, presented, page == .compose,
              !needsCheckChoice, subagents == .v2, comparing, subagentsAvailable(in: workspace),
              comparisonDraft != nil, matchesDraft(value, in: workspace) else { return }
        // Confirming a copy must be a separate action on the currently
        // displayed selection. A delayed checkbox cannot restore old choices.
        if value.copiesApproved {
            guard let current = comparisonDraft, current.copyRevision == value.copyRevision,
                  current.choices == value.choices, current.separateChecks == value.separateChecks else { return }
        }
        // A picker may report its default as a removed option disappears,
        // before the sheet observes the capability change. Never take that
        // binding update as a decision to switch back to automatic planning.
        let wasSeparate = comparisonDraft?.separateChecks == true
        guard (!wasSeparate && !value.separateChecks) || separateChecksAvailable(in: workspace) else {
            requireCheckChoice()
            return
        }
        applyCheckChoice(value)
    }

    private func applyCheckChoice(_ value: ComparisonDraft) {
        let blocked = localDeliveryConflict
        edit(keepingSubagents: true)
        comparisonDraft = value
        if blocked { requireLocalProcessing() }
    }

    private func matchesDraft(_ value: ComparisonDraft, in workspace: Workspace) -> Bool {
        let selected = selection(in: workspace)
        return value.mode == .home && selected.count == 2 && value.originals.count == 2 &&
            value.question.utf8.elementsEqual(question.utf8) &&
            zip(value.originals, selected).allSatisfy { $0.0.utf8.elementsEqual($0.1.text.utf8) }
    }

    private func selectedDelivery(in workspace: Workspace) -> ComparisonDelivery? {
        guard comparing, !needsCheckChoice, subagents == .v2, subagentsAvailable(in: workspace),
              let comparisonDraft, matchesDraft(comparisonDraft, in: workspace), let routedSelection,
              routedSelection.separateChecks == comparisonDraft.separateChecks,
              !routedSelection.separateChecks || separateChecksAvailable(in: workspace) else { return nil }
        return routedSelection
    }

    // Compare every role and its exact bytes, including canonically equivalent
    // Unicode. A changed reviewer scope can leave the final question untouched.
    private func matchesDelivery(_ proposed: ComparisonDelivery?, in workspace: Workspace) -> Bool {
        guard subagents != nil else { return proposed == nil }
        guard let proposed, let expected = selectedDelivery(in: workspace), proposed == expected else { return false }
        return zip(proposed.conditions, expected.conditions).allSatisfy { $0.0.text.utf8.elementsEqual($0.1.text.utf8) }
    }

    private func clearSources() {
        edit()
        searchID = nil
        scope = nil
        results = nil
        chosen = []
        query = ""
    }

    func setComparing(_ enabled: Bool, in workspace: Workspace) {
        guard presented, current(in: workspace), page == .compose, pending == nil, comparing != enabled,
              !enabled || comparisonAvailable(in: workspace) else { return }
        let protectDraft = needsSharingChoice || comparisonDraft != nil
        clearSources()
        comparing = enabled
        if !enabled { needsSharingChoice = protectDraft }
    }

    // Cancelling a comparison is not authorization to send an excluded note
    // as the next standalone question. Require a deliberate new choice.
    func useWholeDraft(in workspace: Workspace) {
        guard needsSharingChoice, !busy, pending == nil, presented, current(in: workspace),
              page == .compose, !comparing else { return }
        guard !CloudDeliveryRestriction.applies(to: question.trimmed) else {
            requireLocalProcessing()
            return
        }
        guard !restrictedQuestion, !HomeComparisonAudience.isRestricted(question.trimmed, planning: false) else {
            failure = L10n.text("Remove text that cannot be shared with the main model before reviewing the full draft.")
            return
        }
        edit()
        needsSharingChoice = false
    }

    private func searchScope(in workspace: Workspace) -> SearchScope? {
        guard comparing, presented, page == .compose, pending == nil,
              let stamp = projection(in: workspace), stamp.comparison,
              let chat = workspace.state.researchChat(chatID), let route = workspace.state.researchRoute(modelID)
        else { return nil }
        return .init(projection: stamp, chat: chat.id, route: route,
                     preferenceRevision: workspace.state.settings.preferenceRevision)
    }

    func canSearch(in workspace: Workspace) -> Bool {
        !busy && review == nil && (1...128).contains(query.trimmed.count) && searchScope(in: workspace) != nil
    }

    func searched(in workspace: Workspace) -> Bool {
        results != nil && scope != nil && scope == searchScope(in: workspace)
    }

    func candidates(in workspace: Workspace) -> [HomeResearchMaterial] {
        searched(in: workspace) ? results ?? [] : []
    }

    func selection(in workspace: Workspace) -> [HomeResearchMaterial] {
        guard let scope, scope == searchScope(in: workspace) else { return [] }
        return chosen
    }

    private func valid(_ materials: [HomeResearchMaterial], destination: UUID, in workspace: Workspace) -> Bool {
        guard let lease, Set(materials.map { $0.source.id }).count == materials.count else { return false }
        return materials.allSatisfy { material in
            let source = material.source
            guard source.workspace == lease.workspaceID, source.chat != destination,
                  source.kind == .message, source.position == MessageRole.user.rawValue,
                  source.version >= 0, !source.fingerprint.isEmpty, !source.signature.isEmpty, !source.localOnly,
                  (1...4096).contains(material.text.utf8.count), !material.text.trimmed.isEmpty,
                  !CloudDeliveryRestriction.applies(to: material.text),
                  case .ordinary = ModelContent.classify(material.text) else { return false }
            return material.destination(in: workspace.state) != nil
        }
    }

    func search(in workspace: Workspace) async {
        guard canSearch(in: workspace), let lease, let modelID, let target = searchScope(in: workspace),
              let search = workspace.home.researchAPI(for: lease)?.search else { return }
        let request = HomeResearchSourceRequest(workspaceID: lease.workspaceID, chatID: target.chat,
                                                modelID: modelID, query: query.trimmed)
        guard allowsPreview(request.query) else { return }
        if scope != target { chosen = [] }
        let id = UUID()
        searchID = id
        scope = target
        results = nil
        failure = nil
        busy = true
        defer { if self.lease == lease { busy = false } }
        do {
            let matches = try await search(request)
            guard id == searchID, self.lease == lease, target == searchScope(in: workspace),
                  request.query.utf8.elementsEqual(query.trimmed.utf8), !Task.isCancelled,
                  matches.count <= 8, valid(matches, destination: target.chat, in: workspace),
                  matches.allSatisfy({ item in
                      chosen.first(where: { $0.source.id == item.source.id })?.matches(item) != false
                  }) else { throw ServerError.invalidResponse }
            results = matches
        } catch {
            if self.lease == lease, id == searchID {
                clearSources()
                failure = L10n.text("Couldn’t verify the sources. Check the chat and model, then search again.")
            }
        }
    }

    func toggle(_ material: HomeResearchMaterial, in workspace: Workspace) {
        guard !busy, let scope, scope == searchScope(in: workspace) else { return }
        if let index = chosen.firstIndex(where: { $0.matches(material) }) {
            chosen.remove(at: index)
        } else {
            guard chosen.count < 2, let candidate = candidates(in: workspace).first(where: { $0.matches(material) }),
                  !chosen.contains(where: { $0.source.id == candidate.source.id }) else { return }
            chosen.append(candidate)
        }
        edit()
    }

    func summaries(in workspace: Workspace) -> [HomeResearchSummary] {
        guard current(in: workspace) else { return [] }
        return workspace.home.snapshot?.research ?? []
    }

    func selected(in workspace: Workspace) -> HomeResearchSummary? {
        guard case .task(let reference) = page else { return nil }
        return summaries(in: workspace).first { $0.reference == reference }
    }

    func detailKey(in workspace: Workspace) -> DetailKey? {
        guard presented, let stamp = projection(in: workspace), let summary = selected(in: workspace) else { return nil }
        return .init(projection: stamp, summary: summary)
    }

    func report(in workspace: Workspace) -> HomeResearchDetail? {
        guard let detail, let loaded, loaded == detailKey(in: workspace) else { return nil }
        return detail
    }

    private func clearDetail() {
        detailID = nil
        loaded = nil
        detail = nil
    }

    func show(in workspace: Workspace) {
        guard let next = workspace.home.researchLease, next.workspaceID == workspace.currentWorkspaceID,
              next.deviceID == workspace.deviceID, ChatSession(workspace) != nil else { return }
        if next.workspaceID != lease?.workspaceID || next.deviceID != lease?.deviceID {
            submission = nil
            comparing = false
            question = ""
            chatID = nil
            modelID = nil
            subagents = nil
            needsSharingChoice = false
        }
        if next != lease {
            busy = false
            cancelling = false
        }
        lease = next
        clearSources()
        clearDetail()
        presented = true
        page = pending == nil && question.isEmpty && !summaries(in: workspace).isEmpty ? .list : .compose
        recover(in: workspace)
    }

    func close() {
        presented = false
        clearSources()
        clearDetail()
    }

    func edit(keepingSubagents: Bool = false) {
        previewID = nil
        review = nil
        delegationConflict = false
        localDeliveryConflict = false
        if !keepingSubagents {
            // A stale approval must not turn into a full-question preview.
            if subagents != nil { needsSharingChoice = true }
            needsCheckChoice = false
            sharingID = UUID()
            comparisonDraft = nil
            subagents = nil
        }
        failure = nil
    }

    func expireReview() async {
        guard let token = review?.token else { return }
        do { try await Task.sleep(for: .seconds(max(0, expires.timeIntervalSinceNow))) }
        catch { return }
        guard review?.token == token, !Task.isCancelled else { return }
        edit()
        failure = L10n.text("This review expired. Check the question and the model again.")
    }

    func navigate(_ destination: Page) {
        guard !busy else { return }
        clearSources()
        clearDetail()
        page = destination
    }

    func select(_ reference: HomeResearchReference, in workspace: Workspace) {
        guard summaries(in: workspace).contains(where: { $0.reference == reference }) else { return }
        navigate(.task(reference))
    }

    func canPrepare(in workspace: Workspace) -> Bool {
        presented && !busy && pending == nil && current(in: workspace) && page == .compose &&
            review == nil && !needsSharingChoice && !delegationConflict && !localDeliveryConflict && !audienceConflict &&
            (1...20_000).contains(question.trimmed.count) &&
            (!comparing || selection(in: workspace).count == 2) &&
            (subagents == nil || selectedDelivery(in: workspace) != nil) &&
            workspace.state.researchChat(chatID) != nil && workspace.state.researchRoute(modelID) != nil
    }

    private func matches(_ value: HomeResearchReview, in workspace: Workspace) -> Bool {
        let proposal = value.proposal
        guard current(in: workspace), proposal.workspaceID == lease?.workspaceID,
              proposal.chatID == chatID, proposal.modelID == modelID,
              !needsSharingChoice, proposal.subagents == subagents, matchesDelivery(proposal.delivery, in: workspace),
              !CloudDeliveryRestriction.applies(to: question.trimmed),
              !CloudDeliveryRestriction.applies(to: proposal.question),
              proposal.question.utf8.elementsEqual((proposal.delivery?.question(for: .answer) ?? question.trimmed).utf8),
              let chat = workspace.state.researchChat(chatID),
              chat.title.utf8.elementsEqual(value.chatTitle.utf8),
              value.route == workspace.state.researchRoute(modelID),
              value.preferenceRevision == workspace.state.settings.preferenceRevision else { return false }
        if !comparing { return proposal.sources == nil && value.materials == nil }
        guard !audienceConflict, proposal.delivery != nil ||
            !HomeComparisonAudience.isRestricted(proposal.question, planning: false) else { return false }
        let expected = selection(in: workspace)
        guard expected.count == 2, proposal.sources == expected.map(\.source),
              let materials = value.materials, materials.count == expected.count,
              zip(expected, materials).allSatisfy({ $0.0.matches($0.1) }) else { return false }
        return valid(materials, destination: proposal.chatID, in: workspace)
    }

    func canConfirm(_ value: HomeResearchReview, in workspace: Workspace, now: Date = .now) -> Bool {
        presented && !busy && pending == nil && page == .compose && review == value &&
            now < expires && matches(value, in: workspace)
    }

    private func allowsPreview(_ text: String) -> Bool {
        // This route has no sensitive-message override. Run the same check
        // before preview so a pasted credential never reaches a paired host.
        switch ModelContent.classify(text) {
        case .ordinary: return true
        case .credential:
            failure = L10n.text("Remove passwords, verification codes and credentials before continuing.")
            return false
        case .sensitive, .localOnly:
            failure = L10n.text("Remove sensitive details or ask locally in Home.")
            return false
        }
    }

    private func requireLocalProcessing() {
        localDeliveryConflict = true
        failure = comparing
            ? L10n.text("Your question may require local processing. Even without subtasks, this model needs your question and both messages sent to the cloud. Use a local model in Home instead. No request was sent to the model.")
            : L10n.text("Remove sensitive details or ask locally in Home.")
    }

    private func requireDirectReview() {
        delegationConflict = true
        failure = L10n.text("No model request was sent. This host requires the question for planning. Update the host or choose direct comparison with the full question and both messages.")
    }

    private func requireScopedHost() {
        edit()
        needsSharingChoice = true
        failure = L10n.text("This host can’t verify separate sharing choices. Update the host or explicitly choose direct comparison. No research was submitted.")
    }

    private func requireAudienceChange(scoped: Bool) {
        // A refusal from a newer host can't be resolved by changing an
        // unrelated picker, withholding another part or toggling planning.
        hostRejectedRecipients = true
        restrictedQuestion = true
        if scoped {
            delegationConflict = true
            failure = L10n.text("No model request was sent. Review who can see each part and remove anything that cannot be sent to the main model.")
        }
    }

    func prepare(in workspace: Workspace) async {
        guard canPrepare(in: workspace), let chatID, let modelID, let lease,
              let api = workspace.home.researchAPI(for: lease), allowsPreview(question.trimmed) else { return }
        guard !CloudDeliveryRestriction.applies(to: question.trimmed) else {
            requireLocalProcessing()
            return
        }
        let delivery = selectedDelivery(in: workspace)
        guard subagents == nil || delivery != nil else { return }
        let submitted = delivery?.question(for: .answer) ?? question.trimmed
        if let delivery {
            guard submitted.count <= 20_000 else {
                failure = L10n.text("Use 20,000 characters or fewer.")
                return
            }
            let questions = [submitted, delivery.question(for: .first), delivery.question(for: .second)]
            for text in questions + delivery.conditions.map(\.text) {
                guard allowsPreview(text) else { return }
                guard !CloudDeliveryRestriction.applies(to: text) else {
                    requireLocalProcessing()
                    return
                }
            }
        }
        if let delivery, restrictedQuestion {
            guard !hostRejectedRecipients, comparisonDraft?.requiresWithholding == true,
                  delivery.conditions.isEmpty else { return }
        }
        if comparing, delivery == nil, HomeComparisonAudience.isRestricted(submitted, planning: false) {
            failure = nil
            restrictedQuestion = true
            return
        }
        let selected = selection(in: workspace)
        if comparing && !valid(selected, destination: chatID, in: workspace) {
            clearSources()
            failure = L10n.text("These sources are no longer verified. Search again before comparing.")
            return
        }
        let sources = comparing ? selected.map(\.source) : nil
        let input = HomeResearchProposal(workspaceID: lease.workspaceID, requestID: UUID(),
                                         chatID: chatID, modelID: modelID, question: submitted, sources: sources,
                                         subagents: subagents, delivery: delivery)
        previewID = input.requestID
        busy = true
        failure = nil
        defer { if self.lease == lease { busy = false } }
        let expiry = Date.now.addingTimeInterval(300)
        do {
            // An older endpoint could silently discard the additional consent.
            guard let preview = (input.subagents != nil ? api.subagentPreview : comparing ? api.comparePreview : api.preview)
            else { throw ServerError.invalidResponse }
            let result = try await preview(input)
            guard result.proposal == input, previewID == input.requestID, presented, page == .compose, self.lease == lease,
                  matches(result, in: workspace), Date.now < expiry, !Task.isCancelled else {
                throw ServerError.invalidResponse
            }
            review = result
            expires = expiry
        } catch {
            if self.lease == lease && presented && previewID == input.requestID {
                if delivery != nil, case ServerError.response(let status, _) = error, status == 404 || status == 405 {
                    if delivery?.separateChecks == true { requireCheckChoice() }
                    else { requireScopedHost() }
                    return
                }
                if comparing, case ServerError.response(400,
                    "Select a local model to process this message.") = error {
                    requireLocalProcessing()
                    return
                }
                if input.subagents != nil, case ServerError.response(422, HomeComparisonAudience.planningNotice) = error {
                    requireDirectReview()
                    return
                }
                if comparing, case ServerError.response(422, HomeComparisonAudience.notice) = error {
                    requireAudienceChange(scoped: delivery != nil)
                    return
                }
                if input.subagents != nil, case ServerError.response(422,
                    "Separate the shared question from additional material before using comparison subtasks.") = error {
                    delegationConflict = true
                    failure = L10n.text("No model request was sent. Keep extra source material out of the shared question. Review the two originals and what each recipient will see.")
                    return
                }
                if input.subagents != nil, case ServerError.response(422,
                    "Check whether the question allows subtasks before comparing these messages.") = error {
                    // The pair is still selected. A changed question or an
                    // explicit uncheck starts a fresh preview at user request.
                    delegationConflict = true
                    failure = L10n.text("You allowed subtasks, but your question may rule them out. Uncheck the box or go back and clarify which parts can be delegated. No request was sent to the model or counted toward your plan’s limit.")
                    return
                }
                if comparing, case ServerError.response(400,
                    "Nothing was sent to the cloud. Specify which turns to exclude, or remove previous sources and use only this message.") = error {
                    failure = L10n.text("The host couldn’t verify what may be sent to the model. Clarify the sharing limits in your question. No model request was sent.")
                    return
                }
                if comparing { clearSources() }
                failure = input.subagents == nil
                    ? L10n.text("Couldn’t prepare this question. Check the chat, model and what you’re allowed to share.")
                    : L10n.text("The host couldn’t verify this subtask request. Nothing was submitted. Review the two messages again.")
            }
        }
    }

    /// Only the device-bound request identity can release the unsent draft.
    /// Neither a matching title nor free text from a model proves acceptance.
    func recover(in workspace: Workspace) {
        if let scope, scope != searchScope(in: workspace) {
            let hadSelection = !chosen.isEmpty
            clearSources()
            if hadSelection { failure = L10n.text("These sources are no longer verified. Search again before comparing.") }
        } else if comparisonDraft?.separateChecks == true, !needsCheckChoice,
                  !separateChecksAvailable(in: workspace) {
            // Invalidate an in-flight preview as well as a visible confirmation.
            requireCheckChoice()
        }
        if let loaded, loaded != detailKey(in: workspace) { clearDetail() }
        guard let lease, let submission, let summary = summaries(in: workspace).first(where: {
            $0.belongs(workspace: lease.workspaceID, device: lease.deviceID) &&
                $0.reference.requestID == submission.requestID && $0.chatID == chatID &&
                $0.route == submission.route && $0.contextRevision == submission.contextRevision &&
                $0.subagents == submission.subagents
        }) else { return }
        self.submission = nil
        if !submission.withheld && question.utf8.elementsEqual(submission.originalQuestion.utf8) {
            comparing = false
            question = ""
            chatID = nil
            modelID = nil
            needsSharingChoice = false
        }
        failure = nil
        if page == .compose { page = .task(summary.reference) }
    }

    func discardUnconfirmed() {
        guard pending != nil, !busy else { return }
        submission = nil
        comparing = false
        question = ""
        chatID = nil
        modelID = nil
        needsSharingChoice = false
    }

    func confirm(_ value: HomeResearchReview, in workspace: Workspace) async {
        guard canConfirm(value, in: workspace), let lease, let api = workspace.home.researchAPI(for: lease),
              let confirm = (value.proposal.subagents != nil ? api.subagentConfirm : comparing ? api.compareConfirm : api.confirm)
        else { return }
        busy = true
        let reviewedScope = scope
        let configured = comparisonDraft
        let originalQuestion = question
        clearSources()
        submission = Submission(requestID: value.proposal.requestID, route: value.route,
                                contextRevision: value.contextRevision, subagents: value.proposal.subagents,
                                submittedQuestion: value.proposal.question, originalQuestion: originalQuestion,
                                withheld: configured?.hasWithheld == true)
        defer { if self.lease == lease { busy = false } }
        do {
            let receipt = try await confirm(value)
            guard receipt.belongs(workspace: lease.workspaceID, device: lease.deviceID),
                  receipt.reference.requestID == value.proposal.requestID,
                  receipt.chatID == value.proposal.chatID, receipt.route == value.route,
                  receipt.subagents == value.proposal.subagents,
                  receipt.contextRevision == value.contextRevision else { throw ServerError.invalidResponse }
        } catch ServerError.response(let status, let message) where (400...499).contains(status) && status != 408 {
            if self.lease == lease, pending == value.proposal.requestID {
                submission = nil
                if value.proposal.delivery != nil, status == 404 || status == 405 {
                    requireScopedHost()
                    return
                }
                let blocksPlan = value.proposal.subagents != nil && message == HomeComparisonAudience.planningNotice
                if status == 422, message == HomeComparisonAudience.notice || blocksPlan,
                   let reviewedScope, reviewedScope == searchScope(in: workspace),
                   question.utf8.elementsEqual(originalQuestion.utf8),
                   let materials = value.materials, materials.count == 2,
                   valid(materials, destination: value.proposal.chatID, in: workspace) {
                    // A newer host can detect a restriction this client missed.
                    // Restore the selection only while the original lease and versions match.
                    scope = reviewedScope
                    chosen = materials
                    subagents = value.proposal.subagents
                    comparisonDraft = configured
                    needsSharingChoice = false
                    if blocksPlan { requireDirectReview() } else { requireAudienceChange(scoped: configured != nil) }
                    return
                }
                failure = L10n.text("The host declined this request. Review the chat and model again.")
            }
            return
        } catch {
            // The host may have committed before the connection dropped.
            // Never repeat the confirmation, even for an unreadable response.
        }
        guard self.lease == lease, pending != nil else { return }
        await check(in: workspace)
    }

    func check(in workspace: Workspace) async {
        guard let lease, workspace.home.researchAPI(for: lease) != nil else { return }
        await workspace.home.refresh()
        if self.lease == lease { recover(in: workspace) }
    }

    /// Recheck the live projection before leaving Home. A report link never
    /// navigates to a replacement chat or an item cached before revocation.
    func original(_ reference: HomeResearchReference, in workspace: Workspace) async -> HandoffNotice.Destination? {
        guard presented, !busy, let lease, selected(in: workspace)?.reference == reference,
              workspace.home.researchAPI(for: lease) != nil else { return nil }
        busy = true
        defer { if self.lease == lease { busy = false } }
        guard await workspace.home.refresh() != nil, !Task.isCancelled, self.lease == lease,
              presented, let latest = selected(in: workspace), latest.reference == reference,
              let target = latest.original(in: workspace.state) else { return nil }
        return target
    }

    /// A displayed message link is only a locator. Re-read the task on the host
    /// and compare both authorized originals before navigating to either one.
    func source(_ material: HomeResearchMaterial, in workspace: Workspace) async -> HandoffNotice.Destination? {
        guard !busy, let key = detailKey(in: workspace), let lease,
              let expected = report(in: workspace)?.materials,
              expected.contains(where: { $0.matches(material) }),
              workspace.home.researchAPI(for: lease) != nil else { return nil }
        busy = true
        defer { if self.lease == lease { busy = false } }
        guard await workspace.home.refresh() != nil, self.lease == lease,
              !Task.isCancelled, key == detailKey(in: workspace) else { return nil }
        clearDetail()
        await loadDetail(in: workspace)
        guard self.lease == lease, key == detailKey(in: workspace), !Task.isCancelled else { return nil }
        guard let actual = report(in: workspace)?.materials, actual.count == expected.count,
              zip(expected, actual).allSatisfy({ $0.0.matches($0.1) }) else {
            clearDetail()
            failure = L10n.text("Couldn’t verify the report. Check the original task or refresh.")
            return nil
        }
        return material.destination(in: workspace.state)
    }

    func loadDetail(in workspace: Workspace) async {
        guard let key = detailKey(in: workspace), let lease, report(in: workspace) == nil,
              let api = workspace.home.researchAPI(for: lease) else { return }
        clearDetail()
        let id = UUID()
        detailID = id
        failure = nil
        do {
            let value = try await api.detail(key.summary.reference)
            guard self.lease == lease, id == detailID, !Task.isCancelled,
                  value.summary == key.summary, key == detailKey(in: workspace),
                  value.answer == nil || value.summary.status == .completed else { throw ServerError.invalidResponse }
            if let consent = value.summary.subagents {
                // A scoped host can still show older receipts. An older host cannot
                // validate a scoped receipt, and future versions need their own check.
                guard consent.supportsChecks,
                      key.projection.subagentVersion == consent.version ||
                        key.projection.subagentVersion == HomeSubagentConsent.v2.version ||
                        key.projection.subagentVersion == ComparisonDelivery.reviewVersion,
                      value.materials != nil else { throw ServerError.invalidResponse }
            }
            if let materials = value.materials {
                guard key.projection.comparison, materials.count == 2,
                      valid(materials, destination: key.summary.chatID, in: workspace)
                else { throw ServerError.invalidResponse }
            }
            loaded = key
            detail = value
        } catch {
            if self.lease == lease, id == detailID, key == detailKey(in: workspace), !Task.isCancelled {
                failure = L10n.text("Couldn’t verify the report. Check the original task or refresh.")
            }
        }
    }

    func cancel(_ reference: HomeResearchReference, in workspace: Workspace) async {
        guard presented, !busy, let lease, let summary = selected(in: workspace), summary.reference == reference,
              summary.canCancel, let api = workspace.home.researchAPI(for: lease) else { return }
        busy = true
        cancelling = true
        failure = nil
        defer { if self.lease == lease { busy = false; cancelling = false } }
        _ = try? await api.cancel(reference)
        guard self.lease == lease else { return }
        await check(in: workspace)
        if self.lease == lease, let current = selected(in: workspace),
           current.reference == reference, current.canCancel {
            failure = L10n.text("Cancellation hasn’t been confirmed. Refresh to check the task.")
        }
    }
}
