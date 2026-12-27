import AidesCore
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct SentryWidgetFaceTests {
    @Test func authorizedResultsAndFailuresAtEachSize() async throws {
        let host = SentryTileFocusTests.Host()
        await host.client.refresh(force: true)
        let grant = try #require(host.focus)
        let cases: [(String, WidgetFaceState)] = [
            ("ok", .normal), ("empty", .empty), ("partial", .error), ("forbidden", .denied),
            ("offline", .offline), ("rateLimited", .error), ("unavailable", .error)
        ]
        let geometry = WidgetGridGeometry(width: 384)
        for (status, expected) in cases {
            let data = SentryTileTrendTests.data(status, current: 8, previous: 3)
                .updating("retryAfter", status == "rateLimited" ? .number(30) : nil)
            let trend = try #require(SentryTileTrend(data, resource: host.resource))
            for size in WidgetGridSize.allCases {
                for chinese in [false, true] {
                    let model = SentryTile.widgetFace(title: "Alias", size: size, presentation: nil,
                        chinese: chinese, online: true, active: true, grant: grant, result: .received(trend))
                    #expect(model.title == "Alias" && model.size == size && model.state == expected)
                    #expect(!model.accessibilityLabel.contains("team/web"))
                    if expected == .normal {
                        #expect(model.rows.count == (size == .small ? 1 : size == .medium ? 3 : 4))
                        #expect(model.rows.first?.value == "8")
                        #expect(model.accessibilityLabel.contains(chinese ? "近 7 天未解决" : "Unresolved (7d)"))
                        #expect(model.accessibilityLabel.contains("34 / demo"))
                        if size != .small { #expect(model.rows.map(\.value).prefix(3) == ["8", "3", "+5"]) }
                        if size == .large { #expect(model.accessibilityLabel.contains("2026-03-11 08:01 UTC")) }
                    } else {
                        #expect(model.rows.isEmpty && model.trend.isEmpty && model.message != nil)
                    }
                    if ProcessInfo.processInfo.environment["AIDES_TEST_SENTRY_RENDER"] == "1" {
                        let frame = geometry.size(for: size)
                        let view = WidgetFace(model: model, open: { Issue.record("Unexpected navigation") }) {
                            Button("Details", systemImage: "info.circle") { Issue.record("Unexpected details") }
                            Button(chinese ? "查看" : "Check") { Issue.record("Unexpected read") }
                        }.frame(width: frame.width, height: frame.height)
                        let renderer = ImageRenderer(content: view)
                        renderer.scale = 1
                        let image = try #require(renderer.cgImage)
                        #expect(image.width == Int(frame.width) && image.height == Int(frame.height))
                    }
                }
            }
        }
        #expect(host.calls.isEmpty)
    }

    @Test func staleOrInactiveProjectionNeverShowsPriorCountsOrPackageSamples() async throws {
        let host = SentryTileFocusTests.Host()
        await host.client.refresh(force: true)
        let grant = try #require(host.focus)
        let data = try #require(SentryTileTrend(host.response, resource: host.resource))
        let template = try JSONDecoder().decode(ComponentJSON.self, from: Data("""
        {"size":"small","widgetPresentation":{"version":1,"sample":{"rows":[
          {"title":"@l10n:sample.title","value":"@l10n:sample.value"}]},
          "variants":{"small":{"maxRows":1},"medium":{"maxRows":1},"large":{"maxRows":1}}}}
        """.utf8))
        let presentation = try #require(try WidgetPresentation.parse(template))
        for size in WidgetGridSize.allCases {
            func project(_ result: SentryTileSession.State?, online: Bool = true, active: Bool = true,
                         permitted: Bool = true) -> WidgetFaceModel {
                SentryTile.widgetFace(title: "Alias", size: size, presentation: presentation,
                    chinese: false, online: online, active: active, grant: permitted ? grant : nil, result: result)
            }
            let normal = project(.received(data))
            #expect(normal.rows.map(\.value) == ["3"])
            let checks: [(WidgetFaceModel, WidgetFaceState)] = [
                (project(.received(data), online: false), .offline),
                (project(.received(data), active: false), .loading),
                (project(.received(data), permitted: false), .denied),
                (project(.failure("stale"), permitted: false), .denied),
                (project(.loading), .loading), (project(.failure("failure")), .error), (project(nil), .empty)
            ]
            for (model, state) in checks {
                #expect(model.state == state && model.rows.isEmpty && model.trend.isEmpty)
                #expect(!model.accessibilityLabel.contains("stale"))
                #expect(!model.accessibilityLabel.contains("sample."))
            }
        }
        #expect(host.calls.isEmpty)
    }
}
