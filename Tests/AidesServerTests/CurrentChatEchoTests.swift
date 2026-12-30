import AidesCore
@testable import AidesServer
import Foundation
import Testing

/// Real completion bookkeeping, two paired devices, synthetic local replies.
/// The indexed walk must return exactly the independent walk's answer.
struct CurrentChatEchoTests {
    @Test func ancestorChecksDoNotCrossASnapshotOrAnOmission() async throws {
        let fixture = try await OperationFixture()
        defer { fixture.cleanup() }
        let conversation = ContinuityConversation(fixture: fixture)
        let a = try await conversation.reply("The bicycle tag is JM620.", answer: "Noted.")
        let b = try await conversation.reply("The boat tag is XR735.", answer: "Understood.")
        let copied = try await conversation.reply("请列出两个标签。", answer: "Bicycle JM620. Boat XR735.")
        let repeated = try await conversation.reply("Repeat the bicycle tag.", peer: true, answer: "Use JM620.")
        let other = try await conversation.reply("The desk code is JM620.", answer: "Desk code JM620.")
        let source = a.claim.run.id, second = b.claim.run.id
        let pair = copied.claim.run.id, end = repeated.claim.run.id, separate = other.claim.run.id
        let snapshot = await fixture.service.store.snapshot()
        let chat = try #require(snapshot.app.chats.first { $0.id == fixture.chat.id })
        try #require(Set(snapshot.context.requests[pair]?.echoOrigins ?? []) == [source, second])
        try #require(snapshot.context.requests[end]?.echoOrigins == [pair])
        try #require(snapshot.context.requests[separate]?.echoOrigins == nil)

        func check(_ state: ServerState, expected: Bool) throws {
            let index = try #require(CurrentChatPositions(state, chat: chat.id, count: 32))
            try CurrentChatPositions.$current.withValue(index) {
                let pass = try #require(CurrentChatPositions.copies(in: chat, state: state))
                let legacy = state.excludedLegacyCopies(in: chat)
                for order in [[end, pair, separate, end], [second, source, pair, end, separate]] {
                    for id in order {
                        let result = pass.permits(id)
                        #expect(result == state.permitsEcho(id, legacy: legacy))
                        if id == pair || id == end { #expect(result == expected) }
                        if id == separate { #expect(result) }
                    }
                }
                // A full-chain success must never cover a narrower forward pass.
                #expect(!state.permitsEcho(pair, replayed: [second: 1], legacy: legacy))
                #expect(!state.permitsEcho(end, replayed: [:], legacy: legacy))
            }
        }
        try check(snapshot, expected: true)
        let old = try #require(CurrentChatPositions(snapshot, chat: chat.id, count: 32))
        try CurrentChatPositions.$current.withValue(old) {
            let pass = try #require(CurrentChatPositions.copies(in: chat, state: snapshot))
            try #require(pass.permits(end))
        }
        for change in 0...3 {
            var broken = snapshot
            switch change {
            case 0: broken.context.requests[pair]?.echoDigest = nil
            case 1: broken.context.requests[pair]?.echoOrigins = [second]
            case 2: broken.context.traces[source] = nil
            default: broken.context.requests[second] = nil
            }
            #expect(broken.app.revision == snapshot.app.revision)
            #expect(broken.contextRevision == snapshot.contextRevision)
            CurrentChatPositions.$current.withValue(old) {
                #expect(CurrentChatPositions.copies(in: chat, state: broken) == nil)
            }
            try check(broken, expected: false)
        }
        for excluded in [true, false] {
            try await fixture.service.store.update { state in
                try state.editMemory(.init(state.contextRevision ?? 0, .exclude(a.claim.origin, excluded)),
                                     device: fixture.peer)
            }
            let live = await fixture.service.store.snapshot()
            CurrentChatPositions.$current.withValue(old) {
                #expect(CurrentChatPositions.copies(in: chat, state: live) == nil)
            }
            try check(live, expected: false)
        }
    }
}
