#if DEBUG
import AidesCore
@testable import AidesServer
import Foundation
import Testing
import Synchronization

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
        var column: String?
    }
    struct Trial: Decodable {
        let id: String
        let question: String
        let skill: String
        let tables: [String]
        let steps: [Proposal]
    }
    // Compare only single-column frames against the immutable signed fixture
    // and the projected cells actually returned. Never log column values or text.
    private struct StatusFrames: Sendable {
        var values = [[String]]()
        var planning = 0
        var extra = false

        mutating func inspect(_ frame: Flagship.Frame, reply: Bool) {
            for ref in frame.blocks where ref.kind == .reference {
                guard let data = try? JSONSerialization.jsonObject(with: Data(ref.text.utf8)) as? [String:Any],
                      let rows = data["items"] as? [[String:Any]],
                      rows.contains(where: { $0["status"] != nil }) else { continue }
                guard reply else { planning += rows.count; continue }
                let series = rows.compactMap { $0["status"] as? String }
                guard Set(data.keys) == ["items","total","revision","partial"], series.count == rows.count, rows.allSatisfy({ $0.count == 1 }),
                      ref.label.lowercased().components(separatedBy:" · ").first == "tasks" else {
                    extra = true
                    continue
                }
                values.append(series)
            }
        }

        func matches(_ receipts: [Flagship.Rows]) -> Bool {
            guard values.count == 1, receipts.count == 1, let rows = receipts.first, rows.table == "tasks",
                  rows.count > 0, rows.column == "status", rows.ids.isEmpty else { return false }
            let expected = rows.items.compactMap { $0["status"]?.stringValue }
            return expected.count == rows.count && expected == values[0]
        }
    }

    /// Optional observation for the one-filter, one-column comparison.
    /// The transport has already received the request. Do not select a
    /// response, change the proposal or log an unknown key or value.
    private struct ScalarAudit: Sendable {
        var replies = [(String, CJ)]()
        var other = false
        var progress = [CJ]()

        mutating func inspect(_ frame: Flagship.Frame, final: Bool) {
            for ref in frame.blocks where ref.kind == .reference {
                guard let value = try? JSONDecoder().decode(CJ.self, from:Data(ref.text.utf8)) else {
                    other = true
                    continue
                }
                if final { replies.append((ref.label, value)) }
                else { progress.append(value) }
            }
        }

        func observed(_ receipts: [Flagship.Rows]) -> String {
            guard !other else { return "unverified" }
            if receipts.isEmpty { return replies.isEmpty && progress.isEmpty ? "none" : "unverified" }
            guard receipts.count == 1, let receipt = receipts.first, !receipt.partial,
                  let source = RealComponentFixture.Package(rawValue:receipt.table),
                  replies.count == 1, let (label, value) = replies.first,
                  label.components(separatedBy:" · ").first == source.label,
                  receipt.total == receipt.count, receipt.ids.isEmpty,
                  value["items"] == .array(receipt.items), progress.allSatisfy({ $0 == value })
            else { return "unverified" }
            return receipt.column ?? "empty"
        }
    }

    @Test func controlled() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_COMPONENT_TRIALS"])
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        try #require(data.count <= 256_000)
        let trials = try JSONDecoder().decode([Trial].self, from: data)
        try #require((1...128).contains(trials.count))
        let inspectScalar = ProcessInfo.processInfo.environment["AIDES_COMPONENT_COLUMN_AUDIT"] == "1"
        for trial in trials {
            let row = Flagship.Single(id:trial.id, question:trial.question, skill:trial.skill, tables:trial.tables)
            try row.check()
            let proposals = trial.steps
            try #require(proposals.count <= 3)
            let columns = Mutex(StatusFrames())
            let scalar = Mutex(ScalarAudit())
            let result = try await Flagship.run(.tasks,.unrestricted,withSkill:false,single:row) { n,purpose,frame in
                if inspectScalar { scalar.withLock { $0.inspect(frame, final:purpose == .reply) } }
                columns.withLock { $0.inspect(frame, reply: purpose == .reply) }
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
                return try RealComponentFixture.proposal(action.handle,fields,column:step.column)
            }
            let menu = result.steps.first?.readTables ?? []
            let rows = result.receipts.map { $0.table + "=" + String($0.count) }
            let answer = result.steps.last?.wirePages.map(\.count) ?? []
            let offered = result.steps.flatMap(\.proposal).filter { $0 == "read_operation" }.count
            let refused = result.steps.flatMap(\.host).filter { $0 == "selector-rejected" }.count
            let audit = columns.withLock { $0 }
            if inspectScalar {
                let shape = scalar.withLock { $0.observed(result.receipts) }
                print("storage-column \(row.id) observed=\(shape)")
            }
            let verified = audit.matches(result.receipts)
            let status = audit.values.map(\.count)
            print("storage-status \(row.id) counts=\(status) matchesReceipt=\(verified) planningRows=\(audit.planning) expanded=\(audit.extra)")
            if !status.isEmpty { #expect(verified && audit.planning == 0 && !audit.extra) }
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
