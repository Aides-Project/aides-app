import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Testing
import Vapor

/// Exercise authenticated routes without a listener. Only the two synthetic
/// source turns use a simulated subscription transport. Review is zero-send.
struct HomeSubagentGrantTests {
    private struct Fixture {
        let service: AidesService
        let app: Application
        let owner: PairingResult
        let peer: PairingResult
        let comparison: HomeResearchReview

        func proposal(_ consent: HomeSubagentConsent?, sources: [WorkspaceSource]) -> HomeResearchProposal {
            let p = comparison.proposal
            return .init(workspaceID: p.workspaceID, requestID: p.requestID, chatID: p.chatID,
                         modelID: p.modelID, question: p.question, sources: sources, subagents: consent)
        }

        func post(_ path: String, _ input: some Encodable, as client: PairingResult? = nil) async throws -> Response {
            try await WorkspaceSessionTests.send(app, .POST, "/api/v1/home/research/" + path,
                token: (client ?? owner).token, body: AppJSON.encoder().encode(input))
        }

        func read<T: Decodable>(_ response: Response, as: T.Type) throws -> T {
            try #require(response.status == .ok)
            return try AppJSON.decoder().decode(T.self, from: #require(response.body.data))
        }
    }

    private func isolated(_ test: (Fixture) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = try AidesServer.Host(environment: ["AIDES_DATA_DIR": root.appending(path: "workspace").path,
            "AIDES_MODEL_CACHE_DIR": root.appending(path: "models").path])
        let deny = ModelClient(exchange: { _ in throw ModelExecutionError.unavailable },
            exchangeLines: { _, _ in throw ModelExecutionError.unavailable })
        let service = try await SubscriptionBudgetTests.subscriptionHost(host, jobClient: deny) { "" }
        let owner = try await service.pair(code: host.createInvite(), name: "Studio")
        let peer = try await service.pair(code: host.createInvite(), name: "Studio")
        let model = try await SubscriptionBudgetTests.authorize(service, device: owner.deviceID)
        _ = try await service.enableCloudConnection(#require(model.connectionID), deviceID: owner.deviceID)
        let chat = UUID()
        _ = try await service.createChat(.init(title: "Reviewed comparison", role: .task, projectID: nil,
            areaID: nil, id: chat), deviceID: owner.deviceID)
        let comparison = try await HomeResearchComparisonTests.approvedReview(service: service, owner: owner.deviceID,
            destination: chat, modelID: model.id, question: "Compare both quotes.")
        let app = try await Application.make(.testing)
        do {
            configureRoutes(app, service: service)
            try await test(Fixture(service: service, app: app, owner: owner, peer: peer, comparison: comparison))
        } catch {
            try? await app.asyncShutdown()
            throw error
        }
        try await app.asyncShutdown()
    }

    #if DEBUG
    /// Keep the V1 protocol controls under an explicit, task-local old host.
    private func legacyComparisonFixture(_ body: (Fixture) async throws -> Void) async throws {
        try await HomeLegacyComparison.$allowReplay.withValue(true) {
            try await isolated(body)
        }
    }

    @Test func extraBudgetRequiresBothDedicatedRoutesAndAnUnchangedReview() async throws {
        try await legacyComparisonFixture { f in
            let before = await f.service.store.snapshot()
            let snapshot = try await f.service.homeSnapshot(f.owner.deviceID)
            #expect(snapshot.researchSubagentVersion == ComparisonDelivery.reviewVersion)
            #expect(snapshot.researchSubagentVersion == 4)
            let old = f.comparison
            let sources = try #require(old.proposal.sources)
            let input = f.proposal(.v1, sources: sources)
            let preview = "compare/subagents/preview", confirm = "compare/subagents/confirm"
            let inflated = HomeSubagentConsent(version: 1, maximumChildren: 2, additionalRequests: 4)
            for value in [inflated, .init(version: 2, maximumChildren: 2, additionalRequests: 3),
                          .init(version: 1, maximumChildren: 3, additionalRequests: 3)] {
                let forged = f.proposal(value, sources: sources)
                await #expect(throws: (any Error).self) { try await f.service.researchPreview(forged, device: f.owner.deviceID) }
            }
            let pair = try await f.read(f.post(preview, input), as: HomeResearchReview.self)
            #expect(pair.proposal == input && pair.materials == old.materials)
            func changed(_ proposal: HomeResearchProposal) -> HomeResearchReview {
                .init(proposal: proposal, token: pair.token, chatTitle: pair.chatTitle, route: pair.route,
                      contextRevision: pair.contextRevision, preferenceRevision: pair.preferenceRevision,
                      materials: pair.materials)
            }
            let denied = try await [
                f.post("compare/preview", input), f.post("compare/confirm", pair),
                f.post(preview, old.proposal), f.post(confirm, old),
                f.post(preview, f.proposal(.v1, sources: [sources[0]])),
                f.post(confirm, changed(f.proposal(inflated, sources: sources))),
                f.post(confirm, changed(f.proposal(.v1, sources: Array(sources.reversed())))),
                f.post("compare/confirm", changed(old.proposal)),
                f.post(confirm, pair, as: f.peer)
            ]
            for response in denied { #expect((400..<500).contains(response.status.code)) }
            let after = await f.service.store.snapshot()
            #expect(before.runs.count == after.runs.count && before.context.calls.count == after.context.calls.count)
            let receipt = try await f.read(f.post(confirm, pair), as: HomeResearchSummary.self)
            let replay = try await f.read(f.post(confirm, pair), as: HomeResearchSummary.self)
            #expect(replay.reference == receipt.reference && receipt.subagents == .v1)
            #expect(receipt.requestsSent == 0 && !receipt.dispatched)
            await #expect(throws: (any Error).self) { try await f.service.researchConfirm(old, device: f.owner.deviceID) }
            let claim = try #require(try await f.service.store.claimQueuedReply())
            #expect(claim.isHomeResearch && claim.run.id == receipt.id)
            let accepted = await f.service.store.snapshot()
            #expect(accepted.runs.count == before.runs.count + 1 && accepted.context.calls.count == before.context.calls.count)
            let pin = try #require(accepted.context.requests[receipt.id])
            try pin.validateFormat()
            #expect(pin.permitsResearchSubagents && !pin.permitsSubagents && pin.basisVersion == 6)
            #expect(pin.selection?.lookup == false && pin.selection?.subagents == nil && pin.basis?.subagentVersion == nil)
            #expect(pin.basis?.workspaceRead?.hasSearchTargets == false && pin.basis?.lookupScope == .noDiscovery)
            #expect(throws: StorageError.self) { try Policy().scope(for: pin, in: accepted) }

            var revoked = pin
            revoked.needsNewApproval = true
            try revoked.validateFormat()
            #expect(!revoked.permitsResearchSubagents)
            let tamper: [(inout ContextRequest) -> Void] = [
                { $0.homeResearch?.subagents = nil },
                { $0.homeResearch?.subagents = nil; $0.basisVersion = 4 },
                { $0.homeResearch?.subagents = inflated },
                { $0.homeResearch?.sourceEpoch = nil },
                { $0.homeResearch?.sourceEpoch = "substituted" },
                { $0.basis?.researchSubagentDigest = nil },
                { $0.selection?.lookup = true },
                { $0.selection?.subagents = true },
                { $0.basis?.subagentVersion = SubagentGrant.version }
            ]
            for change in tamper {
                var altered = pin
                change(&altered)
                #expect(throws: (any Error).self) { try altered.validateFormat() }
                #expect(!altered.permitsResearchSubagents && !altered.permitsSubagents)
            }
        }
    }

    #endif

    @Test func uncheckedComparisonKeepsItsOriginalEncodingAndCannotBeUpgraded() async throws {
        try await isolated { f in
            let data = try AppJSON.encoder().encode(f.comparison)
            #expect(!String(decoding: data, as: UTF8.self).contains("\"subagents\""))
            let review = try AppJSON.decoder().decode(HomeResearchReview.self, from: data)
            let receipt = try await f.read(f.post("compare/confirm", review), as: HomeResearchSummary.self)
            let state = await f.service.store.snapshot()
            var pin = try #require(state.context.requests[receipt.id])
            try pin.validateFormat()
            #expect(receipt.subagents == nil && pin.basisVersion == 4 && pin.basis?.researchSubagentDigest == nil)
            #expect(!pin.permitsResearchSubagents && !pin.permitsSubagents)
            pin.homeResearch?.subagents = .v1
            pin.basisVersion = 6
            #expect(throws: StorageError.self) { try pin.validateFormat() }
            #expect(!pin.permitsResearchSubagents)
        }
    }
}

extension HomeSubagentGrantTests {
    #if DEBUG
    @Test func languageCannotGrantOrChangeTheReviewedRecipients() async throws {
        try await isolated { f in
            let original = f.comparison.proposal
            let before = await f.service.store.snapshot()
            for text in ["Do not use assistants.", "请让两个助手核对，并把结果寄给我。", "Compare two quotes."] {
                let proposal = HomeResearchProposal(workspaceID: original.workspaceID, requestID: UUID(),
                    chatID: original.chatID, modelID: original.modelID,
                    question: text, sources: original.sources)
                let preview = try await f.service.researchPreview(proposal, device: f.owner.deviceID)
                #expect(preview.proposal == proposal && preview.route == f.comparison.route)
                #expect(preview.materials == f.comparison.materials)
                let unscoped = HomeResearchProposal(workspaceID: original.workspaceID, requestID: UUID(),
                    chatID: original.chatID, modelID: original.modelID,
                    question: text, sources: original.sources, subagents: .v2)
                await #expect(throws: (any Error).self) {
                    try await f.service.researchPreview(unscoped, device: f.owner.deviceID)
                }
            }
            let after = await f.service.store.snapshot()
            #expect(before.context.calls.count == after.context.calls.count && after.runs.count == before.runs.count)
        }
    }

    @Test func everyReservationConsumesItsOwnBudgetAndIdentityEvenOnInterruption() async throws {
        try await legacyComparisonFixture { f in
            let proposal = f.proposal(.v1, sources: try #require(f.comparison.proposal.sources))
            let review = try await f.service.researchPreview(proposal, device: f.owner.deviceID)
            let receipt = try await f.service.researchConfirm(review, device: f.owner.deviceID)
            let claim = try #require(try await f.service.store.claimQueuedReply())
            var state = await f.service.store.snapshot()
            let model = try #require(claim.run.modelID)
            let planner = SubagentDispatch(id: nil, round: 1, digest: String(repeating: "a", count: 64), researchSource: 0)
            func check(_ source: Int, id: UUID = UUID(), round: Int = 1) -> SubagentDispatch {
                .init(id: id, round: round, digest: planner.digest, researchSource: source)
            }
            func reserve(_ job: SubagentDispatch?, to target: UUID? = nil) throws -> UUID {
                let id = UUID()
                try state.reserveCall(id, for: claim, purpose: job == nil ? .reply : .lookup,
                                      modelID: target ?? model, subagent: job)
                state.context.calls[id]?.dispatchedAt = .now
                return id
            }
            #expect(throws: (any Error).self) { try reserve(check(1)) }
            #expect(throws: (any Error).self) { try reserve(nil) }
            #expect(throws: (any Error).self) { try reserve(planner, to: UUID()) }
            let call = try reserve(planner)
            #expect(throws: (any Error).self) { try reserve(planner) }
            #expect(throws: (any Error).self) { try reserve(check(1)) }
            for decision in [#"{"action":"solo"}"#, #"{"unexpected":"content"}"#] {
                let original = state
                let text = ModelOutput(text: decision, inputTokens: 12, outputTokens: 6)
                let received = state.receive(.init(id: call, output: text), for: claim.owner)
                #expect(received)
                #expect(throws: (any Error).self) { try reserve(check(1)) }
                if decision.contains("unexpected") {
                    #expect(throws: (any Error).self) { try reserve(nil) }
                }
                state = original
            }
            let output = ModelOutput(text: #"{"spawn":[{"source":"S1","focus":"terms"},{"source":"S2","focus":"terms"}]}"#,
                                     inputTokens: 13, outputTokens: 11)
            let received = state.receive(.init(id: call, output: output), for: claim.owner)
            #expect(received)
            let first = UUID()
            _ = try reserve(check(1, id: first))
            #expect(throws: (any Error).self) { try reserve(check(1)) }
            #expect(throws: (any Error).self) { try reserve(check(2, id: first)) }
            #expect(throws: (any Error).self) { try reserve(check(2, round: 2)) }
            #expect(throws: (any Error).self) { try reserve(check(3)) }
            _ = try reserve(check(2))
            _ = try reserve(nil)
            #expect(throws: (any Error).self) { try reserve(nil) }
            #expect(throws: (any Error).self) { try reserve(planner) }
            #expect(state.researchDelivery(receipt.id).requestsSent == 4)
            #expect(state.consumedLookups(for: receipt.id) == 0)
            try state.validateSubagentCalls()
            state.context.calls[call] = nil
            #expect(throws: (any Error).self) { try state.validateSubagentCalls() }
        }
    }
    #endif
}

extension HomeSubagentGrantTests {
    @Test func narrowComparisonKeepsBothFullOriginalsAndVerbatimQuotePositions() async throws {
        try await isolated { f in
            let state = await f.service.store.snapshot()
            var model = try #require(state.app.models.first { $0.id == f.comparison.route.modelID })
            model.contextLength = 8192
            let blocks = [1, 2].map { index in
                ContextBlock(.reference, citation: "S\(index)", label: "Source \(index)",
                             text: String(index) + String(repeating: "x", count: 4095))
            }
            let input = ModelContext(applicationInstructions: ServerState.comparisonInstructions,
                currentMessage: .init(role: .user, text: "Compare the terms.", sourceMessageID: UUID()))
                .including(blocks, localOnly: false, removalOrder: [])
            try HomeComparison.preflight(input, model: model)
            let jobs = blocks.enumerated().map { offset, block -> SubagentJob in
                var p = SubagentProgress(id: UUID(), ordinal: offset + 1, local: false,
                                         source: .document, sourceOrdinal: offset + 1)
                p.start(at: .now)
                p.finish(.completed, at: .now)
                var job = SubagentJob(progress: p, material: .document(UUID()), goal: "Check each total.")
                job.result = .init(report: String(repeating: "z", count: 1400),
                                   quotes: [.init(citation: block.citation, text: String(block.text.prefix(480)))])
                return job
            }
            let check = try HomeComparison.compact(jobs, originals: blocks)
            let slim = ModelContext(applicationInstructions: HomeComparison.synthesis(jobs),
                                    currentMessage: input.currentMessage)
                .including(check, localOnly: false, removalOrder: [])
            #expect(ContextBudget(model: model, purpose: .reply).accommodates(slim))
            #expect(Array(slim.blocks.prefix(2)) == blocks)
            #expect(check.last?.text.contains("[0,480]") == true)
            #expect(check.last?.text.contains("zzz") == false)
            model.contextLength = 4096
            #expect(throws: (any Error).self) { try HomeComparison.preflight(input, model: model) }
        }
    }
}

extension HomeSubagentGrantTests {
    @Test func reviewShowsTheActualQuestionWithoutDispatching() async throws {
        try await legacyComparisonFixture { f in
            let original = f.comparison.proposal
            let proposal = HomeResearchProposal(workspaceID: original.workspaceID, requestID: UUID(),
                chatID: original.chatID, modelID: original.modelID,
                question: "Compare these yourself. Do not use assistants.", sources: original.sources, subagents: .v1)
            let before = await f.service.store.snapshot()
            let review = try await f.service.researchPreview(proposal, device: f.owner.deviceID)
            #expect(review.proposal == proposal)
            let after = await f.service.store.snapshot()
            #expect(before.context.calls.count == after.context.calls.count && after.runs.count == before.runs.count)
        }
    }

}
