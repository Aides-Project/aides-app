import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct ChatDocumentTests {
    private func folder() throws -> URL {
        let base = try #require(realpath(FileManager.default.temporaryDirectory.path, nil))
        defer { free(base) }
        let url = URL(filePath: String(cString: base)).appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    @Test func csvQuotesNumbersAndFormulaSafety() throws {
        let data = Data("\u{FEFF}Name,Value\r\n\"Foo, \"\"Bar\"\"\",-12.4\r\n".utf8)
        let file = try ChatDocument(bytes: data, ext: "csv", name: "report.csv")
        #expect(!file.saveCSVAsText)
        guard case .table(let rows) = file.content else { Issue.record("Expected table"); return }
        #expect(rows == [["Name", "Value"], ["Foo, \"Bar\"", "-12.4"]])
        #expect(ChatDocument.rows("x,y\n\"a\nb\",") == [["x", "y"], ["a\nb", ""]])
        #expect(ChatDocument.rows("x,y\n\"a\"b,c") == nil)
        #expect(ChatDocument.rows("a,b\n\"unterminated") == nil)
        for value in ["=A1", "＝A1", " \t+A", " @evil", "one;=1", "\u{200b}text", "-cmd", "a,b,c"] {
            let unsafe = try ChatDocument(bytes: Data(("a,b\n" + value + ",1").utf8), ext: "csv", name: "s.csv")
            #expect(unsafe.saveCSVAsText)
        }
        #expect(ChatDocument.rows(String(repeating: "a,b\n", count: 2049)) == nil)
    }

    @Test func textPreservesSourceWithoutReadingLinksOrOriginalPDF() throws {
        let data = String(repeating: "📄 ***[link](https://example.invalid)*** 世界\n", count: 7_000)
        let file = try ChatDocument(bytes: Data(data.utf8), ext: "txt", name: "scan.pdf")
        guard case .text(let pages, _) = file.content else { Issue.record("Expected extracted text"); return }
        #expect(file.type == "TXT")
        #expect(pages.count > 1 && pages.joined() == data)
        #expect(pages.allSatisfy { $0.unicodeScalars.count <= 8192 })
        #expect(throws: (any Error).self) {
            _ = try ChatDocument(bytes: Data("ok".utf8), ext: "txt", name: "f\u{202e}txt")
        }
        #expect(throws: (any Error).self) {
            _ = try ChatDocument(bytes: Data("ok".utf8), ext: "txt", name: "../t")
        }
        #expect(throws: (any Error).self) {
            _ = try ChatDocument(bytes: Data("ok".utf8), ext: "docm", name: "x.docm")
        }
    }

    @Test func exactFileReadbackNoOverwriteNoExpiredOrCancelledWrite() async throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let bytes = Data("收入,支出\r\n3,7\r\n".utf8)
        let url = dir.appending(path: "result.csv")
        let destination = try ArtifactFileDestination(url, format: .csv)
        try destination.write(bytes, expiresAt: nil)
        #expect(try Data(contentsOf: url) == bytes)
        let opened = try await ChatDocument.local(url)
        #expect(opened.size == bytes.count)
        #expect(throws: (any Error).self) { try destination.write(Data("changed".utf8), expiresAt: nil) }
        #expect(try Data(contentsOf: url) == bytes)
        let target = dir.appending(path: "other.csv")
        let pending = try ArtifactFileDestination(target, format: .csv)
        #expect(throws: (any Error).self) { try pending.write(bytes, expiresAt: .distantPast) }
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try pending.write(bytes, expiresAt: nil)
        }
        await #expect(throws: (any Error).self) { try await cancelled.value }
        #expect(!FileManager.default.fileExists(atPath: target.path))
        try FileManager.default.createSymbolicLink(at: target, withDestinationURL: url)
        await #expect(throws: (any Error).self) { _ = try await ChatDocument.local(target) }
        #expect(throws: (any Error).self) { try pending.write(bytes, expiresAt: nil) }
        #expect(try Data(contentsOf: url) == bytes)
    }

    @Test func workerOutputMustMatchRequestedPageAndExactRaster() throws {
        func frame(_ length: Int, _ pixels: Int, width: Int = 2) throws -> Data {
            let meta = try JSONSerialization.data(withJSONObject: [
                "result": ["page": 2, "pages": 4, "width": width, "height": 2], "size": length
            ])
            var count = UInt32(meta.count).bigEndian
            return withUnsafeBytes(of: &count) { Data($0) } + meta + Data(repeating: 255, count: pixels)
        }
        let valid = try ChatDocumentWorker.decode(frame(16, 16), format: .pdf, page: 2)
        #expect(valid.pixels.count == 16)
        for bad in try [frame(16, 15), frame(12, 12), frame(16, 16, width: 1601)] {
            #expect(throws: (any Error).self) { _ = try ChatDocumentWorker.decode(bad, format: .pdf, page: 2) }
        }
        #expect(throws: (any Error).self) {
            _ = try ChatDocumentWorker.decode(frame(16, 16), format: .pdf, page: 1)
        }
        #expect(throws: (any Error).self) {
            _ = try ChatDocumentWorker.decode(frame(16, 16), format: .docx, page: 2)
        }
    }

    @Test @MainActor func sheetsRespectAddressesAndPendingCells() {
        let rows = ChatDocumentPreview.sheetRows([
            .object(["address": .string("B1"), "status": .string("pending"), "value": .string("stale")]),
            .object(["address": .string("H20"), "value": .string("123")])
        ])
        #expect(rows[1][2] == "…")
        #expect(rows[1][1] == "")
        #expect(rows[20][8] == "123")
        #expect(ChatArtifactSaveButton.suffix(for: .canvas) == nil)
        #expect(ChatArtifactSaveButton.suffix(for: .chart) == nil)
        #expect(ChatArtifactSaveButton.suffix(for: .jpeg) == "jpg")
    }
}
