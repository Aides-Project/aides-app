#if DEBUG
import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

/// Offline comparison only. The experiment starts with synthetic Home
/// turns and an explicit lookup intent, never a chat catalog or a provider.
/// No heuristic here authorizes automatic extraction from arbitrary prose.
struct HomeHistoryExcerptTests {
    private enum Request {
        case lookup(String), aggregate, verbatim, complement, unclear
    }

    /// A unique key must identify exactly one row in a closed table.
    /// Validate even the lines far outside the excerpt. An amendment,
    /// exception, repeated heading or duplicate key invalidates this arm.
    private func checked(_ original: Message, version: Int, request: Request) -> HistoryExcerpt? {
        guard original.role == .user, case .lookup(let key) = request,
              original.text.utf8.count <= 16_384 else { return nil }
        let lines = original.text.split(separator: "\n", omittingEmptySubsequences: false)
        guard let header = lines.first, ["Code | Quantity | Unit", "货号 | 数量 | 单位"].contains(String(header)) else { return nil }
        var found: Int?
        var seen = Set<Substring>()
        for index in lines.indices.dropFirst() {
            guard let match = lines[index].wholeMatch(of: /([A-Z]{2}-[0-9]{4}) \| [0-9]{1,5} \| (?:kg|件)/),
                  seen.insert(match.1).inserted else { return nil }
            if match.1 == key { found = index }
        }
        guard let index = found else { return nil }
        let part = HistoryExcerpt(original, version: version, query: HistoryQuery(key))
        let related = lines[max(1, index - 1)...min(index + 1, lines.count - 1)].joined(separator: "\n")
        guard part.text.contains(header), part.text.contains(related),
              HistoryExcerpt(restoring: original, version: version, at: part.location)?.text == part.text else { return nil }
        return part
    }

    private func table(zh: Bool, amount: Int, keyRow: Int) -> Message {
        var lines = [zh ? "货号 | 数量 | 单位" : "Code | Quantity | Unit"]
        for i in 1...760 {
            let code = i == keyRow ? "AX-5301" : "TX-\(1000 + i)"
            let n = i == keyRow ? amount : 100 + i
            lines.append("\(code) | \(n) | " + (zh ? "件" : "kg"))
        }
        return Message(lines.joined(separator: "\n"), role: .user)
    }

    @Test func completeRowsCanBeRecheckedAtTheirOriginalPositions() throws {
        for zh in [false, true] {
            let instruction = zh ? "仅核对用户提供的记录。" : "Verify the records supplied by the user."
            let question = zh ? "AX-5301 在这几份记录中的数量各是多少？" : "What quantity is recorded for AX-5301 in each report?"
            func size(_ history: [ModelMessage]) throws -> Int {
                try ModelContext(applicationInstructions: instruction, history: history,
                    currentMessage: .init(role: .user, text: question, localOnly: true)).inputBytes()
            }
            for originalValue in [27, 91] {
                var whole: [ModelMessage] = []
                var focused: [ModelMessage] = []
                for (index, row) in [2, 211, 392, 610, 758].enumerated() {
                    let n = index == 0 ? originalValue : 40 + index
                    let message = table(zh: zh, amount: n, keyRow: row)
                    let part = try #require(checked(message, version: index, request: .lookup("AX-5301")))
                    #expect(part.text.contains("AX-5301 | \(n) | "))
                    #expect(HistoryExcerpt(restoring: message, version: index + 1, at: part.location) == nil)
                    #expect(HistoryExcerpt(restoring: Message(message.text, role: .user), version: index, at: part.location) == nil)
                    let response = ModelMessage(role: .assistant, text: "Proposal only.", localOnly: true)
                    let label = HistoryExcerpt.label(for: message, partial: true, dated: false)
                    whole += [.init(role: .user, text: message.text, localOnly: true, sourceMessageID: message.id), response]
                    focused += [.init(role: .user, text: label + "\n" + part.text, localOnly: true, sourceMessageID: message.id), response]
                }
                #expect(focused.map(\.role) == whole.map(\.role))
                #expect(focused.map(\.sourceMessageID) == whole.map(\.sourceMessageID))
                let before = try size(whole), after = try size(focused)
                #expect(before > 65_536 && after < 4_096)
                print("Synthetic Home lookup language=\(zh ? "zh" : "en") userTurns=5 wholeBytes=\(before) excerptBytes=\(after)")
            }
        }
    }

    @Test func aRemoteCorrectionOrExceptionInvalidatesEvenAnApparentlyCompleteMatch() throws {
        for zh in [false, true] {
            let original = table(zh: zh, amount: 27, keyRow: 127)
            let plain = HistoryExcerpt(original, version: 1, query: HistoryQuery("AX-5301"))
            let unit = zh ? "件" : "kg"
            for tail in [zh ? "更正，前述数量已撤回。" : "Correction: the preceding quantities are withdrawn.",
                         zh ? "本表不包括退货。" : "Returned goods are excluded.", "AX-5301 | 91 | \(unit)"] {
                let changed = Message(original.text + "\n" + tail, role: .user)
                if !tail.contains("AX-5301") {
                    let naive = HistoryExcerpt(changed, version: 1, query: HistoryQuery("AX-5301"))
                    #expect(plain.text == naive.text)
                }
                #expect(checked(changed, version: 1, request: .lookup("AX-5301")) == nil)
            }
            for request in [Request.aggregate, .verbatim, .complement, .unclear, .lookup("NA-0000")] {
                #expect(checked(original, version: 1, request: request) == nil)
            }
            let proposal = Message(original.text, role: .assistant)
            #expect(HistoryExcerpt.label(for: proposal, partial: true, dated: false).contains("unverified"))
            #expect(checked(proposal, version: 1, request: .lookup("AX-5301")) == nil)
        }
    }
}
#endif
