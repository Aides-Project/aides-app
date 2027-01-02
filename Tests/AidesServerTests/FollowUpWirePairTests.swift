import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Synchronization
import Testing

/// Use the real queue, gateway and local retry. Only inference is scripted:
/// neither the main answer nor the queued question supplies the new values.
struct FollowUpWirePairTests {
    enum Delivery: Sendable { case question, mixed, inFlight }

    @Test(arguments: [Delivery.question, .mixed, .inFlight], [false, true])
    func queuedReplyKeepsOrDropsTheWholeExchange(_ delivery: Delivery, _ overflow: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let store = f.service.store
        let library = try await ReviewTestLibrary(root: f.root, store: store)
        let model = try #require(await store.snapshot().app.models.first { $0.kind == .mlx && $0.canRun })
        let original = "为展览写一句欢迎语。入口是 EA41，座位是 SV81。"
        let question = "58 加 79 等于多少？"
        let update = "入口改为 EU25，座位改为 SZ62。"
        let mixed = delivery != .question
        let inFlight = delivery == .inFlight
        let steer = "插问：" + question + (mixed ? "再继续原任务，" + update : "")
        let next = mixed ? "刚才更正后的入口和座位分别是什么？" : "刚才插问的答案是什么？"
        let side = "137。"
        let main = "欢迎来到春日展览。署名 WQ47。"
        let final = side + "\n\n" + main
        let message = NewMessage(text: original, modelID: model.id, approveCloud: false,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
            toolkitResourceID: nil, toolkitMailAccountID: nil, requestID: UUID())
        _ = try await f.service.message(in: f.chat.id, input: message, deviceID: f.owner)
        let parent = try #require(try await store.claimQueuedReply())
        @Sendable func submit() async throws {
            try await f.sendFollowUp(to: parent, mode: .steer, steer)
            try await f.sendFollowUp(to: parent, mode: .queue, next, by: f.owner)
            #expect(try await store.claimQueuedReply() == nil)
        }
        if !inFlight { try await submit() }

        let offersPresentation = ChatProjection.available
        let attemptsUntilTrimmed = offersPresentation ? 3 : 2
        let expectedAttempts = overflow ? attemptsUntilTrimmed : 1
        let calls = Mutex<[String]>([])
        let transport = ModelClient(exchange: { _ in throw ModelExecutionError.unavailable },
            exchangeLines: { _, _ in throw ModelExecutionError.unavailable },
            localGenerate: { request, _, emit in
                let input = request.context
                let body = try input.reviewableText()
                #expect(!body.contains("DISCARDED-M82"))
                let result: String
                if input.blocks.contains(where: { $0.kind == .progress && $0.label.hasPrefix("Lookup ") && $0.label.hasSuffix(" · catalog") }) {
                    #expect(!body.contains(side) && !body.contains("EU25") && !body.contains("SZ62"))
                    result = #"{"action":"answer"}"#
                } else if input.currentMessage.text == next {
                    let attempt = calls.withLock { steps in
                        steps.append("queue")
                        return steps.filter { $0 == "queue" }.count
                    }
                    // Drop the optional presentation first when enabled, then
                    // remove both sides of the exchange in the next refit.
                    try #require(attempt <= expectedAttempts)
                    let trimmed = attempt == attemptsUntilTrimmed
                    #expect(request.allowsPresentationFallback == (offersPresentation && attempt == 1))
                    #expect(input.localOnly)
                    let history = try input.renderedHistory()
                    let current = try input.currentTextWithReferences()
                    #expect(input.currentMessage.role == .user && input.userUpdates.isEmpty)
                    #expect(current.contains(next))
                    for marker in ["EA41", "SV81", "EU25", "SZ62", question, side, "WQ47"] {
                        #expect(!input.applicationInstructions.contains(marker) && !current.contains(marker))
                        if trimmed { #expect(!body.contains(marker)) }
                    }
                    #if canImport(MLX)
                    let messages = try MLXRuntime.chatMessages(for: input)
                    let roles = trimmed ? ["system", "user"] : ["system", "user", "assistant", "user"]
                    #expect(messages.map(\.role.rawValue) == roles)
                    let contents = [input.applicationInstructions] + history.map(\.text) + [current]
                    #expect(messages.map(\.content) == contents)
                    #endif
                    if trimmed {
                        #expect(overflow && history.isEmpty)
                        result = "NONE"
                    } else {
                        try #require(history.count == 2)
                        #expect(history.compactMap(\.sourceMessageID) == [parent.origin, parent.run.id])
                        // Saved chat messages carry source IDs. The fitted request
                        // above enforces local processing for the entire turn.
                        #expect(history.allSatisfy { $0.localOnly == nil })
                        #expect(history[0].role == .user && history[1].role == .assistant)
                        let user = try ModelContext.priorUserText(original, updates: [steer])
                        #expect(history[0].text == user && history[1].text == final)
                        let pieces = [original, steer, side, main, next]
                        var remaining = body[...]
                        for piece in pieces {
                            let range = try #require(remaining.range(of: piece))
                            remaining = remaining[range.upperBound...]
                            #expect(body.components(separatedBy: piece).count == 2)
                        }
                        if overflow { throw MLXRuntimeError.contextExceeded }
                        result = mixed ? "EU25，SZ62。" : side
                    }
                } else {
                    #expect(input.currentMessage.text == original && !body.contains(next))
                    let first = calls.withLock { $0.append("main"); return $0.count == 1 }
                    if inFlight && first {
                        #expect(input.userUpdates.isEmpty)
                        await emit("DISCARDED-M82")
                        try await submit()
                        result = "DISCARDED-M82"
                    } else {
                        #expect(input.userUpdates == [steer] && body.contains(question) && !body.contains(side))
                        let start = try #require(body.range(of: original))
                        let end = try #require(body.range(of: steer))
                        #expect(start.upperBound <= end.lowerBound)
                        result = final
                    }
                }
                return ModelOutput(text: result, inputTokens: nil, outputTokens: nil)
            })
        let gateway = ModelGateway(host: f.service.host, store: store, chatGPT: f.service.chatGPT,
                                   localModels: library.library, client: transport)
        func run(_ claim: ClaimedReply) async -> WorkStatus {
            await AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
                registry: .init(workspace: f.service.host.directory), useLoop: true).run()
        }
        try #require(await run(parent) == .completed)
        let successor = try #require(try await store.claimQueuedReply())
        let receipts = await store.snapshot().chatState(for: f.peer).chatFollowUps
        let item = try #require(receipts.first { $0.text == steer })
        #expect(item.status == .applied && item.answer == nil)
        #expect(receipts.first { $0.text == next }?.queuedTaskID == successor.run.id)
        try #require(await run(successor) == .completed)
        let steps = inFlight ? ["main", "main"] : ["main"]
        let queued = Array(repeating: "queue", count: expectedAttempts)
        #expect(calls.withLock { $0 } == steps + queued)
    }
}
