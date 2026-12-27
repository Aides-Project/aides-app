import AidesCore
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct WeatherWidgetFaceTests {
    private func credit() throws -> CGImage {
        let context = try #require(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8,
            bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        return try #require(context.makeImage())
    }

    private func copy(_ chinese: Bool) -> ComponentCopy {
        let language = chinese ? "zh-Hans" : "en"
        return ComponentCopy(tables: [language: .object([
            "ui.weather.condition.cloudy": .string(chinese ? "多云" : "Cloudy"),
            "ui.weather.alertTitle": .string(chinese ? "天气预警" : "Weather alerts"),
            "ui.weather.cached": .string(chinese ? "缓存" : "Cached"),
            "ui.weather.updated": .string(chinese ? "更新时间" : "Updated"),
            "ui.weather.alertsUnsupported": .string(chinese ? "不支持预警" : "Alerts unsupported")
        ])], preferences: [language])
    }

    @Test func allSizesRequireCurrentCreditAndCarryOnlyCurrentConditions() throws {
        let image = try credit()
        let now = WeatherFixture.now
        let report = try WeatherDisplay(WeatherFixture.report().value(cached: true), now: now)
        let unavailable = try WeatherDisplay(WeatherFixture.report(alerts: [], availability: .unsupported)
            .value(cached: true), now: now)
        for size in WidgetGridSize.allCases {
            let face = WeatherWidgetFace(title: "Alias", size: size, presentation: nil)
            for chinese in [false, true] {
                let table = copy(chinese)
                let normal = face.project(report, copy: table, mark: image, failed: false, now: now)
                #expect(normal.state == .normal)
                #expect(normal.title == "Alias" && normal.size == size)
                #expect(normal.rows.count == (size == .small ? 1 : size == .medium ? 2 : 3))
                #expect(normal.rows.first?.value == "32°F")
                #expect(normal.rows.first?.title.hasPrefix(chinese ? "多云" : "Cloudy") == true)
                #expect(normal.message == (chinese ? "天气预警 (1)" : "Weather alerts (1)"))
                #expect(normal.accessibilityLabel.contains(chinese ? "缓存" : "Cached"))
                #expect(normal.accessibilityLabel.contains("-04:00"))
                #expect(!normal.accessibilityLabel.contains(WeatherFixture.alert.details.absoluteString))
                #expect(!normal.accessibilityLabel.contains("23°F"))
                let missing = face.project(unavailable, copy: table, mark: image, failed: false, now: now)
                #expect(missing.message == (chinese ? "不支持预警" : "Alerts unsupported"))

                let denied = face.status(eligible: true, online: true, visible: true, authorized: false,
                                         loaded: true, failure: "stale failure", failureState: .error)
                let blocked: [(WidgetFaceModel, WidgetFaceState)] = [
                    (face.status(.empty), .empty),
                    (denied, .denied),
                    (face.project(report, copy: table, mark: nil, failed: false, now: now), .loading),
                    (face.project(report, copy: table, mark: nil, failed: true, now: now), .error),
                    (face.project(report, copy: table, mark: image, failed: false, now: report.expiry), .expired)
                ]
                for (result, expected) in blocked {
                    #expect(result.state == expected && result.rows.isEmpty)
                    #expect(!result.accessibilityLabel.contains("32°F"))
                    #expect(!result.accessibilityLabel.contains("stale failure"))
                }
            }
        }
    }

    @Test func statusAndRowPolicyRemainIndependentOfSamples() throws {
        let template = try JSONDecoder().decode(ComponentJSON.self, from: Data("""
        {"size":"small","widgetPresentation":{"version":1,"sample":{"rows":[
          {"title":"@l10n:sample.title","value":"@l10n:sample.value"}]},
          "variants":{"small":{"maxRows":1},"medium":{"maxRows":1},"large":{"maxRows":2}}}}
        """.utf8))
        let presentation = try #require(try WidgetPresentation.parse(template))
        let image = try credit()
        let report = try WeatherDisplay(WeatherFixture.report().value(cached: true), now: WeatherFixture.now)
        for size in WidgetGridSize.allCases {
            let face = WeatherWidgetFace(title: "Weather", size: size, presentation: presentation)
            let result = face.project(report, copy: copy(false), mark: image, failed: false, now: WeatherFixture.now)
            #expect(result.rows.count == presentation.maxRows(for: size))
            #expect(!result.accessibilityLabel.contains("sample"))
            for (eligible, online, visible, expected) in [
                (false, true, true, WidgetFaceState.setup), (true, false, true, .offline), (true, true, false, .loading)
            ] {
                let status = face.status(eligible: eligible, online: online, visible: visible, authorized: true,
                                         loaded: true, failure: nil, failureState: .error)
                #expect(status.state == expected && status.rows.isEmpty)
            }
        }
        #expect(WeatherWidgetFace.failureState(ServerError.response(status: 403, message: "")) == .denied)
        #expect(WeatherWidgetFace.failureState(WeatherDisplay.Failure.expired) == .expired)
        #expect(WeatherWidgetFace.failureState(WeatherDisplay.Failure.invalid) == .error)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_WIDGET_FACE_RENDER"] == "1"))
    func renderThreeFootprintsAndFourStatesWithoutReads() throws {
        let mark = try credit()
        let now = WeatherFixture.now
        let report = try WeatherDisplay(WeatherFixture.report().value(cached: true), now: now)
        var actions = 0
        for size in WidgetGridSize.allCases {
            let frame = WidgetGridGeometry(width: 384).size(for: size)
            let face = WeatherWidgetFace(title: "Apple Weather", size: size, presentation: nil)
            for chinese in [false, true] {
                let table = copy(chinese)
                let normal = face.project(report, copy: table, mark: mark, failed: false, now: now)
                for model in [normal, face.status(.empty), face.status(.error), face.status(.denied)] {
                    let panel = WidgetFace(model: model, open: { actions += 1 }) {
                        if model.state == .normal {
                            WeatherCreditButton(report: report, copy: table, image: mark)
                        }
                        Button("Source", systemImage: "info.circle") { actions += 1 }
                            .buttonStyle(DesktopIconButtonStyle())
                        Button("Reload", systemImage: "arrow.clockwise") { actions += 1 }
                            .frame(width: 20, height: 24)
                    }
                    .frame(width: frame.width, height: frame.height)
                    .environment(\.desktopTypography, DesktopTypography(ui: chinese ? 20 : 13))
                    .environment(\.colorScheme, chinese ? .dark : .light)
                    let view = NSHostingView(rootView: panel)
                    let window = NSWindow(contentRect: NSRect(origin: .zero, size: frame), styleMask: [.borderless],
                                          backing: .buffered, defer: false)
                    window.isReleasedWhenClosed = false
                    defer { window.close() }
                    window.contentView = view
                    view.layoutSubtreeIfNeeded()
                    let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                    view.cacheDisplay(in: view.bounds, to: rep)
                    #expect(view.bounds.width == (size == .small ? 184 : 384))
                    #expect(view.bounds.height == (size == .large ? 384 : 184))
                }
            }
        }
        #expect(actions == 0)
    }
}
