import Foundation
import Testing
@testable import AidesDesktop

struct CenterBrowseLayoutTests {
    private func browse(_ width: CGFloat, font: CGFloat = 13) -> CenterBrowseLayout {
        let sheet = CenterLayout(size: .init(width: width, height: 780), font: font)
        return CenterBrowseLayout(width: sheet.bodyWidth, windowWidth: width, uiSize: font)
    }

    @Test func responsiveCatalogAndTaskMembership() {
        for width in [550, 570, 571, 705, 706, 830, 980, 1129, 1130, 1160] {
            let layout = browse(CGFloat(width))
            let expected = width <= 705 ? 1 : width >= 1130 ? 3 : 2
            #expect(layout.columns(for: .all) == expected)
            #expect(layout.columns(for: .category("productivity")) == expected)
            #expect(layout.columns(for: .search("合并 PDF")) == expected)
            #expect(layout.columns(for: .discover) == min(2, expected))
            #expect(layout.columns(for: .topic("research")) == 1)
            #expect(layout.topicColumns == (width <= 705 ? 1 : 3))
        }
    }

    @Test func reflowForLargerInterfaceAndCollapsedSidebar() {
        #expect(browse(570).width > browse(571).width)
        #expect(browse(1160, font: 20).columns(for: .all) == 2)
        #expect(browse(830, font: 20).columns(for: .discover) == 1)
        #expect(browse(830, font: 20).topicColumns == 1)
        #expect(browse(550, font: 11).columns(for: .all) == 1)
    }
}
