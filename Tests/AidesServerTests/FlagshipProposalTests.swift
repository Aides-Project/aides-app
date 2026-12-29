#if DEBUG
import AidesCore
@testable import AidesServer
import Foundation
import Testing

/// Synthetic, offline probes. Only the listed current-table handle may be used.
/// Never substitute a different table, resubmit a refused read or emit an answer key.
@Suite(.serialized, .enabled(if: RealComponentFixture.enabled &&
    ProcessInfo.processInfo.environment["AIDES_COMPONENT_TRIALS"] != nil))
struct FlagshipProposalTests {
    struct Proposal: Decodable, Sendable {
        let table: String
        var limit: Int?
        var offset: Int?
        var title: String?
    }
    struct Trial: Decodable {
        let id: String
        let question: String
        let skill: String
        let tables: [String]
        let steps: [Proposal]
    }
    @Test func controlled() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_COMPONENT_TRIALS"])
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        try #require(data.count <= 256_000)
        let trials = try JSONDecoder().decode([Trial].self, from: data)
        try #require((1...128).contains(trials.count))
        for trial in trials {
            let row = Flagship.Single(id:trial.id, question:trial.question, skill:trial.skill, tables:trial.tables)
            try row.check()
            let proposals = trial.steps
            try #require(proposals.count <= 3)
            let result = try await Flagship.run(.tasks,.unrestricted,withSkill:false,single:row) { n,purpose,frame in
                if purpose == .reply { return "Controlled response." }
                let stop = #"{"action":"answer"}"#
                guard proposals.indices.contains(n - 1) else { return stop }
                let step = proposals[n - 1]
                let actions = frame.reads.filter {
                    let name = $0.name.components(separatedBy:" · ").first?.lowercased()
                    return name == step.table || name == "aides " + step.table
                }
                guard actions.count == 1, let action = actions.first else { return stop }
                var fields: [String:CJ] = [:]
                if let limit = step.limit { fields["limit"] = .int(limit) }
                if let offset = step.offset { fields["offset"] = .int(offset) }
                if let title = step.title { fields["filter"] = .object(["title":.string(title)]) }
                return try RealComponentFixture.proposal(action.handle,fields)
            }
            let menu = result.steps.first?.readTables ?? []
            let rows = result.receipts.map { $0.table + "=" + $0.ids.joined(separator:"+") }
            let answer = result.steps.last?.wirePages.flatMap(\.ids) ?? []
            let offered = result.steps.flatMap(\.proposal).filter { $0 == "read_operation" }.count
            let refused = result.steps.flatMap(\.host).filter { $0 == "selector-rejected" }.count
            print("storage-fields \(row.id) titleCounts=\(result.steps.last?.wireTitleCounts ?? []) matches=\(result.steps.last?.wireMatches ?? [])")
            print("storage-phase \(row.id) clarify=\(result.asksForDevice) organize=\(result.organisesFiles) host=\(result.steps.flatMap(\.host))")
            print("storage-control \(row.id) menu=\(menu) offered=\(offered) refused=\(refused) receipts=\(rows) final=\(answer) phases=\(result.events)")
            #expect(result.completed && result.pairedAnswer && result.answerMatchesWire)
            #expect(result.receipts.allSatisfy { row.tables.contains($0.table) })
            #expect(result.calls == result.received && !result.interrupted)
        }
    }
}
#endif
