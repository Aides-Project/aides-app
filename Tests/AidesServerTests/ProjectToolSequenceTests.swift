import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct ProjectToolSequenceTests {
    @Test func stepIdentitySurvivesAttemptChangesAndRejectsOutOfRangeSteps() throws {
        let run = UUID()
        let legacy = try OperationGateway.operationID(TaskBasis.fingerprint(["project.edits", run.uuidString]))
        #expect(try ProjectToolEdit.operation(run: run, step: 0) == legacy)
        let ids = try (0..<ProjectToolEdit.maxSteps).map { try ProjectToolEdit.operation(run: run, step: $0) }
        #expect(Set(ids).count == ProjectToolEdit.maxSteps)
        #expect(try ProjectToolEdit.operation(run: run, step: 1) == ids[1])
        #expect(try ProjectToolEdit.operation(run: UUID(), step: 1) != ids[1])
        for step in [-1, ProjectToolEdit.maxSteps, Int.max] {
            #expect(throws: ProjectIO.self) { try ProjectToolEdit.operation(run: run, step: step) }
        }
    }

    @Test func allStepsAreBoundToOneCompleteOffer() throws {
        let row = #"{"ref":"F1","op":"modify","old":"one","new":"two"}"#
        let other = row.replacingOccurrences(of: "F1", with: "F2")
        func parse(_ later: String, first: String? = nil, allow: Bool = true) throws -> [[ProjectToolProposal]] {
            let wire = #"{"offer":"live","edits":[\#(first ?? row + "," + other)],"then":[\#(later)]}"#
            return try ProjectToolProposal.sequence(wire, nonce: "live", offered: ["F1", "F2"], allowSteps: allow)
        }
        let next = "[\(row)]"
        #expect(try parse(next + "," + next).map(\.count) == [2, 1, 1])
        #expect(throws: ProjectToolProposal.Invalid.self) { try parse(next, allow: false) }
        #expect(throws: ProjectToolProposal.Invalid.self) { try parse(next, first: row) }
        for bad in ["", "[]", row, next + ",[]", "[\(row),\(row)]",
                    next.replacingOccurrences(of: "F1", with: "F3"),
                    #"[{"ref":"F1","op":"delete"}]"#,
                    #"[{"ref":"F1","op":"modify","old":"a","new":"b","new":"c"}]"#,
                    Array(repeating: next, count: ProjectToolEdit.maxSteps).joined(separator: ",")] {
            #expect(throws: ProjectToolProposal.Invalid.self) { try parse(bad) }
        }
    }
}
