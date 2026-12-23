import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct ComponentStatLayoutTests {
    @Test func narrowLargeTextKeepsTimeAndMeridiemTogetherInTheStat() throws {
        let typography = DesktopTypography(ui: 20)
        func height(_ value: String, width: CGFloat) throws -> CGFloat {
            let page = try ComponentPage(.object(["title": .string("Weather"), "layout": .array([
                .object(["type": .string("stat"), "title": .string("Last checked"), "text": .string(value)])
            ])]))
            let renderer = ComponentRenderer(page: page, data: [:], state: .constant(.object([:])),
                                             perform: { _, _ in }, navigate: { _ in })
            return NSHostingView(rootView: renderer.frame(width: width)
                .environment(\.desktopTypography, typography)).fittingSize.height
        }
        let timestamp = "Jun 5, 2026 at 12:16 PM"
        let compact = try height(timestamp, width: 244)
        let regular = try height(timestamp, width: 700)
        #expect(compact > regular)
        #expect(try height("18.2", width: 244) == regular)
    }
}
