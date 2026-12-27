import AidesCore
import XCTest
@testable import AidesDesktop

@MainActor
final class WeatherOpenMeteoAttributionTests: XCTestCase {
    private typealias JSON = ComponentJSON
    private typealias Credit = OpenMeteoAttribution

    private let area = UUID()
    private let workspace = UUID()
    private let installation = UUID().uuidString
    private let stat = JSON.object(["type": .string("stat"), "source": .string("forecast"), "fields": .array([.string("temp")])])
    private let source = JSON.object(["id": .string("forecast"), "operation": .string("forecast"), "input": .object([:])])
    private let reading = JSON.object(["temp": .number(0), "unit": .string("°C"), "status": .number(200), "cacheState": .string("live")])
    private let endpoint = "https://api.open-meteo.com/v1/forecast"

    private var content: JSON {
        .object(["title": .string("Forecast"), "dataSources": .array([source]), "layout": .array([stat])])
    }

    private var connector: JSON {
        .object(["id": .string("source"), "kind": .string("connector"), "entry": .string("forecast"),
                 "installation": .string(installation), "area": .string(area.uuidString), "enabled": .bool(true),
                 "version": .number(3), "operations": .array([.string("forecast")])])
    }

    private func binding(_ kind: String) -> JSON {
        .object(["id": .string(kind), "kind": .string(kind), "entry": .string(kind == "view" ? "weather" : "current"),
                 "installation": .string(installation), "area": .string(area.uuidString), "enabled": .bool(true),
                 "version": .number(1), "connector": .string("source"), "connectorVersion": .number(3)])
    }

    private func definition(_ address: String) -> JSON {
        let execution = JSON.object(["adapter": .string("http"), "method": .string("GET"), "url": .string(address),
                                     "map": .object(["temp": .string("current.temperature_2m")])])
        return .object(["operations": .array([.object([
            "id": .string("forecast"), "availability": .array([.string("view"), .string("widget")]),
            "effects": .array([.string("read"), .string("outbound")]), "execution": execution
        ])])])
    }

    private var package: JSON {
        func entry(_ id: String) -> JSON {
            .object(["id": .string(id), "requires": .array([.string("connector:forecast")])])
        }
        return .object([
            "id": .string(installation), "source": .string("github"), "official": .bool(true),
            "ownerID": .number(368857922), "repositoryID": .number(111), "generation": .string(UUID().uuidString),
            "manifest": .object(["id": .string("weather"), "views": .array([entry("weather")]), "widgets": .array([entry("current")])]),
            "memberAreas": .array([.string(area.uuidString)]), "connectors": .object(["forecast": definition(endpoint)])
        ])
    }

    private func client(item: JSON? = nil, grant: JSON? = nil, widget: JSON? = nil) async -> ComponentClient {
        let snapshot = JSON.object(["workspaceID": .string(workspace.uuidString), "revision": .number(1),
            "memberships": .bool(true), "areaEnabled": .bool(true), "installations": .array([item ?? package]),
            "bindings": .array([grant ?? connector, binding("view"), widget ?? binding("widget")])])
        let client = ComponentClient(area: area) { request in
            XCTAssertEqual(request["action"], .string("catalog"))
            return snapshot
        }
        await client.refresh()
        return client
    }

    func testBothSurfacesUseOnlyFixedLinksForLiveCachedAndStaleData() async throws {
        let client = await client()
        // Exercise the active application language and both explicit display
        // languages, even on machines that only ever run tests in one locale.
        let current = DesktopLocalization.shared.language.resolved
        for language in [AppLanguage.system, .english, .simplifiedChinese] {
            let preferences = language == .system ? nil : [language.rawValue]
            let page = try ComponentPage(content, preferences: preferences)
            let resolved = language == .system ? current : language
            let expected = resolved == .simplifiedChinese ? "数据整理自 Open-Meteo" : "Adapted from Open-Meteo"
            for kind in ["view", "widget"] {
                for state in ["live", "cached", "stale"] {
                    let data = reading.updating("cacheState", .string(state)).updating("url", .string("https://example.invalid/"))
                    let credit = try XCTUnwrap(Credit(client: client, binding: binding(kind), page: page, data: ["forecast": data]))
                    XCTAssertEqual(credit.sourceLabel, expected, "\(language.rawValue) \(kind) \(state)")
                    XCTAssertEqual(Credit.source.absoluteString, "https://open-meteo.com/")
                    XCTAssertEqual(Credit.license.absoluteString, "https://creativecommons.org/licenses/by/4.0/")
                }
            }
        }
        client.invalidate()
        let page = try ComponentPage(content)
        XCTAssertNil(Credit(client: client, binding: binding("view"), page: page, data: ["forecast": reading]))
    }

    func testWrongOriginOrGrantCannotAcquireHostLinks() async throws {
        let page = try ComponentPage(content)
        let original = package
        let items = [
            original.updating("official", .bool(false)), original.updating("source", .string("local")),
            original.updating("ownerID", .number(1)), original.updating("invalid", .bool(true)),
            original.updating("generation", .string("invalid")),
            original.updating("memberAreas", .array([])), original.updating("manifest", original["manifest"]?.updating("id", .string("other"))),
            original.updating("connectors", .object(["forecast": definition("https://api.open-meteo.com.example.invalid/v1/forecast")])),
            original.updating("connectors", .object(["forecast": definition(endpoint + "?redirect=1")]))
        ]
        let grants = [
            connector.updating("apple", .object(["profile": .string("apple.weather")])), connector.updating("entry", .string("apple")),
            connector.updating("enabled", .bool(false)), connector.updating("installation", .string(UUID().uuidString)),
            connector.updating("area", .string(UUID().uuidString)), connector.updating("version", .number(4)),
            connector.updating("operations", .array([]))
        ]
        for item in items {
            let client = await client(item: item)
            XCTAssertNil(Credit(client: client, binding: binding("view"), page: page, data: ["forecast": reading]))
        }
        for grant in grants {
            let client = await client(grant: grant)
            XCTAssertNil(Credit(client: client, binding: binding("view"), page: page, data: ["forecast": reading]))
        }
        let hidden = binding("widget").updating("widgetLayout", .object(["hidden": .bool(true)]))
        let client = await client(widget: hidden)
        XCTAssertNil(Credit(client: client, binding: hidden, page: page, data: ["forecast": reading]))
    }

    func testNoCreditForMissingOrMixedReadingsAndUnrelatedLayouts() async throws {
        let client = await client()
        let page = try ComponentPage(content)
        let invalid: [[String: JSON]] = [
            [:], ["forecast": .null], ["forecast": reading, "other": reading],
            ["forecast": reading.updating("provider", .string("apple.weather"))],
            ["forecast": reading.updating("temp", nil)], ["forecast": reading.updating("status", .number(429))],
            ["forecast": reading.updating("cacheState", .string("denied"))]
        ]
        for data in invalid {
            XCTAssertNil(Credit(client: client, binding: binding("view"), page: page, data: data))
        }
        let other = source.updating("id", .string("other"))
        for invalidPage in [
            content.updating("dataSources", .array([source, other])),
            content.updating("dataSources", .array([source.updating("operation", .string("other"))])),
            content.updating("layout", .array([.object(["type": .string("text"), "text": .string("Open-Meteo")])]))
        ] {
            let page = try ComponentPage(invalidPage)
            XCTAssertNil(Credit(client: client, binding: binding("widget"), page: page, data: ["forecast": reading]))
        }
    }

    func testCandidatePackageKeepsOneBilingualHostCreditAndAllOtherControls() async throws {
        guard let root = ProcessInfo.processInfo.environment["AIDES_WEATHER_TEST_PACKAGE"] else {
            throw XCTSkip("Set AIDES_WEATHER_TEST_PACKAGE to the candidate Weather package.")
        }
        func file(_ path: String) throws -> JSON {
            try JSONDecoder().decode(JSON.self, from: Data(contentsOf: URL(filePath: root).appending(path: path)))
        }
        let unpacked = try UnpackedComponentFixture(at: URL(filePath: root).appending(path: "component"))
        let item = try package.updating("manifest", unpacked.manifest)
            .updating("connectors", .object(["forecast": unpacked.connector("forecast")]))
        let client = await client(item: item)
        let sample = try XCTUnwrap(file("test/fixtures/preview.json").objectValue)
        let tables = try ["en": file("component/locales/en.json"), "zh-Hans": file("component/locales/zh-Hans.json")]
        for kind in ["view", "widget"] {
            let selected = binding(kind)
            let entry = selected.text("entry")
            let layout = try kind == "widget" ? unpacked.liveWidget(entry) : file("component/views/\(entry).json")
            for language in ["en", "zh-Hans", "fr"] {
                let page = try ComponentPage(layout, tables: tables, preferences: [language])
                let credit = try XCTUnwrap(Credit(client: client, binding: selected, page: page, data: sample))
                XCTAssertEqual(credit.sourceLabel, language == "zh-Hans" ? "数据整理自 Open-Meteo" : "Adapted from Open-Meteo")
                XCTAssertEqual(credit.controls.count, page.controls.count - 1)
                XCTAssertEqual(credit.controls, page.controls.filter { $0.text("text") != "@l10n:weather.credit" })
            }
        }
    }
}
