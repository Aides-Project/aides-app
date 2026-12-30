import AidesCore
import Foundation
import Testing
@testable import AidesServer

private actor WDITape {
    private var requests: [[String]] = []
    let pages: [String]
    let status: Int

    init(_ pages: [String], status: Int = 200) {
        self.pages = pages
        self.status = status
    }

    func request(_ path: [String], _ query: [URLQueryItem]) throws -> ServiceResponse {
        guard requests.count < pages.count else { throw ComponentAdapterError.unknown }
        let text = pages[requests.count]
        requests.append(path + query.map { $0.name + "=" + ($0.value ?? "") })
        return ServiceResponse(status: status, headers: [:], body: Data(text.utf8))
    }

    func snapshot() -> [[String]] { requests }

    nonisolated var service: WorldBankAPI {
        WorldBankAPI { path, query in try await self.request(path, query) }
    }
}

struct EcoN16WorldBankTests {
    let country = #"[{"page":1,"pages":1,"total":1,"per_page":"350"},[{"id":"AUS","iso2Code":"AU","name":"澳大利亚","region":{"id":"EAS"}}]]"#
    let metadata = #"[{"page":1,"pages":1,"total":1,"per_page":"50"},[{"id":"NY.GDP.PCAP.KD","source":{"id":"2","value":"World Development Indicators"},"name":"GDP per capita (constant 2015 US$)","sourceNote":"Gross domestic product per capita, constant prices in United States dollars, 2015.","sourceOrganization":"OECD, World Bank","unit":""}]]"#
    let page1 = #"[{"page":1,"pages":2,"total":2,"per_page":1,"sourceid":"2","lastupdated":"2026-12-16"},[{"countryiso3code":"AUS","country":{"id":"AU"},"indicator":{"id":"NY.GDP.PCAP.KD","value":"GDP per capita (constant 2015 US$)"},"date":"2024","value":61467.8236561172,"unit":"","obs_status":""}]]"#
    let page2 = #"[{"page":2,"pages":2,"total":2,"per_page":1,"sourceid":"2","lastupdated":"2026-12-16"},[{"countryiso3code":"AUS","country":{"id":"AU"},"indicator":{"id":"NY.GDP.PCAP.KD","value":"GDP per capita (constant 2015 US$)"},"date":"2023","value":61919.3010738715,"unit":"","obs_status":""}]]"#
    let input: CJ = .object([
        "source": .string("2"), "economies": .array([.string("AUS")]),
        "indicators": .array([.string("NY.GDP.PCAP.KD")]), "start": .int(2023), "end": .int(2024)
    ])

    @Test func verifiedGETsAndSourcePeriod() async throws {
        let tape = WDITape([country, metadata, page1, page2])
        let result = try await tape.service.execute("compare", input)
        let rows = try #require(result["items"]?.arrayValue)
        #expect(rows.count == 2)
        #expect(rows[0]["year"] == .int(2023))
        #expect(rows[0]["value"] == .number(61919.3010738715))
        #expect(rows[1]["unit"] == .string("2015 USD/person"))
        #expect(rows[1]["value"] == .number(61467.8236561172))
        #expect(result["updated"] == .string("2026-12-16"))
        let calls = await tape.snapshot()
        #expect(calls == [
            ["country", "format=json", "per_page=350", "page=1"],
            ["indicator", "NY.GDP.PCAP.KD", "format=json", "per_page=50", "page=1", "source=2"],
            ["country", "AUS", "indicator", "NY.GDP.PCAP.KD", "format=json", "per_page=50", "page=1", "source=2", "date=2023:2024"],
            ["country", "AUS", "indicator", "NY.GDP.PCAP.KD", "format=json", "per_page=50", "page=2", "source=2", "date=2023:2024"]
        ])
    }

    @Test func growthUsesTheCatalogUnitWithoutInferringABaseYear() async throws {
        let indicator = "NY.GDP.MKTP.KD.ZG"
        let descriptor = #"[{"page":1,"pages":1,"total":1,"per_page":"50"},[{"id":"NY.GDP.MKTP.KD.ZG","source":{"id":"2","value":"World Development Indicators"},"name":"GDP growth (annual %)","unit":""}]]"#
        let observation = #"[{"page":1,"pages":1,"total":1,"per_page":50,"sourceid":"2","lastupdated":"2026-12-16"},[{"countryiso3code":"AUS","country":{"id":"AU"},"indicator":{"id":"NY.GDP.MKTP.KD.ZG","value":"GDP growth (annual %)"},"date":"2024","value":2.5,"unit":"","obs_status":""}]]"#
        var selection = try #require(input.objectValue)
        selection["indicators"] = .array([.string(indicator)])
        selection["start"] = .int(2024)
        let withProse = descriptor.replacingOccurrences(
            of: #""unit":"""#, with: #""unit":"","sourceNote":"附记 2015","sourceOrganization":"样例机构""#)
        for metadata in [descriptor, withProse] {
            let tape = WDITape([country, metadata, observation])
            let result = try await tape.service.execute("compare", .object(selection))
            let row = try #require(result["items"]?.arrayValue?.first)
            #expect(row["indicator"] == .string(indicator))
            #expect(row["value"] == .number(2.5))
            #expect(row["unit"] == .string("%"))
            #expect(result["updated"] == .string("2026-12-16"))
            let definitions = try #require(result["definitions"]?.stringValue)
            #expect(definitions.contains(indicator))
            #expect(definitions.contains("GDP growth (annual %)"))
            #expect(definitions.contains("API v2"))
            #expect(!definitions.contains("2015"))
            #expect(!definitions.contains("样例机构"))
        }
    }

    @Test func mismatchedStructuredMetadataStopsBeforeReadingValues() async throws {
        for (original, changed) in [
            (#""id":"2""#, #""id":"3""#),
            ("World Development Indicators", "Unreviewed dataset"),
            ("NY.GDP.PCAP.KD", "NY.GDP.PCAP.CD"),
            ("constant 2015 US$", "constant 2020 US$"),
            (#""unit":"""#, #""unit":"USD""#),
            (#""unit":"""#, #""unit":null"#)
        ] {
            let tape = WDITape([country, metadata.replacingOccurrences(of: original, with: changed), page1, page2])
            await #expect(throws: ComponentAdapterError.conflict) {
                try await tape.service.execute("compare", input)
            }
            let requests = await tape.snapshot()
            #expect(requests.count == 2)
        }
    }

    @Test func everyObservationPageMustMatchTheDatasetAndCatalog() async throws {
        for (original, changed, failure): (String, String, ComponentAdapterError) in [
            (#""sourceid":"2""#, #""sourceid":"3""#, .conflict),
            ("2026-12-16", "2026-12-17", .conflict),
            ("2026-12-16", "", .conflict),
            ("NY.GDP.PCAP.KD", "NY.GDP.PCAP.CD", .failed),
            ("constant 2015 US$", "constant 2020 US$", .failed),
            (#""unit":"""#, #""unit":"USD""#, .failed)
        ] {
            let changedPage = page2.replacingOccurrences(of: original, with: changed)
            let tape = WDITape([country, metadata, page1, changedPage])
            await #expect(throws: failure) {
                try await tape.service.execute("compare", input)
            }
            let requests = await tape.snapshot()
            #expect(requests.count == 4)
        }
    }

    @Test func searchIsLocalAndNoWidgetRequestUntilConfigured() async throws {
        let tape = WDITape([country])
        let rows = try await tape.service.execute("economies", .object(["term": .string("澳大利亚")]))
        #expect(rows["items"]?.arrayValue?.first?["id"] == .string("AUS"))
        let catalog = try await tape.service.execute("catalog", .object(["term": .string("购买力平价")]))
        #expect(catalog["items"]?.arrayValue?.first?["id"] == .string("NY.GDP.PCAP.PP.KD"))
        let result = try await tape.service.execute("favorite", .object(["economy": .string(""), "indicator": .string("")]))
        #expect(result == .object(["items": .array([])]))
        let calls = await tape.snapshot()
        #expect(calls == [["country", "format=json", "per_page=350", "page=1"]])
        #expect(EcoN16.routes.filter { $0.callers.contains("widget") }.map(\.operation) == ["favorite"])
        #expect(EcoN16.routes.allSatisfy { !$0.requiresResource && $0.action == "read" && $0.methods.isEmpty })
    }

    @Test func refusesUnreviewedSelectionsAndMixedRevisions() async throws {
        let tape = WDITape([])
        for (key, value): (String, CJ) in [
            ("economies", .array([.string("AU/")])), ("source", .string("12")),
            ("economies", .array([.string("AUS"), .string("AUS")])), ("start", .int(2025)),
            ("indicators", .array([.string("unknown")])),
            ("economies", .array([.string("AUS;CHN")]))
        ] {
            var updated = try #require(input.objectValue)
            updated[key] = value
            await #expect(throws: ComponentAdapterError.self) {
                try await tape.service.execute("compare", .object(updated))
            }
        }
        let calls = await tape.snapshot()
        #expect(calls.isEmpty)
        for responses in [
            [country.replacingOccurrences(of: "EAS", with: "NA")],
            [country, metadata.replacingOccurrences(of: "2015", with: "2020")],
            [country, metadata.replacingOccurrences(of: "NY.GDP.PCAP.KD", with: "NY.GDP.PCAP.CD")],
            [country, metadata, page1, page2.replacingOccurrences(of: "12-16", with: "12-15")],
            [country, metadata, page1, page2.replacingOccurrences(of: "AUS", with: "WLD")],
            [country, metadata, page1, page2.replacingOccurrences(of: "2023", with: "2024")],
            [country, metadata, page1, page1],
            [country, metadata, page1, #"[{"page":2,"pages":2,"per_page":1,"total":2},[]]"#],
            [#"[{"message":[{"id":"120"}]}]"#], [country.replacingOccurrences(of: #""page":1"#, with: #""page":2,"page":1"#)]
        ] {
            await #expect(throws: ComponentAdapterError.self) {
                try await WDITape(responses).service.execute("compare", input)
            }
        }
    }

    @Test func explicitNullAndEmptySnapshotAreNotZero() async throws {
        for data in [
            [page1.replacingOccurrences(of: "61467.8236561172", with: "null"), page2],
            [#"[{"page":1,"pages":0,"total":0,"per_page":50,"sourceid":"2","lastupdated":"2026-12-16"},null]"#]
        ] {
            let result = try await WDITape([country, metadata] + data).service.execute("compare", input)
            let rows = try #require(result["items"]?.arrayValue)
            #expect(rows.count == 2)
            #expect(rows.last?["value"] == nil)
            #expect(rows.last?["yoy"] == nil)
        }
    }

    @Test func chatTrendOnlyPlotsTheOriginalValueAndItsYear() async throws {
        let trend = try await WDITape([country, metadata, page1, page2]).service.execute("trend", input)
        let rows = try #require(trend["items"]?.arrayValue)
        #expect(rows.first?["period"] == .string("2023 · AUS"))
        #expect(rows.last?["value"] == .number(61467.8236561172))
        #expect(rows.first?["unit"] == .string("2015 USD/person"))
        #expect(rows.first?["year"] == nil)
        #expect(trend["url"] == .string("https://data.worldbank.org/indicator/NY.GDP.PCAP.KD?locations=AU"))
        let tape = WDITape([])
        var mixed = try #require(input.objectValue)
        mixed["indicators"] = .array([.string("NY.GDP.PCAP.KD"), .string("NY.GDP.MKTP.CD")])
        await #expect(throws: ComponentAdapterError.invalid) {
            try await tape.service.execute("trend", .object(mixed))
        }
    }

    @Test func stopsAtFirstError() async throws {
        for (status, failure): (Int, ComponentAdapterError) in [
            (401, .denied), (403, .denied), (429, .limit), (503, .limit), (500, .unavailable)
        ] {
            let tape = WDITape([country], status: status)
            await #expect(throws: failure) { try await tape.service.execute("compare", input) }
            let requests = await tape.snapshot()
            #expect(requests.count == 1)
        }
    }
}
