import AidesCore
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct AnalyticsWidgetFaceTests {
    private func cases(_ source: String, size: WidgetGridSize, language: AppLanguage) throws -> [WidgetFaceModel] {
        let resource = source == "ga4" ? "123/456" : "sc-domain:example.org"
        let sample = AnalyticsTileReportTests.sample(source, resource: resource)
        let face = AnalyticsWidgetFace(title: source, size: size, presentation: nil, language: language)
        func result(_ data: ComponentJSON) throws -> WidgetFaceModel {
            let report = try #require(AnalyticsTileReport(data, source: source, resource: resource, days: 7))
            return face.result(report, source: source, resource: resource, missingView: false)
        }
        let empty = sample.updating("previous", nil).updating("current", nil).updating("status", .string("empty"))
        return [try result(sample), try result(empty), face.status(.denied), face.status(.error)]
    }

    @Test(arguments: ["ga4", "searchconsole"])
    func twoProvidersKeepUnitsDatesAndNoStaleResults(_ source: String) throws {
        for language in [AppLanguage.english, .simplifiedChinese] {
            for size in WidgetGridSize.allCases {
                let models = try cases(source, size: size, language: language)
                #expect(models.map(\.state) == [.normal, .empty, .denied, .error])
                let normal = models[0]
                let denied = language == .simplifiedChinese ? "访问被拒绝" : "Access denied"
                #expect(models[2].statusCaption == denied)
                #expect(models[2].message == denied)
                let metric = source == "ga4" ? (language == .simplifiedChinese ? "自然搜索会话数" : "Organic sessions")
                                             : (language == .simplifiedChinese ? "网页点击数" : "Web clicks")
                #expect(normal.rows.first == WidgetFaceRow(title: metric, value: "6", detail: "2026-03-05 – 2026-03-11"))
                #expect(normal.size == size && normal.title == source)
                #expect(normal.rows.count == (size == .small ? 1 : size == .medium ? 3 : 4))
                if size != .small {
                    #expect(normal.rows[1].value == "8")
                    #expect(normal.rows[2].value.contains("25"))
                }
                for model in models.dropFirst() {
                    #expect(model.rows.isEmpty && model.trend.isEmpty && model.message != nil)
                    #expect(!model.accessibilityLabel.contains("2026-03-11"))
                    #expect(!model.accessibilityLabel.contains("example.org"))
                }
            }
        }
    }

    @Test func partialAndZeroAreNotInferredPercentages() throws {
        let resource = "123/456"
        let data = AnalyticsTileReportTests.sample("ga4", resource: resource)
        let zero = data.updating("previous", .number(0))
        let partial = data.updating("partial", .bool(true)).updating("current", nil)
            .updating("status", .string("partial")).updating("sampled", .bool(true))
        for sample in [zero, partial] {
            let report = try #require(AnalyticsTileReport(sample, source: "ga4", resource: resource, days: 7))
            for size in WidgetGridSize.allCases {
                let face = AnalyticsWidgetFace(title: "Custom name", size: size, presentation: nil, language: .english)
                let model = face.result(report, source: "ga4", resource: resource, missingView: false)
                #expect(model.title == "Custom name")
                #expect(model.rows.first?.value == (report.partial ? "No data" : "6"))
                #expect(!model.accessibilityLabel.contains("%"))
                if report.partial {
                    #expect(model.message == "Incomplete data")
                    #expect(!model.accessibilityLabel.contains("Change"))
                }
            }
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_ANALYTICS_RENDER"] == "1"))
    func renderExactFootprintsWithoutReading() throws {
        let grid = WidgetGridGeometry(width: 384)
        var actions = 0
        for source in ["ga4", "searchconsole"] {
            for size in WidgetGridSize.allCases {
                let frame = grid.size(for: size)
                for language in [AppLanguage.english, .simplifiedChinese] {
                    for model in try cases(source, size: size, language: language) {
                        let view = WidgetFace(model: model, open: { actions += 1 }) {
                            Button("Details", systemImage: "info.circle") { actions += 1 }
                            Button("Check trend", systemImage: "arrow.clockwise") { actions += 1 }
                        }
                        .frame(width: frame.width, height: frame.height)
                        .environment(\.desktopTypography, DesktopTypography(ui: language == .simplifiedChinese ? 20 : 13))
                        .environment(\.colorScheme, language == .simplifiedChinese ? .dark : .light)
                        let renderer = ImageRenderer(content: view)
                        renderer.scale = 1
                        let image = try #require(renderer.cgImage)
                        #expect(image.width == Int(frame.width) && image.height == Int(frame.height))
                    }
                }
            }
        }
        #expect(actions == 0)
    }
}
