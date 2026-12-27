import Testing
@testable import AidesDesktop

struct PlotExportChoiceTests {
    @Test func menuAndSavePanelDescribeTheSameFilteredRows() {
        for chinese in [true, false] {
            for png in [true, false] {
                let filtered = PlotExportChoice.chat(filtered: true, rows: 1)
                let all = PlotExportChoice.chat(filtered: false, rows: 8)
                let chosen = filtered.file(png: png, chinese: chinese)
                #expect(chosen.scope == filtered.title(chinese: chinese) + "\n" + filtered.label(png: png, chinese: chinese))
                #expect(chosen.scope.contains(chinese ? "可见系列 (1 行)" : "Visible series (1 row)"))
                #expect(chosen.filename == (png ? "Chart-filtered.png" : "Chart-filtered.csv"))
                #expect(all.file(png: png, chinese: chinese).scope.contains(chinese ? "全部数据 (8 行)" : "All data (8 rows)"))
                #expect(!chosen.scope.contains(" · "))
            }
        }
    }

    @Test func componentRangeIsOnlyAppliedToThePicture() {
        let plot = PlotExportChoice.component
        #expect(plot.file(png: true, chinese: false).scope == "Current range (PNG)")
        #expect(plot.file(png: false, chinese: false).scope == "All series and intersections (CSV)")
        #expect(plot.file(png: true, chinese: true).scope == "当前范围图片（PNG）")
        #expect(plot.file(png: false, chinese: true).scope == "所有系列和交点（CSV）")
    }
}
