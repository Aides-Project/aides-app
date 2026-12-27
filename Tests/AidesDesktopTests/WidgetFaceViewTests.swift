import AidesCore
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct WidgetFaceViewTests {
    @Test func flatAndExtremeDataStayInsideGraph() {
        let rect = CGRect(x: 3, y: 4, width: 200, height: 50)
        let flat = WidgetFaceTrend(values: [2, 2, 2]).path(in: rect)
        #expect(flat.boundingRect.minY == rect.midY)
        #expect(flat.boundingRect.maxY == rect.midY)
        let extent = Double.greatestFiniteMagnitude
        let varied = WidgetFaceTrend(values: [-extent, 0, extent]).path(in: rect)
        #expect(varied.boundingRect == rect)
        #expect(WidgetFaceTrend(values: [0, .nan]).path(in: rect).isEmpty)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_WIDGET_FACE_RENDER"] == "1"))
    func longStatusFitsACompleteHintWithoutLosingTheFullAccessibleMessage() throws {
        for (language, lead, extra) in [
            ("en", "Check sign-in, the grid and visible fields.", " Access requires a reviewed client and organization consent."),
            ("zh-Hans", "请检查登录状态、网格和可见字段。", "连接需客户端审核及组织许可。")
        ] {
            let full = lead + String(repeating: extra, count: 5)
            func model(_ message: String, size: WidgetGridSize) -> WidgetFaceModel {
                WidgetFaceModel.sample(title: "Snapshot", size: size, component: "", entry: "", template: nil,
                                      copy: ComponentCopy(tables: [:], preferences: [language]),
                                      state: .error, message: message)
            }
            func pixels(_ message: String, size: WidgetGridSize, font: Int) throws -> Data {
                let frame = WidgetGridGeometry(width: 384).size(for: size)
                let face = WidgetFace(model: model(message, size: size))
                    .frame(width: frame.width, height: frame.height)
                    .environment(\.desktopTypography, DesktopTypography(ui: font))
                let renderer = ImageRenderer(content: face)
                renderer.scale = 1
                return try #require(renderer.cgImage?.dataProvider?.data) as Data
            }
            let face = model(full, size: .small)
            #expect(face.firstStatusSentence == lead)
            #expect(face.accessibilityLabel == "Snapshot\n" + full)
            let small = try pixels(full, size: .small, font: 13)
            let short = try pixels(lead, size: .small, font: 13)
            #expect(small == short)
            let large = try pixels(full, size: .large, font: 13)
            let largeShort = try pixels(lead, size: .large, font: 13)
            #expect(large != largeShort)
            let caption = try #require(face.statusCaption)
            #expect(caption == (language == "en" ? "Could not load data" : "无法载入数据"))
            let fallback = try pixels(String(repeating: "long ", count: 80), size: .small, font: 20)
            let compact = try pixels(caption, size: .small, font: 20)
            #expect(fallback == compact)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_WIDGET_FACE_RENDER"] == "1"))
    func renderingLiveControlsNeverInvokesActions() throws {
        var actions = 0
        let face = WidgetFaceModel(title: "Calendar", size: .small,
                                   rows: [.init(title: "Design review", value: "10:30")])
        let panel = WidgetFace(model: face, open: { actions += 1 }) {
            Button("Details", systemImage: "info.circle") { actions += 1 }
            Button("Reload", systemImage: "arrow.clockwise") { actions += 1 }
        }
        .frame(width: 184, height: 184)
        let renderer = ImageRenderer(content: panel)
        renderer.scale = 1
        let image = try #require(renderer.cgImage)
        #expect(image.width == 184 && image.height == 184)
        #expect(actions == 0)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_WIDGET_FACE_RENDER"] == "1"))
    func nativeFramesWithLongTextAndAllFootprints() throws {
        let rows = [
            WidgetFaceRow(title: "Net balance including forecast expenses", value: "−12,345.67 USD", detail: "待结算"),
            WidgetFaceRow(title: "交通费和演示材料制作费", value: "−480.00 USD"),
            WidgetFaceRow(title: "Travel", value: "−730.00 USD")
        ]
        for theme in DesktopTheme.allCases {
            for scheme in [ColorScheme.light, .dark] {
                for ui in [13, 20] {
                    let geometry = WidgetGridGeometry(width: ui == 13 ? 320 : 384, minimumCell: ui == 13 ? 152 : 184)
                    for size in WidgetGridSize.allCases {
                        let frame = geometry.size(for: size)
                        for state in [WidgetFaceState.normal, .denied, .loading, .offline] {
                            let face = WidgetFaceModel(title: "年度财务汇总 Financial overview", size: size,
                                                       state: state, rows: rows)
                            let content = WidgetFace(model: face).frame(width: frame.width, height: frame.height)
                                .environment(\.desktopAccent, DesktopAccent(theme: theme))
                                .environment(\.colorScheme, scheme)
                                .environment(\.desktopTypography, DesktopTypography(ui: ui))
                            let renderer = ImageRenderer(content: content)
                            renderer.scale = 1
                            let image = try #require(renderer.cgImage)
                            #expect(image.width == Int(frame.width))
                            #expect(image.height == Int(frame.height))
                        }
                    }
                }
            }
        }
    }
}
