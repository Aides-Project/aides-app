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
        #expect(batch.failures[0] == "Documents\n" + L10n.text("Permission denied."))
        let message = try #require(PageReadBatch.connectionMessage(for: URLError(.cannotConnectToHost)))
        #expect(batch.failures[1].contains("Records") && batch.failures[1].contains("Updates"))
        #expect(batch.failures[1].hasSuffix(message))
        #expect(!batch.failures[1].contains("NSURLErrorDomain"))
        #expect(PageReadBatch.connectionMessage(for: URLError(.serverCertificateUntrusted)) == nil)
        #expect(PageReadBatch.connectionMessage(for: ServerError.response(status: 429, message: "Rate limited")) == nil)
    }

    @Test func localizedUnnamedSourcesKeepInternalIDsOutOfFailures() async throws {
        let first = ComponentJSON.object(["id": .string("rows"), "operation": .string("read")])
        let second = first.updating("id", .string("feed"))
        let page = ComponentJSON.object([
            "presentationVersion": .number(4), "title": .string("@l10n:page.title"),
            "layout": .array([.object(["type": .string("text"), "text": .string("@l10n:page.title")])])
        ])
        let tables: [String: ComponentJSON] = [
            "en": .object(["page.title": .string("Reports")]),
            "zh-Hans": .object(["page.title": .string("报告")])
        ]
        for sources in [[first], [first, second]] {
            let localized = try ComponentPage(page.updating("dataSources", .array(sources)),
                                              tables: tables, preferences: ["zh-Hans"])
            let batch = try await PageReadBatch.load(localized, fields: .null, invoke: { source in
                if source == first { return .object(["status": .string("denied")]) }
                throw URLError(.notConnectedToInternet)
            }, accept: { _ in true }, purge: { _ in })
            try #require(batch.failures.count == sources.count)
            let name = sources.count == 1 ? "报告" : L10n.text("Source") + " 1"
            #expect(batch.failures[0] == name + "\n" + L10n.text("Permission denied."))
            if sources.count == 2 {
                #expect(batch.failures[1].hasPrefix(L10n.text("Source") + " 2\n"))
            }
        }
    }

    @Test func onlyCompletedReadsCanShowEmptyResultsOrEnableContinuation() async throws {
        let page = try ComponentPage(.object([
            "title": .string("Demo"),
            "layout": .array([.object(["type": .string("text"), "text": .string("Reports")])]),
            "dataSources": .array([
                .object(["id": .string("search"), "operation": .string("find"),
                         "input": .object(["query": .string("$state.query")])]),
                .object(["id": .string("summary"), "operation": .string("read"),
                         "input": .object(["filter": .array([.string("$state.category")])])])
            ])
        ]))
        let fields = ComponentJSON.object(["query": .string("test"), "category": .string("work")])
        let good = try await PageReadBatch.load(page, fields: fields, invoke: { _ in
            .object(["status": .string("empty")])
        }, accept: { _ in true }, purge: { _ in })
        #expect(good.completed == ["search", "summary"])
        #expect(page.primaryListEmpty(data: good.data, fields: fields))
        let next = fields.updating("query", .string("new"))
        let current = PageReadBatch.current(good.completed, page: page, from: fields, to: next)
        #expect(current == ["summary"])
        let changed = next.updating("category", .string("home"))
        #expect(PageReadBatch.current(current, page: page, from: next, to: changed).isEmpty)
        #expect(PageReadBatch.current(current, page: page, from: next, to: fields) == ["summary"])
        let blank = fields.updating("query", .string(""))
        let skipped = try await PageReadBatch.load(page, fields: blank, invoke: { source in
            #expect(source.fieldID == "summary")
            throw URLError(.timedOut)
        }, accept: { _ in true }, purge: { _ in })
        #expect(skipped.completed.isEmpty)
        #expect(skipped.failures.first?.hasSuffix(ExternalServiceState.timedOut.message) == true)
        #expect(!page.primaryListEmpty(data: skipped.data, fields: blank))
        let partial = try await PageReadBatch.load(page, fields: fields, invoke: { _ in
            .object(["data": .object(["status": .string("restricted"), "items": .array([])])])
        }, accept: { _ in true }, purge: { _ in })
        #expect(partial.completed.isEmpty)
    }
}
