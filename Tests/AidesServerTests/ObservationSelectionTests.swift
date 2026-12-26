import Testing
@testable import AidesServer

struct ObservationSelectionTests {
    @Test func acceptsOnlyOneVisibleAnalysisAndRejectsNegativeOrAmbiguousRequests() {
        for (name, english, chinese) in [
            ("histogram", "histogram", "直方图"), ("boxPlot", "box plot", "箱线图"),
            ("scatter", "scatter plot", "散点图"), ("timeline", "timeline", "时间线"),
            ("gantt", "Gantt chart", "甘特图"), ("calendarHeatmap", "calendar heatmap", "日历热力图")
        ] {
            #expect(BuiltinVisualizationSkill.observations(in: "Show the selected CSV as a \(english).") == name)
            #expect(BuiltinVisualizationSkill.observations(in: "请用所选 CSV 画\(chinese)") == name)
        }
        for text in ["Explain histograms", "直方图是什么图", "Show a chart without a timeline",
                     "No scatter plots", "Histogram and box plot", "不要画甘特图", "Show this route"] {
            #expect(BuiltinVisualizationSkill.observations(in: text) == nil)
        }
    }
}
