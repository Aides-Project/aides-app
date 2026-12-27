import Foundation
import Testing
@testable import AidesCore

struct ProjectEditResultsTests {
    @Test func reviewUsesItsOwnBoundaryAndCannotSupplyExecutionAuthority() throws {
        let files = (0..<ProjectEditBudget.hardItems).map { _ in UUID() }
        let review = ProjectEditReviewRequest(revision: 5, id: UUID(), fingerprint: String(repeating: "b", count: 64),
                                              sequence: 1, selected: files)
        let encoded = try AppJSON.encoder().encode(review)
        #expect(try AppJSON.decoder().decode(ProjectEditReviewRequest.self, from: encoded) == review)
        let legacy = ProjectEditDecision(id: review.id, fingerprint: review.fingerprint, sequence: 1, selected: files)
        #expect(throws: (any Error).self) {
            try AppJSON.decoder().decode(ProjectEditDecision.self, from: AppJSON.encoder().encode(legacy))
        }
        for field in ["automatic", "target", "approver", "folder", "body", "path", "decision"] {
            let payload = "{\"\(field)\":true," + String(decoding: encoded, as: UTF8.self).dropFirst()
            #expect(throws: (any Error).self) {
                try AppJSON.decoder().decode(ProjectEditReviewRequest.self, from: Data(payload.utf8))
            }
        }
    }

    @Test func reverseRequiresExactSelectionAndNeverAcceptsApply() throws {
        let one = UUID()
        func reverse(_ selected: [UUID], action: ProjectEditDirection = .undo, revision: Int = 1) throws
            -> ProjectEditReverseRequest {
            let value = ProjectEditReverseRequest(id: UUID(), revision: revision, action: action, selected: selected)
            return try AppJSON.decoder().decode(ProjectEditReverseRequest.self, from: AppJSON.encoder().encode(value))
        }
        #expect(try reverse([one]).selected == [one])
        #expect(try reverse([one], action: .redo).action == .redo)
        #expect(throws: (any Error).self) { try reverse([]) }
        #expect(throws: (any Error).self) { try reverse([one, one]) }
        #expect(throws: (any Error).self) { try reverse([one], action: .apply) }
        #expect(throws: (any Error).self) { try reverse([one], revision: 0) }
        #expect(throws: (any Error).self) { try reverse((0...ProjectEditBudget.hardItems).map { _ in UUID() }) }
    }
}
