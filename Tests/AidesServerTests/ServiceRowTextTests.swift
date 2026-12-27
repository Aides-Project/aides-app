import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct ServiceRowTextTests {
    @Test func preservesFileNameAndOpaqueVersion() {
        let name = "Report · 预算.pdf"
        let item = OneDrive.Item(id: "selected", parent: "folder", ancestors: [], name: name,
                                 size: 0, etag: "opaque", contentTag: nil, tenantHost: nil,
                                 modified: Date(timeIntervalSince1970: 0), directory: false, version: "v1")
        let row = item.row("folder")
        #expect(row["title"] == .string(name))
        #expect(row["path"] == .string("folder/selected"))
        #expect(row["version"] == .string("v1"))
        #expect(row["size"] == .int(0))
        #expect(row["detail"] == .string("1970-01-01T00:00:00Z\n0 B"))
        #expect(row["modified"] == .string("1970-01-01T00:00:00Z"))
    }

    @Test func unavailableSizeIsNotZero() throws {
        let date = "2026-01-01T00:00:00Z"
        let file = try GoogleDriveItem(.object([
            "id":.string("valid"), "name":.string("设计 · Design"), "mimeType":.string("text/plain"),
            "modifiedTime":.string(date), "version":.string("1"), "size":.string("45"),
            "trashed":.bool(false), "isAppAuthorized":.bool(true)
        ]), scope:"isolated")
        let row = file.row(folder:"")
        #expect(row["title"] == .string("设计 · Design"))
        #expect(row["detail"] == .string(date))
        #expect(row["size"] == nil)
        #expect(row["downloadable"] == .bool(false))
    }
}

extension ServiceRowTextTests {
    @Test func separatesFactsWithoutSplittingProviderData() {
        let name = "East · 西"
        #expect(ServiceRowText.details([name, "", "v2"]) == "East · 西\nv2")
        #expect(ServiceRowText.details([]).isEmpty)
        #expect(ServiceRowText.qualified(name, by: "production") == "East · 西 (production)")
    }

    @Test func invoiceSummaryKeepsEachExactBalanceWithItsInvoice() async throws {
        let api = XeroSample.api(try XeroSample.scope("payables")) { _ in
            let bill = XeroSample.bill(1, due: "1234567890123456.01")
                .replacingOccurrences(of: "B-1", with: "A · B")
            return XeroSample.bills([XeroSample.bill(2), bill])
        }
        let result = try await api.run(api.invoices)
        let group = try #require(result["items"]?.list.first)
        #expect(group["largest"] == .string("A · B (2024-02-29)\nEUR 1234567890123456.01\n\nB-1 (2024-02-29)\nEUR 79.99"))
        #expect(group["top"]?.list.first?["number"] == .string("A · B"))
    }
}

extension ServiceRowTextTests {
    @Test func distinguishesChoicesWithoutParsingTitles() throws {
        let fixture = EcoN08AirtableTests()
        let name = "A · B"
        let grid = try fixture.grid("multipleRecordLinks", name: name, options: .object([
            "linkedTableId": .string(fixture.table)
        ]))
        let catalog = try grid.catalog()
        #expect(catalog[0]["choice"] == .string("\(name) (\(fixture.key))"))
        #expect(catalog[0]["id"] == .string(fixture.key))
        #expect(catalog[1]["choice"] == .string(fixture.hidden))
        #expect(catalog[1]["editable"] == .bool(false))

        let first = "rec00000000000001", second = "rec00000000000002"
        let row = fixture.row(3, .array([.string(first), .string(second)]))
        let unresolved = try grid.cells(row, linked: [first: name])
        #expect(unresolved[0]["state"] == .string("restricted"))
        #expect(unresolved[0]["value"] == .string(""))
        let resolved = try grid.cells(row, linked: [first: name, second: name])
        #expect(resolved[0]["value"] == .string("\(name) (\(first))\n\(name) (\(second))"))
        #expect(ServiceRowText.qualified("", by: first) == first)
    }
}
