#if DEBUG && !canImport(MLX)
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Synchronization
import Testing
import struct Vapor.Abort

struct HomeSourceFailure: Error {
    enum Stage: String { case restricted, notFound }
    let source: String
    let stage: Stage
}

struct OfflineHomeComparison: Sendable {
    let quotes: [String]
    let team: Bool
    let withdrawal: String?
}

struct OfflineHomeReport: Encodable {
    let home = true
    let route = "subscription"
    let noLookup = false
    let realtime: Bool
    let scoped: Bool?
    let separate: Bool?
    let legacyReplay: Bool?
    let team: Bool
    let withdrawS1: Bool
    let withdrawS2: Bool
    let withdrawn: String?
    let taskID: UUID
    let status: WorkStatus
    let answer: String?
    let comparisonRecord: HomeComparisonRecord?
    let subagents: HomeSubagentConsent?
    let requestsSent: Int
    let visibleRequestsSent: Int?
    let setupCalls: Int
    let calls: [ModelCallRecord]
    let events: [TaskProgress]
    let reopenedSameTask: Bool
    var frames: [OfflineSubagentSession.Frame] = []
    var peakInFlight = 0
}

/// For the optional withdrawal probe, hold *both* subscription callbacks at
/// their mailboxes until the second one publishes and the peer withdraws the
/// selected original. The ordinary probe never delays a frame for another.
private final class HomeWithdrawal: Sendable {
    private struct State {
        var pending = 0
        var complete = false
    }

    private let state = Mutex(State())
    var complete: Bool { state.withLock { $0.complete } }

    func published(service: AidesService, peer: UUID, chatID: UUID) async throws {
        let count = state.withLock { $0.pending += 1; return $0.pending }
        guard count == 2 else { return }
        try await service.store.update { state in
            try state.editMemory(.init(state.contextRevision ?? 0, .automatic(.chat(chatID), false)), device: peer)
        }
        state.withLock { $0.complete = true }
    }
}

@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["AIDES_SUBAGENT_HANDOFF"] == "home"))
struct HomeSubagentExchange {
    private func materials(_ input: OfflineHomeComparison, _ service: AidesService, owner: UUID,
                           destination: UUID, modelID: UUID, workspace: UUID) async throws -> [HomeResearchMaterial] {
        var ids = [UUID]()
        for (index, text) in input.quotes.enumerated() {
            do {
                let source = try await HomeResearchComparisonTests.ordinarySource(text, service: service, owner: owner,
                                                                                modelID: modelID)
                ids.append(source.inputMessageID)
            } catch let restriction as Abort where restriction.status == .badRequest &&
                        [TurnOmission.cloudRangeNotice, TurnOmission.localProcessingNotice].contains(restriction.reason) {
                throw HomeSourceFailure(source: "S\(index + 1)", stage: .restricted)
            } catch HomeResearchComparisonTests.SourceFailure.restricted {
                throw HomeSourceFailure(source: "S\(index + 1)", stage: .restricted)
            }
        }
        // Resolve both signed sources again after setup. Neither a fixture
        // excerpt nor a supplied title is authority to read an original.
        var originals = [HomeResearchMaterial]()
        for (index, quote) in input.quotes.enumerated() {
            let query = String(quote.prefix(96))
            let hits = try await service.researchSources(.init(workspaceID: workspace, chatID: destination,
                                                              modelID: modelID, query: query), device: owner)
            guard let item = hits.first(where: { $0.source.id == ids[index] }) else {
                throw HomeSourceFailure(source: "S\(index + 1)", stage: .notFound)
            }
            try #require(item.text.utf8.elementsEqual(quote.utf8))
            originals.append(item)
        }
        try #require(originals[0].source.chat != originals[1].source.chat)
        return originals
    }

    private func receiver(_ session: OfflineSubagentSession, service: AidesService, taskID: UUID,
                          owner: UUID, peer: UUID, withdrawal: HomeWithdrawal, chatID: UUID?) -> ModelClient {
        ModelClient(exchange: { _ in throw OfflineSubagentSession.Failure.invalidSession },
                    exchangeLines: { request, receive in
            guard request.httpMethod == "POST", request.url?.absoluteString == ChatGPTPlan.resource + "/responses",
                  let body = request.httpBody,
                  let fields = try JSONSerialization.jsonObject(with: body) as? [String: Any],
                  Set(fields.keys) == ["model", "input", "instructions", "stream", "store"],
                  fields["model"] as? String == "gpt-example", fields["store"] as? Bool == false,
                  fields["stream"] as? Bool == true, let system = fields["instructions"] as? String,
                  let messages = fields["input"] as? [[String: Any]], messages.count == 1,
                  Set(messages[0].keys) == ["role", "content"], messages[0]["role"] as? String == "user"
            else { throw OfflineSubagentSession.Failure.invalidSession }

            let page = try await service.taskProgress(taskID, after: 0, deviceID: owner)
            let child = system.contains("Read-only subagent")
            let lines: [Data]
            do {
                let value = try await session.handoff(body, progress: page, published: {
                    if child, let chatID {
                        try await withdrawal.published(service: service, peer: peer, chatID: chatID)
                    }
                }, ready: { !child || chatID == nil || withdrawal.complete })
                guard case .text(let text) = value else { throw OfflineSubagentSession.Failure.invalidSession }
                lines = try HomeResearchReceiverTests.ProviderReply.text.events(answer: text)
            } catch OfflineSubagentSession.Failure.refusal {
                lines = try HomeResearchReceiverTests.ProviderReply.refusal.events(answer: "")
            }
            try Task.checkCancellation()
            var bytes = 0
            for line in lines {
                try await receive(line)
                bytes += line.count
            }
            return bytes
        })
    }

    @Test func handoff() async throws {
        guard let session = try OfflineSubagentSession.start(home: true) else { return }
        if session.inputMode == .legacyReplay {
            try await HomeLegacyComparison.$allowReplay.withValue(true) { try await run(session) }
        } else {
            try await run(session)
        }
    }

    private func run(_ session: OfflineSubagentSession) async throws {
        let input = try #require(session.comparison)
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = try AidesServer.Host(environment: ["AIDES_DATA_DIR": root.appending(path: "workspace").path,
                                                     "AIDES_MODEL_CACHE_DIR": root.appending(path: "models").path])
        let blocked = ModelClient(exchange: { _ in throw OfflineSubagentSession.Failure.invalidSession },
                                  exchangeLines: { _, _ in throw OfflineSubagentSession.Failure.invalidSession })
        let service = try await SubscriptionBudgetTests.subscriptionHost(host, jobClient: blocked) { "" }
        let owner = try await service.pair(code: host.createInvite(), name: "Studio").deviceID
        let peer = try await service.pair(code: host.createInvite(), name: "Peer").deviceID
        let model = try await SubscriptionBudgetTests.authorize(service, device: owner)
        let connection = try #require(model.connectionID)
        _ = try await service.enableCloudConnection(connection, deviceID: owner)
        let destination = UUID()
        _ = try await service.createChat(.init(title: "Comparison", role: .task, projectID: nil,
                                              areaID: nil, id: destination), deviceID: owner)
        let workspace = try #require(await service.store.snapshot().workspaceID)
        let originals: [HomeResearchMaterial]
        do {
            originals = try await materials(input, service, owner: owner, destination: destination,
                                            modelID: model.id, workspace: workspace)
        } catch let refusal as HomeSourceFailure {
            // No Home approval or comparison request exists at this point.
            try session.unavailableOriginal(refusal)
            return
        }
        let setup = await service.store.snapshot()
        let delivery = session.scope?.delivery
        if let delivery {
            try #require(delivery.isValid(question: session.question, originals: originals.map(\.text), mode: .home))
        }
        let proposal = HomeResearchProposal(workspaceID: workspace, requestID: UUID(), chatID: destination,
            modelID: model.id, question: session.question, sources: originals.map(\.source),
            subagents: delivery == nil ? (input.team ? .v1 : nil) : .v2, delivery: delivery)
        let review: HomeResearchReview
        do {
            review = try await service.researchPreview(proposal, device: owner)
        } catch let refusal as Abort {
            let reason: OfflineSubagentSession.HomeRefusal
            if session.inputMode == .reviewRequired, proposal.subagents == .v1, proposal.delivery == nil,
               refusal.status == .conflict, refusal.reason == HomeLegacyComparison.notice {
                reason = .scopedComparisonRequired
            } else if refusal.status == .badRequest, refusal.reason == TurnOmission.cloudRangeNotice {
                reason = .cloudRangeReview
            } else if refusal.status == .badRequest, refusal.reason == TurnOmission.localProcessingNotice {
                reason = .localProcessingOnly
            } else if refusal.status == .unprocessableEntity, refusal.reason == HomeComparisonAudience.notice,
                      HomeComparisonAudience.limit(of: proposal.question) == .sharedQuestion {
                reason = .privateAudience
            } else if proposal.subagents == .v1, refusal.status == .unprocessableEntity,
                      refusal.reason == HomeComparisonAudience.planningNotice,
                      HomeComparisonAudience.limit(of: proposal.question) == .planning {
                reason = .planningScope
            } else if proposal.subagents == .v1, refusal.status == .unprocessableEntity,
                      refusal.reason == HomeComparison.additionalSources,
                      HomeComparison.hasAdditionalSources(proposal.question, originals: originals.map(\.text)) {
                reason = .additionalSources
            } else if proposal.subagents == .v1, refusal.status == .unprocessableEntity,
                      refusal.reason == HomeComparison.delegationConflict, SubagentMessage.declined(proposal.question) {
                reason = DelegationIntent.decision(proposal.question) == .clarify ? .clarifyDelegation : .delegationDeclined
            } else { throw refusal }
            let after = await service.store.snapshot()
            try #require(after.runs.count == setup.runs.count && after.context.calls.count == setup.context.calls.count)
            try #require(!after.runs.contains { $0.submissionID == proposal.requestID })
            try #require(after.app.chats.first { $0.id == destination }?.messages.isEmpty == true)
            try session.refusedHomeRequest(reason)
            return
        }
        guard session.inputMode != .reviewRequired else { throw OfflineSubagentSession.Failure.invalidSession }
        try #require(review.proposal == proposal && review.materials == originals)
        try #require(review.route.method == .chatGPTSubscription && review.route.modelID == model.id)
        let receipt: HomeResearchSummary
        do {
            receipt = try await service.researchConfirm(review, device: owner)
        } catch let refusal as Abort where refusal.status == .badRequest {
            // A quoted-text transformation can conflict with the two
            // prior originals at admission even after a successful preview.
            // Never classify a partial commit or a retry as an outright refusal.
            let after = await service.store.snapshot()
            try #require(after.runs.count == setup.runs.count && after.context.calls.count == setup.context.calls.count)
            try #require(!after.runs.contains { $0.submissionID == proposal.requestID })
            try #require(after.app.chats.first { $0.id == destination }?.messages.isEmpty == true)
            try session.refusedHomeRequest(.confirmationRejected)
            return
        }
        try #require(receipt.status == .queued && !receipt.dispatched && receipt.subagents == proposal.subagents)
        try #require(receipt.reference.requestID == proposal.requestID && receipt.chatID == destination)
        let claim = try #require(try await service.store.claimQueuedReply())
        try #require(claim.isHomeResearch && claim.run.id == receipt.id)
        if let delivery {
            let admitted = await service.store.snapshot()
            try #require(admitted.context.requests[receipt.id]?.homeResearch?.delivery == delivery)
        }
        let withdrawal = HomeWithdrawal()
        let selected: UUID?
        if let key = input.withdrawal {
            selected = try #require(originals[key == "S1" ? 0 : 1].source.chat)
        } else { selected = nil }
        let client = receiver(session, service: service, taskID: receipt.id, owner: owner, peer: peer,
                              withdrawal: withdrawal, chatID: selected)
        let gateway = ModelGateway(host: host, store: service.store, chatGPT: service.chatGPT,
                                   localModels: service.localModels, client: client)
        let status = await AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
            registry: .init(workspace: host.directory), clock: session.clock, useLoop: true).run()
        let progress = try await service.taskProgress(receipt.id, after: 0, deviceID: owner)
        let finished = await service.store.snapshot()
        let calls = finished.context.calls.values.filter { $0.taskID == receipt.id && $0.dispatchedAt != nil }
            .sorted { $0.reservedAt < $1.reservedAt }
        let separate = delivery?.separateChecks == true
        let limit = separate ? 3 : (input.team ? 4 : 1)
        try #require(calls.count <= limit)
        try #require(calls.allSatisfy { $0.modelID == model.id && $0.attemptID == claim.owner.attemptID })
        try #require(finished.runs.count == setup.runs.count + 1)
        let reopened = try await SubscriptionBudgetTests.subscriptionHost(host, jobClient: blocked) { "" }
        let state = await reopened.store.snapshot()
        let run = try #require(state.runs.first { $0.id == receipt.id })
        try #require(run.status == status && run.inputMessageID == receipt.inputMessageID)
        let preserved = state.context.calls.values.filter { $0.taskID == receipt.id && $0.dispatchedAt != nil }
        try #require(preserved.count == calls.count)
        let answer: String?
        let visible: Int?
        let comparisonRecord: HomeComparisonRecord?
        if withdrawal.complete {
            // The private history vanishes with its original. Count only
            // dispatches already in the ledger. Never expose a hidden reply.
            try #require(status != .completed && calls.count == limit - 1)
            try #require(!state.researchSummaries(for: owner).contains { $0.id == receipt.id })
            try #require(state.context.requests[receipt.id]?.homeResearch?.answerDigest == nil)
            answer = nil
            visible = nil
            comparisonRecord = nil
        } else {
            let detail = try await reopened.researchDetail(receipt.reference, device: owner)
            try #require(detail.summary.status == status && detail.summary.reference == receipt.reference)
            try #require(detail.summary.subagents == proposal.subagents && detail.summary.route == review.route)
            try #require(detail.summary.dispatched == !calls.isEmpty)
            try #require(detail.question == session.question && detail.materials == originals)
            try #require((detail.answer != nil) == (status == .completed))
            visible = detail.summary.requestsSent
            if input.team { try #require(visible == calls.count) }
            answer = detail.answer
            comparisonRecord = detail.comparisonRecord
        }
        try session.finishHome(.init(realtime: session.realtime, scoped: delivery == nil ? nil : true,
            separate: separate ? true : nil, legacyReplay: session.inputMode == .legacyReplay ? true : nil,
            team: input.team,
            withdrawS1: input.withdrawal == "S1", withdrawS2: input.withdrawal == "S2",
            withdrawn: withdrawal.complete ? input.withdrawal : nil, taskID: receipt.id, status: status, answer: answer,
            comparisonRecord: comparisonRecord, subagents: receipt.subagents, requestsSent: calls.count,
            visibleRequestsSent: visible,
            setupCalls: setup.context.calls.count, calls: calls, events: progress.events, reopenedSameTask: true))
    }
}
#endif
