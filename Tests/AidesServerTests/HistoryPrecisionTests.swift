import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct HistoryPrecisionTests {
    @Test(arguments: [
        ("A4", "Label a4 is ready", true),
        ("查 WX18", "WX18", false),
        ("甲乙丙", "甲乙 / 乙丙", false),
        ("the project", "project the", false),
        ("parcel 17", "parcel  17", false),
        ("入口", "正门入口", true),
        ("^WX.*", "WX18", false),
        ("  ", "a b", false),
        ("A" + String(repeating:"B",count:4096), "A" + String(repeating:"B",count:4096), false)
    ])
    func onlyOneCompleteLiteralCanMatch(_ query: String, _ text: String, _ matches: Bool) {
        #expect((HistoryQuery(query).score(text) > 0) == matches)
    }

    @Test func aSearchDoesNotPromoteOrBroadenConfirmedFacts() throws {
        let id = UUID()
        let scope = ResolvedScope(workspaceID: UUID(), areaID: nil, projectID: nil, chatID: id, revision: 5)
        let target = ContextNote(scope: .chat(id), topic: "Paper code", value: "使用 WX18。")
        var pending = ContextNote(scope: target.scope, topic: target.topic, value: "待定。")
        pending.status = .candidate
        var expired = target
        expired.id = UUID()
        expired.expires = .distantPast
        let unrelated = ContextNote(scope: .chat(UUID()), topic: target.topic, value: "Other chat.")
        let noise = (0..<22).map { ContextNote(scope: target.scope, topic: "Schedule \($0)", value: "The project is due.") }
        let notes = noise + [pending,expired,unrelated,target]
        func items(_ query: String?) throws -> [UUID] {
            let source = NoteSource(notes: notes, query: query, cutoff: 5, excluded: [])
            return try source.items(in: scope, purpose: .reply, budget: 8192).map(\.source.id)
        }
        #expect(try items("WX18") == [target.id])
        #expect(try items("paper code") == [target.id])
        #expect(try items("What is the project paper code?").isEmpty)
        #expect(try items("请查 WX18").isEmpty)
        #expect(try items(nil).isEmpty)
        #expect(try items("schedule").count == 16)
    }
}
