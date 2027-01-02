import AidesCore
import AppKit
import Foundation
import Testing
@testable import AidesDesktop

struct WeatherDisplayTests {
    @Test func trustedProjectionAndBothSidesOfDaylightSaving() throws {
        let data = try WeatherFixture.report().value(cached: true)
        let display = try WeatherDisplay(data, now: WeatherFixture.now)
        #expect(display.values == data)
        #expect(display.dark == WeatherFixture.credit.dark)
        #expect(display.light == WeatherFixture.credit.light)
        #expect(display.legal == WeatherFixture.credit.legal)
        #expect(display.alerts.count == 1)
        #expect(display.alerts.first?.source == WeatherFixture.alert.source)
        #expect(display.alerts.first?.summary == WeatherFixture.alert.summary)
        #expect(display.alerts.first?.details == WeatherFixture.alert.details)
        #expect(!display.current(at: display.expiry))
        #expect(!display.current(at: WeatherFixture.now.addingTimeInterval(-1)))
        #expect(display.current(at: display.expiry.addingTimeInterval(-0.1)))
        #expect(throws: WeatherDisplay.Failure.expired) { try WeatherDisplay(data, now: display.expiry) }
        for key in ["expiresAt","temp","fetchedAt","updatedAt","timeZone","unit","hourly","daily","alertAvailability","alerts"] {
            #expect(throws: WeatherDisplay.Failure.self) { try WeatherDisplay(data.updating(key,nil), now: WeatherFixture.now) }
        }
        let extended = data.updating("expiresAt", .string("2026-11-01T01:05:01-04:00"))
        #expect(throws: WeatherDisplay.Failure.self) { try WeatherDisplay(extended, now: WeatherFixture.now) }
    }

    @Test func displayUsesHostDateOrderAndKeepsTheForecastZoneAcrossRepeatedHours() throws {
        let data = try WeatherFixture.report().value(cached: true)
        let display = try WeatherDisplay(data, now: WeatherFixture.now)
        let hours = data.items("hourly")
        for locale in [Locale(identifier: "en_US"), Locale(identifier: "zh-Hans")] {
            let first = display.timestamp(hours[0].text("time"), dayOnly: false, locale: locale)
            let second = display.timestamp(hours[1].text("time"), dayOnly: false, locale: locale)
            #expect(first.contains("-04:00"))
            #expect(second.contains("-05:00"))
            #expect(first.replacingOccurrences(of: "-04:00", with: "-05:00") == second)
            let day = display.timestamp("2026-11-01", dayOnly: true, locale: locale)
            #expect(day == (locale.identifier == "en_US" ? "Nov 1, 2026" : "2026年11月1日"))
        }
        #expect(display.timestamp("", dayOnly: false) == "—")
    }

    @Test func rejectMismatchedLocalOffsetsAndOutOfRangeReadings() throws {
        let data = try WeatherFixture.report().value(cached: false)
        // Same instants as the original report, but not the selected location's time zone.
        let invalid: [String:ComponentJSON] = [
            "fetchedAt":.string("2026-11-01T05:00:00Z"), "expiresAt":.string("2026-11-01T05:05:00Z"),
            "uv":.number(-1), "wind":.number(-1), "visibility":.number(-1), "rainRate":.number(-1),
            "direction":.number(361), "humidity":.number(101)
        ]
        for (key, value) in invalid {
            #expect(throws: WeatherDisplay.Failure.invalid) {
                try WeatherDisplay(data.updating(key, value), now: WeatherFixture.now)
            }
        }
        let day = try #require(data.items("daily").first)
        let invalidDate = data.updating("daily", .array([day.updating("day", .string("2026-02-29"))]))
        #expect(throws: WeatherDisplay.Failure.invalid) { try WeatherDisplay(invalidDate, now: WeatherFixture.now) }
        for group in ["hourly", "daily"] {
            let row = try #require(data.items(group).first)
            for key in ["uv", "wind", "chance", "direction"] {
                let bad = data.updating(group,.array([row.updating(key,.number(-1))]))
                #expect(throws: WeatherDisplay.Failure.invalid) { try WeatherDisplay(bad, now: WeatherFixture.now) }
            }
        }
    }

    @Test func rejectEntireReportOnBrokenAttributionOrAlert() throws {
        let data = try WeatherFixture.report().value(cached: false)
        let credit = try #require(data["attribution"])
        for key in ["combinedMarkDarkURL","combinedMarkLightURL","legalPageURL","serviceName"] {
            for value in ["", "  "] {
                let bad = data.updating("attribution",credit.updating(key, .string(value)))
                #expect(throws: WeatherDisplay.Failure.self) { try WeatherDisplay(bad, now: WeatherFixture.now) }
            }
        }
        let alert = try #require(data.items("alerts").first)
        for (key, value) in [("source","  "),("summary",""),("detailsURL","https://mzstatic.com/a"),
                             ("detailsURL","https://user@apple.com/"),("detailsURL","https://apple.com.example.org/")] {
            let bad = data.updating("alerts", .array([alert,alert.updating(key, .string(value))]))
            #expect(throws: WeatherDisplay.Failure.self) { try WeatherDisplay(bad, now: WeatherFixture.now) }
        }
        let unavailable = try WeatherFixture.report(alerts: [], availability: .unsupported)
        let empty = try WeatherDisplay(unavailable.value(cached: false), now: WeatherFixture.now)
        #expect(empty.alerts.isEmpty)
    }
}

@MainActor
struct WeatherSessionTests {
    @MainActor private final class Catalog {
        let area = UUID()
        let target = UUID()
        let workspace = UUID()
        var page = ComponentJSON.object([
            "title":.string("Forecast"), "layout":.array([.object(["type":.string("text"), "text":.string("Location")])]),
            "dataSources":.array([.object(["id":.string("forecast"),"operation":.string("forecast"),"input":.object([:])])])
        ])
        var operation = try! JSONDecoder().decode(ComponentJSON.self, from: Data("""
        {"id":"forecast","availability":["view","widget"],"resources":["apple"],"effects":["read","outbound"],
         "input":{"type":"object","properties":{},"additionalProperties":false},"output":{"type":"object"},
         "execution":{"adapter":"host","capability":"apple","version":1,"profile":{"id":"apple.weather"},"action":"read"}}
        """.utf8))
        var locales = ComponentJSON.object([:])
        var official = true
        var version = 3
        var requests = [[String: ComponentJSON]]()
        var output: ComponentJSON?
        var apple = true

        func value() -> ComponentJSON {
            let device: ComponentJSON = .object([
                "profile":.string("apple.weather"),"revision":.number(Double(version)), "device":.string(target.uuidString),
                "actions":.array([.string("forecast")]), "label":.string("Synthetic point")
            ])
            let connector = ComponentJSON.object([
                "id":.string("source"),"entry":.string("Weather"),"installation":.string("item"),"kind":.string("connector"),
                "enabled":.bool(true),"area":.string(area.uuidString),"resources":.array([.string("apple")]),
                "version":.number(3),"operations":.array([.string("forecast")])
            ]).updating("apple",apple ? device : nil)
            let pages: [ComponentJSON] = ["view","widget"].map { kind in
                .object(["id":.string(kind),"kind":.string(kind),"version":.number(1),"enabled":.bool(true),
                         "installation":.string("item"),"entry":.string("forecast"),"area":.string(area.uuidString),
                         "connector":.string("source"),"connectorVersion":.number(3)])
            }
            let item = ComponentJSON.object([
                "id":.string("item"),"source":.string("github"),"official":.bool(official),"locales":locales,
                "hostRequirements":.object(["apple":.number(1)]),
                "connectors":.object(["Weather":.object(["operations":.array([operation])])])
            ])
            return .object(["revision":.number(1),"workspaceID":.string(workspace.uuidString),
                            "bindings":.array(pages + [connector]),"installations":.array([item]),
                            "hostCapabilities":HostCapability.advertisement])
        }

        func client() async -> ComponentClient {
            let client = ComponentClient(area: area) { [self] fields in
                switch fields["action"] {
                case .string("catalog"): return value()
                case .string("page"): return .object(["page":page])
                case .string("invoke"):
                    requests.append(fields)
                    if let output { return output }
                    return try .object(["status":.string("ok"), "data":WeatherFixture.report().value(cached: false)])
                default: throw ServerError.invalidResponse
                }
            }
            await client.refresh()
            return client
        }
    }

    @Test func forecastIsPublishedByTheViewAndNeverFetchedByTheWidget() async throws {
        let catalog = Catalog()
        let client = await catalog.client()
        let permit = ComponentPublication.Source(access: "p", content: "1", calendar: false, shareable: false)
        client.observe(.init(revision: 1, widgetRevision: 1, sources: ["widget": permit]))
        let view = try #require(client.pages("view").first)
        let widget = try #require(client.pages("widget").first)
        let display = try #require(WeatherSession(client: client, binding: widget, restart: UUID()))
        let reader = try #require(WeatherSession(client: client, binding: view, restart: UUID()))
        #expect(client.usesAppleWeather(widget) && client.usesAppleWeather(view))
        #expect(display.target == catalog.target && reader.target == catalog.target)
        let now = WeatherFixture.now
        #expect(client.widgetValues.forecast(display, client: client, now: now) == nil)
        _ = try await display.loadPage(client: client, current: { true })
        await #expect(throws: ComponentPage.Invalid.self) {
            try await display.read(client: client, current: { true }, now: { now })
        }
        #expect(catalog.requests.isEmpty)
        let (_, weather) = try await reader.read(client: client, current: { true }, now: { now })
        let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1, pixelsHigh: 1,
            bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0))
        let mark = try #require(bitmap.cgImage)
        client.widgetValues.publish(.init(view: view, report: weather, markURL: weather.light, mark: mark),
                                    from: reader, client: client, now: now)
        let snapshot = try #require(client.widgetValues.forecast(display, client: client, now: now))
        #expect(snapshot.report.alerts.first?.summary == WeatherFixture.alert.summary)
        #expect(snapshot.markURL == weather.light)
        #expect(client.widgetValues.forecast(display, client: client, now: weather.expiry) == nil)
        client.observe(.init(revision: 2, widgetRevision: 1, sources: [:]))
        #expect(client.widgetValues.forecast(display, client: client, now: now) == nil)
        let sent = try #require(catalog.requests.last)
        #expect(sent["readOnly"] == .bool(true))
        #expect(sent["input"] == .object([:]))
        #expect(sent["source"] == .string("forecast"))
        #expect(sent["workspaceID"] == .string(catalog.workspace.uuidString))
        #expect(sent["binding"] == view["id"])
        #expect(catalog.requests.count == 1)
    }

    @Test func denialAndThrottlingDoNotTriggerAnotherReadOrExposeAProjection() async throws {
        let catalog = Catalog()
        let client = await catalog.client()
        for kind in ["view", "widget"] {
            let binding = try #require(client.pages(kind).first)
            let session = try #require(WeatherSession(client: client, binding: binding, restart: UUID()))
            for failure in [AppleFailure.unauthorized, .unavailable, .busy] {
                catalog.output = .object(["status": .string("denied"), "appleFailure": .string(failure.rawValue),
                                          "data": try WeatherFixture.report().value(cached: true)])
                let before = catalog.requests.count
                if kind == "widget" {
                    await #expect(throws: ComponentPage.Invalid.self) {
                        try await session.read(client: client, current: { true }, now: { WeatherFixture.now })
                    }
                    #expect(catalog.requests.count == before)
                    #expect(client.widgetValues.forecast(session, client: client, now: WeatherFixture.now) == nil)
                    continue
                }
                do {
                    _ = try await session.read(client: client, current: { true }, now: { WeatherFixture.now })
                    Issue.record("Denied result was displayed")
                } catch let ServerError.response(_, message) {
                    #expect(message == WeatherSetup.message(failure))
                }
                #expect(catalog.requests.count == before + 1)
                #expect(catalog.requests.last?["binding"] == binding["id"])
            }
        }
    }

    @Test func malformedAndReplacedGrantsNeverFallThroughToGenericControls() async throws {
        let catalog = Catalog()
        for index in 0...3 {
            catalog.version = index == 0 ? 4 : 3
            catalog.official = index != 1
            if index == 2 { catalog.operation = catalog.operation.updating("execution",nil) }
            if index == 3 { catalog.apple = false } // old connector with the same operation name
            let client = await catalog.client()
            let binding = try #require(client.pages("widget").first)
            #expect(client.usesAppleWeather(binding) == (index != 3))
            #expect(WeatherSession(client: client, binding: binding, restart: UUID()) == nil)
        }
        #expect(catalog.requests.isEmpty)
    }

    @Test func noMixedReadsOrLateResults() async throws {
        let catalog = Catalog()
        let client = await catalog.client()
        let binding = try #require(client.pages("view").first)
        let session = try #require(WeatherSession(client: client, binding: binding, restart: UUID()))
        let page = catalog.page
        catalog.page = page.updating("dataSources",.array([]))
        await #expect(throws: ComponentPage.Invalid.self) {
            try await session.read(client: client, current: { true })
        }
        #expect(catalog.requests.isEmpty)
        catalog.page = page
        await #expect(throws: CancellationError.self) {
            try await session.read(client: client, current: { catalog.requests.isEmpty }, now: { WeatherFixture.now })
        }
        #expect(catalog.requests.count == 1)
        catalog.output = .object(["status":.string("denied"), "data":try WeatherFixture.report().value(cached:false)])
        await #expect(throws: ServerError.self) {
            try await session.read(client: client, current: { true }, now: { WeatherFixture.now })
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_WEATHER_TEST_PACKAGE"] != nil))
    func packageProjection() async throws {
        // Optional cross-tree acceptance of the candidate component, including its real language tables.
        guard let root = ProcessInfo.processInfo.environment["AIDES_WEATHER_TEST_PACKAGE"] else { return }
        func file(_ path: String) throws -> ComponentJSON {
            try JSONDecoder().decode(ComponentJSON.self, from: Data(contentsOf: URL(filePath: root).appending(path:path)))
        }
        let catalog = Catalog()
        let unpacked = try UnpackedComponentFixture(at: URL(filePath: root).appending(path: "component"))
        let location = try #require(try unpacked.connector("forecast")["configuration"]?["properties"])
        let pixels = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1, pixelsHigh: 1,
            bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0))
        let pixel = try #require(pixels.cgImage)
        catalog.operation = try #require(try unpacked.connector("apple").items("operations").first)
        catalog.locales = try .object(["en":file("component/locales/en.json"), "zh-Hans":file("component/locales/zh-Hans.json")])
        let sample = try #require(try file("test/fixtures/apple.json")["forecast"])
        catalog.output = .object(["status":.string("ok"),"data":sample])
        let client = await catalog.client()
        let now = try #require(ISO8601DateFormatter().date(from: sample.text("fetchedAt")))
        for (kind, fileName) in [("view","appleforecast"),("widget","applecurrent")] {
            catalog.page = try kind == "widget" ? unpacked.liveWidget(fileName) : file("component/views/\(fileName).json")
            let binding = try #require(client.pages(kind).first)
            let session = try #require(WeatherSession(client:client,binding:binding,restart:UUID()))
            for language in ["en","zh-Hans","fr"] {
                client.componentPreferences = [language]
                let page: ComponentPage, data: WeatherDisplay
                if kind == "widget" {
                    page = try await session.loadPage(client: client, current: { true })
                    data = try WeatherDisplay(sample, now: now)
                } else {
                    (page, data) = try await session.read(client:client,current:{ true },now:{ now })
                }
                #expect(data.values == sample)
                #expect(page.copy.message("ui.weather.now") == catalog.locales[language == "zh-Hans" ? language : "en"]?["ui.weather.now"]?.stringValue)
                #expect(page.copy.message("ui.weather.legal") != nil)
                let readings = WeatherReadings(report:data, copy:page.copy, widget:kind == "widget", image:pixel)
                let temperature = language == "zh-Hans" ? "气温" : "Temperature"
                #expect(readings.summary(sample).contains(temperature + " " + 12.5.formatted(.number.locale(L10n.locale)) + "°C"))
                let hour = try #require(sample.items("hourly").first)
                #expect(readings.summary(hour).contains(temperature + " " + 12.1.formatted(.number.locale(L10n.locale)) + "°C"))
                // The coordinate labels belong to the original Open-Meteo setup form.
                for (field, key) in [("latitude","weather.lat"),("longitude","weather.lon")] {
                    let title = try #require(location[field]?["title"]?.stringValue)
                    #expect(title == "@l10n:" + key)
                    #expect(page.copy.resolve(title) == catalog.locales[language == "zh-Hans" ? language : "en"]?[key]?.stringValue)
                }
            }
        }
    }
}
