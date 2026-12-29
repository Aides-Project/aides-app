import AidesCore
import Foundation
import Observation

@MainActor
struct HomeResearchAPI {
    let preview: @MainActor (HomeResearchProposal) async throws -> HomeResearchReview
    let confirm: @MainActor (HomeResearchReview) async throws -> HomeResearchSummary
    let detail: @MainActor (HomeResearchReference) async throws -> HomeResearchDetail
    let cancel: @MainActor (HomeResearchReference) async throws -> HomeResearchSummary

    static func server(_ client: ServerClient) -> Self {
        let path = ["home", "research"]
        return Self(preview: { try await client.post(path + ["preview"], body: $0) },
                    confirm: { try await client.post(path + ["confirm"], body: $0) },
                    detail: { try await client.post(path + ["detail"], body: $0) },
                    cancel: { try await client.post(path + ["cancel"], body: $0) })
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

/// Window-local and independent of both composers. Keep the user's own draft
/// on Back. Receipts and reports are valid only in a live device projection.
@MainActor @Observable
final class HomeResearchDraft {
    enum Page: Equatable { case compose, list, task(HomeResearchReference) }
    private(set) var page = Page.compose
    var presented = false
    var question = "" { didSet { if !question.utf8.elementsEqual(oldValue.utf8) { edit() } } }
    var chatID: UUID? { didSet { if chatID != oldValue { edit() } } }
    var modelID: UUID? { didSet { if modelID != oldValue { edit() } } }
    private(set) var review: HomeResearchReview?
    private(set) var failure: String?
    private(set) var cancelling = false
    private struct Submission {
        let requestID: UUID
        let route: ChatModelRoute
        let contextRevision: Int
    }
    private var submission: Submission?
    var pending: UUID? { submission?.requestID }
    private(set) var busy = false
    private var lease: HomeAgentClient.ResearchLease?
    private var previewID: UUID?
    private var expires = Date.distantPast
    private var detail: HomeResearchDetail?

    func current(in workspace: Workspace) -> Bool {
        guard let lease, workspace.home.researchLease == lease,
              workspace.currentWorkspaceID == lease.workspaceID,
              workspace.deviceID == lease.deviceID, ChatSession(workspace) != nil else { return false }
        return true
    }

    func summaries(in workspace: Workspace) -> [HomeResearchSummary] {
        guard current(in: workspace) else { return [] }
        return workspace.home.snapshot?.research ?? []
    }

    func selected(in workspace: Workspace) -> HomeResearchSummary? {
        guard case .task(let reference) = page else { return nil }
        return summaries(in: workspace).first { $0.reference == reference }
    }

    func report(in workspace: Workspace) -> HomeResearchDetail? {
        guard let detail, detail.summary == selected(in: workspace) else { return nil }
        return detail
    }

    func show(in workspace: Workspace) {
        guard let next = workspace.home.researchLease, next.workspaceID == workspace.currentWorkspaceID,
              next.deviceID == workspace.deviceID, ChatSession(workspace) != nil else { return }
        if next.workspaceID != lease?.workspaceID || next.deviceID != lease?.deviceID {
            submission = nil
            question = ""
            chatID = nil
            modelID = nil
        }
        if next != lease {
            busy = false
            cancelling = false
        }
        lease = next
        edit()
        detail = nil
        presented = true
        page = pending == nil && question.isEmpty && !summaries(in: workspace).isEmpty ? .list : .compose
        recover(in: workspace)
    }

    func close() {
        presented = false
        edit()
        detail = nil
    }

    func edit() {
        previewID = nil
        review = nil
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
        edit()
        detail = nil
        page = destination
    }

    func select(_ reference: HomeResearchReference, in workspace: Workspace) {
        guard summaries(in: workspace).contains(where: { $0.reference == reference }) else { return }
        navigate(.task(reference))
    }

    func canPrepare(in workspace: Workspace) -> Bool {
        presented && !busy && pending == nil && current(in: workspace) && page == .compose &&
            review == nil && (1...20_000).contains(question.trimmed.count) &&
            workspace.state.researchChat(chatID) != nil && workspace.state.researchRoute(modelID) != nil
    }

    private func matches(_ value: HomeResearchReview, in workspace: Workspace) -> Bool {
        let proposal = value.proposal
        guard current(in: workspace), proposal.workspaceID == lease?.workspaceID,
              proposal.chatID == chatID, proposal.modelID == modelID,
              proposal.question.utf8.elementsEqual(question.trimmed.utf8),
              let chat = workspace.state.researchChat(chatID),
              chat.title.utf8.elementsEqual(value.chatTitle.utf8),
              value.route == workspace.state.researchRoute(modelID),
              value.preferenceRevision == workspace.state.settings.preferenceRevision else { return false }
        return true
    }

    func canConfirm(_ value: HomeResearchReview, in workspace: Workspace, now: Date = .now) -> Bool {
        presented && !busy && pending == nil && page == .compose && review == value &&
            now < expires && matches(value, in: workspace)
    }

    func prepare(in workspace: Workspace) async {
        guard canPrepare(in: workspace), let chatID, let modelID, let lease,
              let api = workspace.home.researchAPI(for: lease) else { return }
        let input = HomeResearchProposal(workspaceID: lease.workspaceID, requestID: UUID(),
                                         chatID: chatID, modelID: modelID, question: question.trimmed)
        // This route has no sensitive-message override. Run the same check
        // before preview so a pasted credential never reaches a paired host.
        switch ModelContent.classify(input.question) {
        case .ordinary: break
        case .credential:
            failure = L10n.text("Remove passwords, verification codes and credentials before continuing.")
            return
        case .sensitive, .localOnly:
            failure = L10n.text("Remove sensitive details or ask locally in Home.")
            return
        }
        previewID = input.requestID
        busy = true
        failure = nil
        defer { if self.lease == lease { busy = false } }
        let expiry = Date.now.addingTimeInterval(300)
        do {
            let result = try await api.preview(input)
            guard result.proposal == input, previewID == input.requestID, presented, page == .compose, self.lease == lease,
                  matches(result, in: workspace), Date.now < expiry, !Task.isCancelled else {
                throw ServerError.invalidResponse
            }
            review = result
            expires = expiry
        } catch {
            if self.lease == lease && presented && previewID == input.requestID {
                failure = L10n.text("Couldn’t prepare this question. Check the chat, model and what you’re allowed to share.")
            }
        }
    }

    /// Only the device-bound request identity can release the unsent draft.
    /// Neither a matching title nor free text from a model proves acceptance.
    func recover(in workspace: Workspace) {
        if !workspace.home.isRechecking, detail?.summary != selected(in: workspace) { detail = nil }
        guard let submission, let summary = summaries(in: workspace).first(where: {
            $0.reference.requestID == submission.requestID && $0.chatID == chatID &&
                $0.route == submission.route && $0.contextRevision == submission.contextRevision
        }) else { return }
        self.submission = nil
        question = ""
        chatID = nil
        modelID = nil
        failure = nil
        if page == .compose { page = .task(summary.reference) }
    }

    func discardUnconfirmed() {
        guard pending != nil, !busy else { return }
        submission = nil
        question = ""
        chatID = nil
        modelID = nil
    }

    func confirm(_ value: HomeResearchReview, in workspace: Workspace) async {
        guard canConfirm(value, in: workspace), let lease, let api = workspace.home.researchAPI(for: lease) else { return }
        busy = true
        review = nil
        submission = Submission(requestID: value.proposal.requestID, route: value.route,
                                contextRevision: value.contextRevision)
        defer { if self.lease == lease { busy = false } }
        do {
            let receipt = try await api.confirm(value)
            guard receipt.belongs(workspace: lease.workspaceID, device: lease.deviceID),
                  receipt.reference.requestID == value.proposal.requestID,
                  receipt.chatID == value.proposal.chatID, receipt.route == value.route,
                  receipt.contextRevision == value.contextRevision else { throw ServerError.invalidResponse }
        } catch ServerError.response(let status, _) where (400...499).contains(status) && status != 408 {
            if self.lease == lease, pending == value.proposal.requestID {
                submission = nil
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

    func loadDetail(in workspace: Workspace) async {
        guard presented, let lease, let summary = selected(in: workspace), report(in: workspace) == nil,
              let api = workspace.home.researchAPI(for: lease) else { return }
        detail = nil
        failure = nil
        do {
            let value = try await api.detail(summary.reference)
            guard self.lease == lease, presented, !Task.isCancelled,
                  value.summary == selected(in: workspace), value.summary.reference == summary.reference,
                  value.answer == nil || value.summary.status == .completed else { throw ServerError.invalidResponse }
            detail = value
        } catch {
            if self.lease == lease, presented, selected(in: workspace) == summary, !Task.isCancelled {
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
