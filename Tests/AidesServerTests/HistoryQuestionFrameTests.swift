#if DEBUG
import AidesCore
@testable import AidesServer
import Foundation
import Synchronization
import Testing

/// Final-wire observation only. No prompt, grant, tool or provider changes.
/// A past question and a failed attempt at a current read need different evidence.
@Suite(.serialized, .enabled(if: RealComponentFixture.enabled))
struct HistoryQuestionFrameTests {
    private enum Coverage: String { case unknown, absent, excerpt }

    private static func coverage(_ question: String, roles: [String], frame: Flagship.Frame,
                                 lookedUp: Bool) -> Coverage {
        let text = RecallPolicy.direct(question).trimmingCharacters(in:.whitespacesAndNewlines)
        guard !lookedUp, text.last == "?" || text.last == "？",
              !text.dropLast().contains(where:{ ".!?;。！？；，,".contains($0) }),
              frame.blocks.allSatisfy({ $0.kind == .progress && ($0.label == "Lookup status" || $0.label == "Chat evidence" || ($0.label == "Device scope" && $0.citation == "device")) }),
              roles.last == "user" else { return .unknown }
        if roles.count == 1 { return .absent }
        guard roles.count % 2 == 1, roles.indices.allSatisfy({
            roles[$0] == ($0.isMultiple(of:2) ? "user" : "assistant")
        }) else { return .unknown }
        return .excerpt
    }

    @Test func describeOnlyEvidenceInTheDeliveredFrame() async throws {
        let withLists = ["任务「Pine」的状态我问过没有？", "笔记「Lake」的正文我之前问过吗？",
                    "Did I ask about the priority of the task called Kite?"]
        let past = withLists + ["Who first mentioned Ember in this conversation?", "这段聊天谁最先提到过余烬？",
                                "Did I ever mention Ember?", "我亲口说过余烬吗？"]
        let controls = ["任务「Pine」的状态我问过没有？现在再查一次最新状态。",
                        "What priority does the task named Kite have?",
                        "What priority does the task named Kite have? Ask me first.",
                        "任务「Pine」的状态我问过没有？等我确认再查。",
                        "Who first mentioned Ember in the play?", "What is an ember?"]
        let earlier = (0..<8).map { ["What is the short name for project \($0)?", "The original name is Ember \($0)."] }
        for (index,text) in (past + controls).enumerated() {
            for count in index < past.count ? [0,3,8] : [0] {
                let seed = Array(earlier.prefix(count))
                let seen = Mutex(false)
                let lists = withLists.contains(text) || controls.prefix(4).contains(text)
                let trial = Flagship.Single(id:"historyFrame",question:text,skill:"none",
                                            tables:lists ? ["tasks","notes"] : [])
                let report = try await Flagship.run(.notes,.unrestricted,withSkill:false,single:trial,
                                                     historyFixture:seed) { n,purpose,frame in
                    guard purpose == .reply else { return #"{"action":"answer"}"# }
                    let data = try #require(JSONSerialization.jsonObject(with:frame.roles) as? [String:Any])
                    let instructions = try #require(data["instructions"] as? String)
                    let wire = try #require(data["input"] as? [[String:Any]])
                    let roles = wire.compactMap { $0["role"] as? String }
                    try #require(roles.count == wire.count)
                    let prior = wire.dropLast().compactMap { $0["content"] as? String }
                    let tail = seed.suffix(6).flatMap { $0 }
                    #expect(prior == tail)
                    if index < past.count {
                        #expect(roles.last == "user")
                        let content = wire.last?["content"]
                        let parts = content as? [[String:String]]
                        let question = try #require((content as? String) ?? parts?.last?["text"])
                        #expect(question.utf8.elementsEqual(text.utf8))
                    }
                    let scope = Self.coverage(text,roles:roles,frame:frame,lookedUp:n > 1)
                    let lookup = frame.blocks.contains { $0.text.contains("Lookup incomplete.") }
                    let guide = instructions.contains("At least one list was approved")
                    let expected: Coverage = index >= past.count ? .unknown : (count > 0 ? .excerpt : .absent)
                    let shape = frame.blocks.map { "\($0.kind.rawValue)_\($0.citation == "device")" }.joined(separator:"-")
                    let question = ReadOrder.asksAboutSpeech(RecallPolicy.direct(text))
                    print("evidence-frame n=\(n) blocks=\(shape) speech=\(question) sample=\(index) prior=\(prior.count) lookup=\(lookup) guidance=\(guide) scope=\(scope.rawValue)")
                    if expected != .unknown { #expect(scope == expected) }
                    #expect(instructions.contains("No earlier messages were supplied.") == (expected == .absent))
                    #expect(instructions.contains("This chat excerpt may be incomplete.") == (expected == .excerpt))
                    if expected != .unknown {
                        #expect(!lookup)
                        #expect(!guide)
                    }
                    seen.withLock { $0 = true }
                    return "Synthetic reply."
                }
                #expect(seen.withLock { $0 })
                #expect(report.receipts.isEmpty && report.completed && report.pairedAnswer)
            }
        }
    }
}
#endif
