import AidesCore
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct HealthTileFaceTests {
    private func choice(_ provider: String) -> HealthReviewChoice {
        .init(page: .object([:]), connector: .object(["entry": .string(provider)]),
              metric: provider == "polar" ? "sleep" : "weight", label: "Synthetic account")
    }

    private func models(for provider: String, size: WidgetGridSize) throws -> [WidgetFaceModel] {
        let option = choice(provider)
        let metric = try #require(HealthTileSession.Metric(rawValue: option.metric))
        let results: [HealthTileSession.Result] = [
            .average(metric == .sleep ? 25_200 : 63.5, days: 5, partial: true, fetched: .now),
            .empty, .timedOut, .denied, .loading, .offline, .rateLimited, .unavailable
        ]
        return results.map {
            HealthTileFace.reading(option, metric, $0, .now.addingTimeInterval(60))
                .model(title: "Daily health 健康", size: size, presentation: nil)
        }
    }

    @Test(arguments: WidgetGridSize.allCases, ["polar", "googlehealth"])
    func singleMeasurementAndFailures(_ size: WidgetGridSize, _ provider: String) throws {
        let states = try models(for: provider, size: size)
        #expect(states.map(\.state) == [.normal, .empty, .error, .denied, .loading, .offline, .error, .error])
        let normal = states[0]
        let measurement = try #require(normal.rows.first)
        #expect(measurement.title.contains("5/7"))
        #expect(measurement.title.contains(provider == "polar" ? HealthTileSession.Metric.sleep.name :
                                              HealthTileSession.Metric.weight.name))
        if provider == "polar" {
            let duration = Duration.seconds(25_200).formatted(
                .units(allowed: [.hours, .minutes, .seconds], width: .abbreviated, maximumUnitCount: 2)
                    .locale(L10n.locale))
            #expect(measurement.value == duration)
        } else {
            #expect(measurement.value == 63.5.formatted(.number.locale(L10n.locale)) + ccText(" kg", " 千克"))
        }
        #expect(normal.message == ccText("Partial data", "部分数据"))
        #expect(normal.rows.count == min(4, WidgetPresentation.rowLimit(for: size)))
        #expect(states.allSatisfy { $0.size == size && $0.trend.isEmpty })
        for failure in states.dropFirst() {
            #expect(failure.message != nil && failure.rows.isEmpty)
            #expect(!failure.accessibilityLabel.contains(measurement.value))
            #expect(!failure.accessibilityLabel.contains("Synthetic account"))
        }
    }

    @Test(arguments: WidgetGridSize.allCases)
    func invisibleExpiredOrRevokedSessionNeverDisclosesValues(_ size: WidgetGridSize) async throws {
        let session = HealthTileSession()
        let option = choice("googlehealth")
        let deadline = Date.now.addingTimeInterval(60)
        func model(online: Bool = true, foreground: Bool = true, revoked: Bool = false,
                   now: Date = .now) -> WidgetFaceModel {
            HealthTileFace(online: online, foreground: foreground, choices: revoked ? [] : [option],
                           session: session, now: now)
                .model(title: "Health", size: size, presentation: nil)
        }
        #expect(model().message == HealthTileFace.disclosure)
        #expect(session.result == nil && session.metric == nil)
        var reads = 0
        await session.show(.weight, source: option.source, until: deadline, current: { true }) {
            reads += 1
            return .object(["source": .string(option.source), "status": .string("ok"),
                            "expires": .number(floor(deadline.timeIntervalSince1970)), "fetched": .number(123),
                            "current": .object(["mean": .number(63.5), "unit": .string("kg"),
                                                "valid": .number(5), "missing": .number(2)])])
        }?.value
        let value = try #require(model().rows.first?.value)
        for hidden in [model(online: false), model(foreground: false), model(revoked: true), model(now: deadline)] {
            #expect(hidden.rows.isEmpty && !hidden.accessibilityLabel.contains(value))
        }
        session.clear()
        #expect(model().rows.isEmpty && !model().accessibilityLabel.contains(value))
        #expect(reads == 1)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_WIDGET_FACE_RENDER"] == "1"))
    func renderHealthFramesWithoutNavigationOrReads() throws {
        var opened = false
        for provider in ["polar", "googlehealth"] {
            for size in WidgetGridSize.allCases {
                let frame = WidgetGridGeometry(width: 384, minimumCell: 184).size(for: size)
                for model in try models(for: provider, size: size).prefix(4) {
                    let card = WidgetFace(model: model, open: { opened = true }) {
                        Image(systemName: "info.circle").frame(width: 32, height: 32)
                        Image(systemName: "eye.slash").frame(width: 20, height: 24)
                    }.frame(width: frame.width, height: frame.height)
                    let renderer = ImageRenderer(content: card)
                    renderer.scale = 1
                    let image = try #require(renderer.cgImage)
                    #expect(image.width == (size == .small ? 184 : 384))
                    #expect(image.height == (size == .large ? 384 : 184))
                }
            }
        }
        #expect(!opened)
    }
}
