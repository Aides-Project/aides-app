import AidesCore
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct AnalyticsTilePresentationTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_ANALYTICS_RENDER"] == "1"))
    func narrowAndWideSummaries() throws {
        let ga = AnalyticsTileReportTests.sample("ga4", resource: "123/456")
        let clicks = AnalyticsTileReportTests.sample("searchconsole", resource: "sc-domain:example.org")
        let cases = [
            ga.updating("status", .string("partial")).updating("partial", .bool(true))
                .updating("thresholded", .bool(true)).updating("sampled", .bool(true)).updating("current", nil),
            ga.updating("previous", .number(0)),
            clicks.updating("status", .string("empty")).updating("previous", nil).updating("current", nil),
            clicks
        ]
        for data in cases {
            let report = try #require(AnalyticsTileReport(data, source: data.text("source"),
                                                          resource: data.text("resource"), days: 7))
            for language in [AppLanguage.english, .simplifiedChinese] {
                for scheme in [ColorScheme.light, .dark] {
                    for width in [190, 380] {
                        for size in [13, 20] {
                            let summary = AnalyticsTileSummary(report: report, language: language)
                                .frame(width: CGFloat(width)).environment(\.colorScheme, scheme)
                                .environment(\.desktopTypography, DesktopTypography(ui: size))
                            let image = try #require(ImageRenderer(content: summary).cgImage)
                            #expect(image.width == width && image.height > 90)
                        }
                    }
                }
            }
        }
    }
}
