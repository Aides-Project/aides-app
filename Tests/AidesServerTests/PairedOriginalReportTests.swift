#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Synchronization
import Testing

/// Exercise the signed pair, transport, live quote checks, reply and reopened
/// receipts without installing components or connecting to a provider.
@Suite(.serialized)
struct PairedOriginalReportTests {
    private static let texts = ["Juniper17", "Maple25"].map { $0 + String(repeating: " item", count: 185) }

    private static func output(_ index: Int, forged: Bool) throws -> String {
        let text = texts[index]
        var quotes = [600, 640, 680, 720].map { String(text.prefix($0)) }
        if forged { quotes[3] = String(texts[1 - index].prefix(720)) }
        let finding = (forged ? "RejectedResult" : "Finding\(index)") + String(repeating: " fact", count: 330)
        return try SubagentProtocol.json(["report": CJ.string(finding), "quotes": .array(quotes.map(CJ.string))])
    }

    @Test func fullFrameDecoderDoesNotRelaxQuoteOrPrivacyChecks() throws {
        let sources = [("I1", Self.texts[0])]
        let output = try Self.output(0, forged: false)
        #expect(output.utf8.count > 4096)
        #expect(throws: SubagentProtocol.Invalid.self) {
            _ = try SubagentProtocol.report(output, sources: sources, local: false)
        }
        let parsed = try SubagentProtocol.report(output, sources: sources, local: false, continuing: true)
        #expect(parsed.report.utf8.count > 1440 && parsed.quotes.count == 4)
        #expect(parsed.quotes.allSatisfy { $0.citation == "I1" && $0.text.utf8.count > 480 })
        for bad in [try Self.output(0, forged: true),
                    #"{"report":"x","quotes":[]}"#,
                    #"{"report":"x","quotes":["item","item"]}"#,
                    #"{"report":"x","quotes":["item"],"report":"y"}"#,
                    #"{"report":"x","quotes":["item"],"read":"next"}"#] {
            #expect(throws: SubagentProtocol.Invalid.self) {
                _ = try SubagentProtocol.report(bad, sources: sources, local: false, continuing: true)
            }
        }
        #expect(throws: StorageError.self) {
            _ = try SubagentProtocol.report(#"{"report":"证件号：TESTQXZ999","quotes":["item"]}"#,
                                             sources: sources, local: false, continuing: true)
        }
    }

    private struct Row: Decodable {
        let status: SubagentProgress.Stage
        let reason: SubagentProgress.Failure?
        let result: SubagentProtocol.Report?
    }

    private static func respond(_ request: URLRequest, delivery: ComparisonDelivery, forged: Bool) throws -> String {
        let frame = try Flagship.Frame(request)
        let wire = String(decoding: frame.roles, as: UTF8.self)
        #expect(frame.offers.isEmpty && !wire.contains("Withheld45") && !wire.contains("RejectedResult"))
        if wire.contains("Subagent coordinator") {
            #expect(delivery.mode == .inline && !wire.contains("MainOnly67"))
            #expect(!wire.contains(texts[0]) && !wire.contains(texts[1]))
            return #"{"action":"wait"}"#
        }
        if wire.contains("Read-only subagent") {
            let index = wire.contains(texts[0]) ? 0 : 1
            #expect(wire.contains(texts[index]) && !wire.contains(texts[1 - index]))
            #expect(!wire.contains("MainOnly67") && !wire.contains("480 UTF-8") && !wire.contains("1-3"))
            return try output(index, forged: index == 1 && forged)
        }
        #expect(wire.contains("MainOnly67") && wire.contains(texts[0]) && wire.contains(texts[1]))
        let block = try #require(frame.blocks.last)
        try #require(block.citation == "checks")
        let rows = try JSONDecoder().decode([Row].self, from: Data(block.text.utf8))
        try #require(rows.count == 2)
        let prefix = delivery.mode == .inline ? "I" : "S"
        for (i, row) in rows.enumerated() {
            if i == 1 && forged {
                #expect(row.status == .failed && row.reason == .unverified && row.result == nil)
            } else {
                let report = try #require(row.result)
                #expect(row.status == .completed && report.report.hasPrefix("Finding\(i)"))
                #expect(report.report.utf8.count > 1440 && report.quotes.count == 4)
                #expect(report.quotes.allSatisfy { $0.citation == prefix + String(i + 1) && $0.text.utf8.count > 480 })
            }
        }
        return "Compared."
    }

    @Test(arguments: [ComparisonDelivery.Mode.inline, .home], [false, true])
    func reportsBindToOneOriginalWithoutNewAuthority(_ mode: ComparisonDelivery.Mode, _ forged: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = try AidesServer.Host(environment: ["AIDES_DATA_DIR": root.appending(path: "workspace").path,
                                                     "AIDES_MODEL_CACHE_DIR": root.appending(path: "models").path])
        let blocked = ModelClient(exchange: { _ in throw ModelExecutionError.unavailable },
                                  exchangeLines: { _, _ in throw ModelExecutionError.unavailable })
        let service = try await SubscriptionBudgetTests.subscriptionHost(host, jobClient: blocked) {
            forged ? #","context_window":16384"# : #","context_window":32768"#
        }
        let owner = try await service.pair(code: host.createInvite(), name: "Fixture").deviceID
        let sub = try await SubscriptionBudgetTests.authorize(service, device: owner)
        let enabled = try await service.enableCloudConnection(#require(sub.connectionID), deviceID: owner)
        let model = try #require(enabled.chatModels.first { $0.id == sub.id })
        let route = try #require(ChatModelRoute(model, in: enabled))
        let chat = UUID()
        _ = try await service.createChat(.init(title: "Quotes", role: .task, projectID: nil,
                                               areaID: nil, id: chat), deviceID: owner)
        var draft = ComparisonDraft(question: "Check both.\nMainOnly67.\nWithheld45.", originals: Self.texts, mode: mode)
        draft.separateChecks = true
        draft.choices = [.checksAndMain, .main, .withheld]
        let delivery = try #require(draft.delivery)
        let question = delivery.question(for: .answer)
        let state = await service.store.snapshot()
        if mode == .home {
            let workspace = try #require(state.workspaceID)
            for text in Self.texts {
                _ = try await HomeResearchComparisonTests.ordinarySource(text, service: service, owner: owner, modelID: model.id)
            }
            let materials = try await service.researchSources(.init(workspaceID: workspace, chatID: chat,
                modelID: model.id, query: "item"), device: owner)
            let sources = try Self.texts.map { text in try #require(materials.first { $0.text == text }).source }
            let proposal = HomeResearchProposal(workspaceID: workspace, requestID: UUID(), chatID: chat,
                modelID: model.id, question: question, sources: sources, subagents: .v2, delivery: delivery)
            let review = try await service.researchPreview(proposal, device: owner)
            _ = try await service.researchConfirm(review, device: owner)
        } else {
            var scope = TurnSelection(revision: try #require(state.contextRevision))
            scope.lookup = true
            scope.subagents = true
            scope.modelID = model.id
            scope.connectionID = route.connectionID
            scope.credentialRevision = route.credentialRevision
            scope.preferenceRevision = state.app.settings.preferenceRevision
            scope.delivery = delivery
            let input = NewMessage(text: question, modelID: model.id, approveCloud: true,
                cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil, toolkitResourceID: nil,
                toolkitMailAccountID: nil, selection: scope, expectedRoute: route, requestID: UUID())
            _ = try await service.message(in: chat, input: input, deviceID: owner)
        }
        let claim = try #require(try await service.store.claimQueuedReply())
        let now = Mutex(ContinuousClock.now)
        let clock = LookupClock(now: { now.withLock { $0 } }, sleep: { _ in
            Issue.record("A reviewed handoff must not schedule a separate planning timer.")
            throw LookupTimedOut()
        })
        let client = ModelClient(exchange: { _ in throw ModelExecutionError.unavailable },
                                  exchangeLines: { request, receive in
            // A live response can finish after the former 35-second cutoff.
            now.withLock { $0 += .seconds(60) }
            let answer = try Self.respond(request, delivery: delivery, forged: forged)
            var bytes = 0
            for line in try HomeResearchReceiverTests.ProviderReply.text.events(answer: answer) {
                try await receive(line)
                bytes += line.count
            }
            return bytes
        })
        let gateway = ModelGateway(host: host, store: service.store, chatGPT: service.chatGPT,
                                   localModels: service.localModels, client: client)
        let runtime = AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
                                   registry: .init(workspace: host.directory), clock: clock, useLoop: true)
        try #require(await runtime.run() == .completed)
        let reopened = try await SubscriptionBudgetTests.subscriptionHost(host, jobClient: blocked) { "" }
        #expect(try await reopened.store.claimQueuedReply() == nil)
        let snapshot = await reopened.store.snapshot()
        let pin = try #require(snapshot.context.requests[claim.run.id])
        #expect(!pin.continuingTeam && pin.teamCallCount == nil)
        let calls = snapshot.context.calls.values.filter { $0.taskID == claim.run.id }
        #expect(calls.filter { $0.purpose == .reply }.count == 1)
        #expect(calls.count == 3 || (mode == .inline && calls.count == 4))
        let workers = calls.filter { $0.subagent?.id != nil }
        #expect(workers.count == 2 && workers.allSatisfy { $0.receivedAt != nil && $0.teamResultDigest == nil })
        let digests = try (0..<2).map { i in
            try TaskBasis.fingerprint(SubagentProtocol.object(Self.output(i, forged: i == 1 && forged), byteLimit: nil))
        }
        #expect(Set(workers.compactMap { $0.inlineResultDigest ?? $0.researchResultDigest }) == Set(digests))
    }
}
#endif
