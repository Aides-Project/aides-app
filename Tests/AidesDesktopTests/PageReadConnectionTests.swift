import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct PageReadConnectionTests {
    @Test func connectionFailuresShareOneMessageButDoNotHideDeniedSourcesOrGoodData() async throws {
        let page = try ComponentPage(.object([
            "title": .string("Demo"),
            "layout": .array([.object(["type": .string("text"), "text": .string("Example")])]),
            "dataSources": .array(["Records", "Documents", "Updates", "Summary"].map {
                .object(["id": .string($0), "operation": .string("read")])
            })
        ]))
        var purged = [String]()
        let batch = try await PageReadBatch.load(page, fields: .null, invoke: { source in
            switch source.fieldID {
            case "Records": throw URLError(.notConnectedToInternet)
            case "Documents": return .object(["status": .string("denied")])
            case "Updates": throw URLError(.networkConnectionLost)
            default: return .object(["data": .number(3)])
            }
        }, accept: { _ in true }, purge: { purged.append($0) })
        #expect(purged == ["Documents"])
        #expect(batch.data == ["Summary": .number(3)])
        try #require(batch.failures.count == 2)
        #expect(batch.failures[0] == "Documents · " + L10n.text("Permission denied."))
        let message = try #require(PageReadBatch.connectionMessage(for: URLError(.cannotConnectToHost)))
        #expect(batch.failures[1].contains("Records") && batch.failures[1].contains("Updates"))
        #expect(batch.failures[1].hasSuffix(message))
        #expect(!batch.failures[1].contains("NSURLErrorDomain"))
        #expect(PageReadBatch.connectionMessage(for: URLError(.serverCertificateUntrusted)) == nil)
        #expect(PageReadBatch.connectionMessage(for: ServerError.response(status: 429, message: "Rate limited")) == nil)
    }
}
