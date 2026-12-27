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

extension ProjectEditResultsTests {
    @Test func pagedDiffKeepsUTF8BoundariesAndShowsEveryLogicalLine() throws {
        let long = String(repeating: "英😀", count: 24_000)
        let input = long + "\r\n" + String(repeating: "sample\r", count: 1024) + "tail"
        var rows = [ProjectEditLine]()
        var cursor: Int? = 0
        let file = UUID()
        while let offset = cursor {
            let page = try ProjectLineDiff.page(before: nil, after: input, file: file, revision: 12, offset: offset)
            #expect(page.file == file && page.revision == 12)
            #expect(page.rows.first?.id == offset && page.rows.count <= 512)
            #expect(page.next == nil || (page.next ?? 0) > offset)
            rows += page.rows
            cursor = page.next
        }
        #expect(rows.filter { $0.new == 1 }.map(\.text).joined() == long)
        #expect(rows.last(where: { $0.new == 1 })?.ending == "CRLF")
        #expect(rows.filter { !$0.continued }.compactMap(\.new) == Array(1...1026))
        #expect(rows.filter { $0.ending == "CR" }.count == 1024)
        #expect(rows.last?.ending == "" && rows.last?.text == "tail")
        for invalid in [-1, 1, .max] {
            #expect(throws: (any Error).self) {
                try ProjectLineDiff.page(before: nil, after: input, file: file, revision: 12, offset: invalid)
            }
        }
    }
}
