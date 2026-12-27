import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct ChatProjectEditReadingTests {
    private func item(_ i: Int, status: ProjectEditStatus = .verified, reason: String? = nil,
                      undone: Bool = false, added: Int? = 1, removed: Int? = 1, expires: Date? = nil) -> ProjectEditFile {
        .init(id: UUID(), operation: UUID(), order: i, kind: .modify, name: "dir/duplicate.txt",
              destination: nil, status: status, reason: reason, added: added, removed: removed, undone: undone,
              canUndo: !undone, canRedo: undone, expires: expires, action: .apply)
    }

    @Test func verifyNetCountsWithoutGroupingByPath() {
        let sample = [(3, 1), (6, 1), (8, 0), (2, 1), (3, 0), (1, 1), (6, 0)]
        let rows = sample.enumerated().map { item($0.offset, added: $0.element.0, removed: $0.element.1) }
        let read = EditReading(rows + [item(8, reason: "unchanged"), item(9, status: .unknown),
                                      item(10, status: .pending), item(11, undone: true), item(12, status: .failed)])
        #expect(read.totals == .init(added: 29, removed: 4))
        #expect(read.active == 7 && read.undone == 1 && read.incomplete == 3)
        #expect(read.pending == 1 && read.unknown == 1)
        #expect(EditReading([item(1, reason: "unchanged")]).files.isEmpty)
        #expect(EditReading(rows + [item(8, added: nil, removed: nil)]).totals == nil)
        #expect(EditReading([item(1, reason: "conflict")]).conflicts == 1)
    }

    @Test func unknownResultExpiresAtTheServerBoundary() {
        let expiry = Date.now
        let row = item(0, status: .unknown, expires: expiry)
        #expect(EditReading.offersDiff(row, now: expiry.addingTimeInterval(-1)))
        #expect(!EditReading.offersDiff(row, now: expiry))
        #expect(!EditReading.offersDiff(item(1, status: .unknown)))
    }

    @Test(arguments: [0, 1, 3, 4, 7]) func independentRowsAndWholeTurn(_ count: Int) {
        let read = EditReading((0..<count).map { item($0) })
        var disclosure = EditDisclosure()
        #expect(disclosure.visible(read).count == min(3, count))
        guard count > 0 else { return }
        disclosure.toggle(read.files[0].id)
        if count > 3 {
            disclosure.toggleMore(read)
            #expect(disclosure.visible(read).count == count)
            disclosure.toggle(read.files[3].id)
            #expect(disclosure.expanded.count == 2)
            disclosure.toggleMore(read)
            #expect(disclosure.expanded == [read.files[0].id])
        }
        disclosure.toggle(read.files[0].id)
        disclosure.toggleAll(read)
        #expect(disclosure.all(read))
        #expect(disclosure.visible(read).count == count)
        disclosure.toggleAll(read)
        #expect(disclosure.expanded.isEmpty && !disclosure.more)
        let undone = EditReading([item(1, undone: true)])
        disclosure.reconcile(undone)
        #expect(disclosure.visible(undone).isEmpty)
        disclosure.toggleAll(undone)
        #expect(disclosure.visible(undone).count == 1)
    }

    @Test func pagingPreservesLineEndingsAndNeverReusesAnotherFile() throws {
        let id = UUID()
        let before = "    same\r\n" + String(repeating: "x\n", count: 525) + "tail"
        let after = before + "\n" + String(repeating: "界", count: 9500)
        func page(_ offset: Int) throws -> ProjectEditPage {
            try ProjectLineDiff.page(before: before, after: after, file: id, revision: 3, offset: offset)
        }
        var cursor = EditPageCursor()
        let first = try page(0)
        #expect(throws: (any Error).self) { try cursor.accept(first, revision: 2, file: id) }
        #expect(throws: (any Error).self) { try cursor.accept(first, revision: 3, file: UUID()) }
        try cursor.accept(first, revision: 3, file: id)
        #expect(cursor.rows(first).first?.ending == "CRLF")
        #expect(cursor.rows(first).first?.text == "    same")
        while cursor.offset == 0 { cursor.advance(first) }
        let last = try page(cursor.offset)
        try cursor.accept(last, revision: 3, file: id)
        #expect(last.rows.contains { $0.continued })
        #expect(last.rows.contains { $0.ending == "" && $0.new == nil })
        cursor.back()
        try cursor.accept(first, revision: 3, file: id)
        #expect(cursor.rows(first).last?.id == first.rows.last?.id)
    }
}
