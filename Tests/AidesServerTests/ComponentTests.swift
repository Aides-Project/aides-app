import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct ComponentTests {
    static let library = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appending(path: "Components/library")

    @Test func installOnceBindTwiceAndDetectTampering() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let registry = ComponentRegistry(workspace: root)
        var state = ServerState()
        try registry.install(LocalImport(at: Self.library), state: &state)
        for name in ["Coding", "Learning"] {
            let area = Area(name: name, icon: .book, sortOrder: 0)
            state.app.areas.append(area)
            try state.bind(.init(area: area.id, component: "library", kind: .connector, entry: "documents"))
        }
        #expect(registry.catalog(state).packages.count == 1)
        #expect(state.bindings?.count == 2)
        var first = try #require(state.bindings?.first)
        first.enabled = false
        try state.bind(first)
        #expect(state.bindings?.filter(\.enabled).count == 1)
        let file = registry.root.appending(path: "library/skills/review-spec/SKILL.md")
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: Self.library.appending(path: "component.json"))
        #expect(registry.catalog(state).invalid == ["library"])
        #expect(throws: (any Error).self) { try LocalImport(at: registry.root.appending(path: "library")) }
    }
}

extension ComponentTests {
    @Test func boundedBilingualSearchAndTypedRecords() throws {
        let target = Passage(location: .init(UUID()), name: "验收标准.md", text: "断网恢复 testOfflineLaunch server_id")
        let other = Passage(location: .init(UUID()), name: "Example", text: "second")
        for query in ["验收", "断", "恢复", "offline", "server_id", "testOfflineLaunch", "验收 launch"] {
            let hits = LibrarySearch(query, in: [other, target])
            #expect(hits.hits == [target])
            #expect(!hits.degraded)
        }
        #expect(LibrarySearch("missing", in: [target]).hits.isEmpty)
        let query = RecordFilter(operation: .sum, field: "qty", equals: nil)
        #expect(try query.apply(to: "qty,name\n1,a\n2,b") == "3.0")
        #expect(throws: StorageError.self) { try query.apply(to: "total\n3") }
    }
}

extension ComponentTests {
    @Test func indexCanBeDeletedOrRebuiltWithoutChangingEvidence() throws {
        let path = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        let passage = Passage(location: .init(UUID(), position: "p. 2"), name: "spec.pdf", text: "离线启动")
        for _ in 0..<2 {
            let start = ContinuousClock.now
            #expect(LibrarySearch.buildIndex([passage], at: path))
            print("FTS5 fixture build", ContinuousClock.now - start)
            #expect(LibrarySearch("离线", in: [passage], index: path).hits == [passage])
            try FileManager.default.removeItem(at: path)
            #expect(LibrarySearch("离线", in: [passage], index: path).hits == [passage])
        }
    }
}

import CoreText
import PDFKit

extension ComponentTests {
    @Test func extractsPageNumbersFromLocalPDFTextLayer() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let registry = ComponentRegistry(workspace: root)
        let output = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: 400, height: 250)
        let consumer = try #require(CGDataConsumer(data: output))
        let pdf = try #require(CGContext(consumer: consumer, mediaBox: &box, nil))
        for text in ["First page", "Offline recovery"] {
            pdf.beginPDFPage(nil)
            pdf.textPosition = CGPoint(x: 20, y: 150)
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: text))
            CTLineDraw(line, pdf)
            pdf.endPDFPage()
        }
        pdf.closePDF()
        let doc = LibraryDocument(binding: UUID(), name: "Fixture.pdf", digest: LocalImport.digest(output as Data), version: 1)
        let file = registry.file(doc.id)
        try LocalImport.makeDirectory(file.deletingLastPathComponent())
        try (output as Data).write(to: file)
        let attachmentURL = root.appending(path: "small.pdf")
        try (output as Data).write(to: attachmentURL)
        let snapshot = try ChatFileSnapshot.read(attachmentURL)
        #expect(snapshot.text?.contains("Page 2") == true)
        #expect(snapshot.text?.contains("Offline recovery") == true)
        let search = LibrarySearch("recovery", in: try registry.passages(doc))
        #expect(search.hits.first?.location.position.hasPrefix("p. 2 ") == true)
    }
}
