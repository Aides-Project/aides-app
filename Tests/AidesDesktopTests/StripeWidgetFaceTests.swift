import AidesCore
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct StripeWidgetFaceTests {
    private func cases(size: WidgetGridSize, chinese: Bool) throws -> [WidgetFaceModel] {
        let face = StripeWidgetFace(title: "Stripe", size: size, presentation: nil, language: chinese ? .simplifiedChinese : .english)
        let raw = StripeTileReportTests.raw
        let report = try #require(StripeTileReport(raw))
        let empty = try #require(StripeTileReport(raw.updating("items", .array([])).updating("status", .string("empty"))))
        return [face.result(report), face.result(empty), face.status(.error), face.status(.denied)]
    }

    @Test func countsAcrossCurrenciesButNeverAddsBalances() throws {
        for chinese in [false, true] {
            for size in WidgetGridSize.allCases {
                let models = try cases(size: size, chinese: chinese)
                #expect(models.map(\.state) == [.normal, .empty, .error, .denied])
                let normal = models[0]
                #expect(normal.size == size)
                #expect(normal.rows.first?.value == (chinese ? "逾期 4 笔" : "4 overdue"))
                #expect(normal.rows.first?.detail == "2024-02-01 – 2024-03-01 UTC")
                #expect(normal.rows.first?.title.contains(chinese ? "沙箱" : "Sandbox") == true)
                #expect(normal.rows.count == (size == .small ? 1 : 3))
                if size != .small {
                    #expect(normal.rows.dropFirst().map(\.value) == ["3501", "9007199254740991"])
                    #expect(normal.rows[1].title == (chinese ? "JPY 最小货币单位" : "JPY minor units"))
                    #expect(normal.rows[2].title == (chinese ? "USD 最小货币单位" : "USD minor units"))
                }
                for model in models.dropFirst() {
                    #expect(model.message != nil && model.rows.isEmpty && model.trend.isEmpty)
                    #expect(!model.accessibilityLabel.contains("3501"))
                    #expect(!model.accessibilityLabel.contains("USD"))
                }
            }
        }
    }

    @Test func partialScanNeverMeansNoOverdueInvoices() throws {
        let raw = StripeTileReportTests.raw.updating("status", .string("partial"))
        let partial = try #require(StripeTileReport(raw))
        let incomplete = try #require(StripeTileReport(raw.updating("items", .array([]))))
        for size in WidgetGridSize.allCases {
            let face = StripeWidgetFace(title: "Billing", size: size, presentation: nil, language: .english)
            #expect(face.result(partial).message == "Partial results")
            #expect(face.result(incomplete).state == .error)
            #expect(face.result(incomplete).rows.isEmpty)
        }
    }

    @Test func dashboardTitleCannotRevealAccountOrDisambiguation() {
        for title in ["Billing acct_Sandbox", "Billing (demo account)"] {
            #expect(StripeWidgetFace.safeTitle(title, base: "Billing", fallback: "Stripe") == "Stripe")
        }
        #expect(StripeWidgetFace.safeTitle("acct_A", base: "acct_A", fallback: "Stripe") == "Stripe")
        #expect(StripeWidgetFace.safeTitle("Billing", base: "Billing", fallback: "Stripe") == "Billing")
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_WIDGET_FACE_RENDER"] == "1"))
    func renderExactFootprintsWithoutInvokingARead() throws {
        let grid = WidgetGridGeometry(width: 384)
        var actions = 0
        for size in WidgetGridSize.allCases {
            let frame = grid.size(for: size)
            for chinese in [false, true] {
                for model in try cases(size: size, chinese: chinese) {
                    for enlarged in [false, true] {
                        let face = WidgetFace(model: model, open: { actions += 1 }) {
                            Button("Balances", systemImage: "info.circle") { actions += 1 }.frame(width: 20, height: 24)
                            Button("Hide", systemImage: "eye.slash") { actions += 1 }.frame(width: 20, height: 24)
                        }
                        .frame(width: frame.width, height: frame.height)
                        .environment(\.desktopTypography, DesktopTypography(ui: enlarged ? 20 : 13))
                        .environment(\.colorScheme, enlarged ? .dark : .light)
                        let renderer = ImageRenderer(content: face)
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
