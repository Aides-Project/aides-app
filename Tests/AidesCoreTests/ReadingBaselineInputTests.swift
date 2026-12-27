import Foundation
import ImageIO
import Testing

/// Shared, immutable *inputs* for the delivery and recovery tests. Never
/// install the expected bytes into an active project to simulate a receipt.
struct ReadingBaselineInputTests {
    private let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().appending(path: "Fixtures/ReadingBaseline")

    @Test func sevenCalendarDaysAndSources() throws {
        let csv = try String(contentsOf: fixtures.appending(path: "week.csv"), encoding: .utf8)
        let rows = csv.split(separator: "\n").dropFirst().map { $0.split(separator: ",") }
        try #require(rows.count == 7 && rows.allSatisfy { $0.count == 3 })
        #expect(rows.map { String($0[0]) } == (21...27).map { "2026-12-\($0)" })
        let minutes = try rows.map { try #require(Int($0[2])) }
        #expect(minutes == [25, 40, 55, 20, 30, 65, 45])
        let total = minutes.reduce(0, +)
        #expect(total == 280)
        #expect(minutes.suffix(2).reduce(0, +) == 110)
        let mean = Double(total) / Double(minutes.count)
        #expect(mean == 40)
        let squares = minutes.map { Double($0) - mean }.map { $0 * $0 }.reduce(0, +)
        #expect(squares == 1600)
        #expect(abs(sqrt(squares / Double(minutes.count)) - 15.12) < 0.005)
        let check = try String(contentsOf: fixtures.appending(path: "check.sh"), encoding: .utf8)
        let values = minutes.map(String.init).joined(separator: " ")
        #expect(check.contains("for value in \(values); do"))

        struct Book: Decodable { let title: String; let progress: Int }
        let book = try JSONDecoder().decode(Book.self, from: Data(contentsOf: fixtures.appending(path: "book.json")))
        let notes = try String(contentsOf: fixtures.appending(path: "notes.md"), encoding: .utf8)
        #expect(notes.hasPrefix("# " + book.title + "\n"))
        #expect((1..<100).contains(book.progress))
        let requests = try JSONDecoder().decode([String: String].self,
            from: Data(contentsOf: fixtures.appending(path: "requests.json")))
        #expect(Set(requests.keys) == ["en", "zh"])
        #expect(requests.values.allSatisfy { $0.contains("week.csv") && $0.contains("check.sh") })
    }

    @Test func sameNameDifferentPictures() throws {
        struct Cover: Decodable { let name, png: String }
        let covers = try JSONDecoder().decode([Cover].self, from: Data(contentsOf: fixtures.appending(path: "covers.json")))
        try #require(covers.count == 3)
        #expect(covers[0].name == covers[1].name)
        let images = try covers.map { cover in
            let bytes = try #require(Data(base64Encoded: cover.png))
            let source = try #require(CGImageSourceCreateWithData(bytes as CFData, nil))
            let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
            return [image.width, image.height]
        }
        #expect(Set(images).count == covers.count)
    }

    @Test func bytePairsMatchAllSevenFileCounts() throws {
        struct Edit: Decodable { let path, before, after: String }
        let edits = try JSONDecoder().decode([Edit].self, from: Data(contentsOf: fixtures.appending(path: "edits.json")))
        let names = ["weekly.py", "templates/report.md", "tests/test_weekly.py", "charts.py",
                     "templates/cover.md", "export.py", "README.md"]
        try #require(edits.map(\.path) == names.map { "reading/" + $0 })
        let expected = [(3, 1), (6, 1), (8, 0), (2, 1), (3, 0), (1, 1), (6, 0)]
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        var added = 0, removed = 0
        for (edit, counts) in zip(edits, expected) {
            let initial = root.appending(path: edit.path)
            try FileManager.default.createDirectory(at: initial.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try Data(edit.before.utf8).write(to: initial, options: .withoutOverwriting)
            let original = try String(contentsOf: initial, encoding: .utf8)
            #expect(original == edit.before)
            // Every non-empty text ends with LF. Keep interior blank lines.
            func lines(_ text: String) -> [Substring] {
                text.split(separator: "\n", omittingEmptySubsequences: false).dropLast().map { $0 }
            }
            #expect(original.isEmpty || original.hasSuffix("\n"))
            #expect(edit.after.hasSuffix("\n"))
            let delta = lines(edit.after).difference(from: lines(original))
            #expect(delta.insertions.count == counts.0)
            #expect(delta.removals.count == counts.1)
            added += delta.insertions.count
            removed += delta.removals.count
        }
        #expect(added == 29 && removed == 4)
    }
}
