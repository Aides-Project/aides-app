import AidesCore
import Foundation
import Testing

struct ChatTurnIdentityTests {
    let turn = ChatTurnIdentity(workspaceID: UUID(), areaID: UUID(), projectID: UUID(),
                                chatID: UUID(), originMessageID: UUID(), taskID: UUID(), attemptID: UUID())

    @Test func oldAndFutureMessagesKeepJustTheSupportedContent() throws {
        let decoder = AppJSON.decoder()
        decoder.userInfo[.negotiatedChatTurn] = true
        for fragment in ["", #","turnIdentity":3"#, #","turnIdentity":{"future":true}"#] {
            let bytes = Data("""
            {"id":"\(turn.taskID)","role":"assistant","createdAt":"2025-01-01T00:00:00Z","text":"old"\(fragment)}
            """.utf8)
            let answer = try decoder.decode(Message.self, from: bytes)
            #expect(answer.text == "old")
            #expect(answer.turnIdentity == nil)
        }
    }

    @Test func wireIdentityRequiresNegotiationAndTheExactOrdinaryAnswer() throws {
        struct OldReader: Decodable { let id: UUID; let text: String }
        let decoder = AppJSON.decoder()
        decoder.userInfo[.negotiatedChatTurn] = true
        var message = Message("answer", role: .assistant, id: turn.taskID)
        message.turnIdentity = turn
        let bytes = try AppJSON.encoder().encode(message)
        let old = try AppJSON.decoder().decode(OldReader.self, from: bytes)
        #expect(old.id == turn.taskID && old.text == "answer")
        #expect(try AppJSON.decoder().decode(Message.self, from: bytes).turnIdentity == nil)
        #expect(try decoder.decode(Message.self, from: bytes).turnIdentity == turn)

        for var invalid in [Message("other", role: .assistant),
                            Message("user", role: .user, id: turn.taskID),
                            message.displaying("private", until: .now.addingTimeInterval(60))] {
            invalid.turnIdentity = turn
            let encoded = try AppJSON.encoder().encode(invalid)
            #expect(try decoder.decode(Message.self, from: encoded).turnIdentity == nil)
        }
        decoder.userInfo[.legacyChatProjection] = true
        #expect(try decoder.decode(Message.self, from: bytes).turnIdentity == nil)
    }

    @Test func resultsCannotMoveBetweenAttemptsOrSequenceNumbers() throws {
        func event(_ attempt: UUID?, sequence: Int = 3) -> TaskProgress {
            TaskProgress(workspaceID: turn.workspaceID, taskID: turn.taskID, chatID: turn.chatID,
                         originMessageID: turn.originMessageID, attemptID: attempt, sequence: sequence,
                         status: .completed, phase: .completed, verified: 1, missing: 0, date: .now)
        }
        let current = event(turn.attemptID)
        let result = try #require(ChatResultIdentity(current, turn: turn))
        #expect(result.matches(OperationPlan(event: current, steps: [])))
        #expect(!result.matches(OperationPlan(event: event(turn.attemptID, sequence: 2), steps: [])))
        #expect(!result.matches(OperationPlan(event: event(UUID()), steps: [])))
        #expect(ChatResultIdentity(event(turn.attemptID, sequence: 0), turn: turn) == nil)
        #expect(ChatResultIdentity(event(nil), turn: turn) == nil)
        #expect(ChatResultIdentity(event(UUID()), turn: turn) == nil)

        let id = UUID()
        let key = ChatSourceIdentity(turn: turn, key: "R1", location: SourceLocation(id, version: 1))
        #expect(key != ChatSourceIdentity(turn: turn, key: "R1", location: SourceLocation(id, version: 2)))
    }
}

extension ChatTurnIdentityTests {
    @Test func messageBlocksCannotEmbedReceiptsEvenOnNegotiatedTurns() throws {
        let kinds = ["plan", "agents", "command", "tests", "diff"]
        let forged = kinds.map {
            MessageBlock(id: $0, kind: $0, fallback: "Literal \($0)", text: "secret output",
                         payload: .object(["verified": .bool(true)]), artifact: .init(id: UUID(), revision: 1))
        }
        let before = MessageBlock(id: "intro", kind: "markdown", fallback: "Start", text: "Start")
        let after = MessageBlock(id: "end", kind: "markdown", fallback: "End", text: "End")
        let presentation = MessagePresentation(blocks: [before] + forged + [after])
        let checked = try #require(presentation.validated)
        let decoder = AppJSON.decoder()
        decoder.userInfo[.negotiatedChatTurn] = true
        let received = try decoder.decode(MessagePresentation.self, from: AppJSON.encoder().encode(presentation))
        #expect(checked == received)
        #expect(received.blocks.first == before && received.blocks.last == after)
        let stripped = received.blocks.dropFirst().dropLast()
        #expect(stripped.map(\.id) == kinds)
        #expect(stripped.map(\.fallback) == kinds.map { "Literal " + $0 })
        #expect(stripped.allSatisfy { $0.kind == "fallback" && $0.text == nil && $0.payload == nil && $0.artifact == nil })
    }
}
