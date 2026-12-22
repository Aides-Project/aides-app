#if DEBUG
import AidesCore
import Foundation
import PDFKit
import Testing
@testable import AidesServer

private final class PDFTestBundle {}
private let pdfBin = Bundle(for: PDFTestBundle.self).bundleURL.deletingLastPathComponent()

/// An independent encoder using a standard, unembedded font. PDFKit-generated
/// fixtures alone mask missing system-font access in the worker sandbox.
private func fixture(_ title: String = "Alpha", catalog: String = "", imageWidth: Int = 2) -> Data {
    func stream(_ value: String, _ properties: String = "") -> String {
        "<< \(properties) /Length \(value.utf8.count) >>\nstream\n\(value)\nendstream"
    }
    let objects = [
        "<< /Type /Catalog /Pages 2 0 R \(catalog) >>",
        "<< /Type /Pages /Count 2 /Kids [3 0 R 4 0 R] /MediaBox [0 0 300 180] >>",
        "<< /Type /Page /Parent 2 0 R /Contents 5 0 R /Resources << /Font << /F1 6 0 R >> >> >>",
        "<< /Type /Page /Parent 2 0 R /Contents 7 0 R /Resources << /XObject << /Im1 8 0 R >> >> >>",
        stream("BT /F1 16 Tf 20 100 Td (\(title)) Tj ET"),
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
        stream("q 240 0 0 150 20 10 cm /Im1 Do Q"),
        stream("00FFE021>", "/Type /XObject /Subtype /Image /Width \(imageWidth) /Height 2 /BitsPerComponent 8 /ColorSpace /DeviceGray /Filter /ASCIIHexDecode")
    ]
    var file = "%PDF-1.5\n"
    var offsets = ["0000000000 65535 f \n"]
    for (index, object) in objects.enumerated() {
        offsets.append(String(format: "%010d 00000 n \n", file.utf8.count))
        file += "\(index + 1) 0 obj\n\(object)\nendobj\n"
    }
    let offset = file.utf8.count
    file += "xref\n0 \(offsets.count)\n" + offsets.joined()
    file += "trailer\n<< /Size \(offsets.count) /Root 1 0 R >>\nstartxref\n\(offset)\n%%EOF\n"
    return Data(file.utf8)
}

private func pdfJob(_ files: [Data], _ params: CJ, export: Bool = false) async throws -> FormatInvocation.Output {
    var input = ["handle": CJ.string(String(repeating: "a", count: 64)), "params": params]
    if files.count > 1 {
        input["attachments"] = .array(files.indices.dropFirst().map { .string(String(repeating: String($0), count: 64)) })
    }
    if export { input["name"] = .string("copy.pdf") }
    let invocation = try FormatInvocation(profile: "pdf", action: export ? "transform" : "inspect", input: .object(input))
    return try await invocation.run(files, directory: pdfBin, check: {})
}

struct PDFFormatTests {
    @Test func searchesSelectedPagesInSandboxAndDistinguishesImagePages() async throws {
        let data = fixture()
        let inspected = try await pdfJob([data], .object([:]))
        #expect(inspected.bytes.isEmpty)
        #expect(inspected.result["pageCount"] == .int(2))
        #expect(inspected.result["canCopy"] == .bool(true))
        #expect(inspected.result["canAssemble"] == .bool(true))
        #expect(inspected.result["signed"] == .bool(false))
        let pages = try #require(inspected.result["pages"]?.arrayValue)
        #expect(pages.first?["text"] == .string("Alpha"))
        #expect(pages.last?["hasText"] == .bool(false))
        let subset = try await pdfJob([data], .object(["pages": .array([.int(2)]), "query": .string("Alpha")]))
        #expect(subset.result["pages"] == .array([]))
        let matches = try await pdfJob([data], .object(["query": .string("alPH")]))
        #expect(matches.result["pages"]?.arrayValue?.count == 1)
        #expect(matches.result["pages"]?.arrayValue?.first?["page"] == .int(1))
    }

    @Test func refusesInvalidSelectionDamagedOrOversizedFiles() async throws {
        let file = fixture()
        for params: CJ in [.object(["pages": .array([.int(0)])]), .object(["pages": .array([.int(3)])]),
                           .object(["pages": .array([.int(1),.int(1)])]), .object(["query": .bool(true)]),
                           .object(["pages": .array([.number(1.1)])]), .object(["path": .string("sample.pdf")])] {
            await #expect(throws: ComponentAdapterError.invalid) { try await pdfJob([file], params) }
        }
        await #expect(throws: ComponentAdapterError.invalid) { try await pdfJob([file.dropLast(10)], .object([:])) }
        await #expect(throws: ComponentAdapterError.limit) { try await pdfJob([fixture(imageWidth: 12001)], .object([:])) }
        await #expect(throws: ComponentAdapterError.limit) {
            try await pdfJob([file], .object(["pages": .array(Array(repeating: .int(1), count: 101))]))
        }
    }

    @Test func blocksActionsAndReportsSignatureFlagsReadOnly() async throws {
        let action = fixture(catalog: "/OpenAction << /S /JavaScript /JS (noop) >>")
        await #expect(throws: ComponentAdapterError.denied) { try await pdfJob([action], .object([:])) }
        let marked = fixture(catalog: "/AcroForm << /Fields [<< /FT /S#69g >>] >>")
        let result = try await pdfJob([marked], .object([:])).result
        #expect(result["signed"] == .bool(true))
        #expect(result["canAssemble"] == .bool(false))
    }
}
#endif
