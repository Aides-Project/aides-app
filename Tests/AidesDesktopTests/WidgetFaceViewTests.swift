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
