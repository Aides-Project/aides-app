import Testing
@testable import AidesServer

struct ObservationSelectionTests {
    @Test func onlyAnEnvelopeCanSelectAShape() {
        let offer = PresentationOffer(kinds: ["chart"], sources: ["R1"])
        for (name, english, chinese) in [
            ("histogram", "histogram", "直方图"), ("boxPlot", "box plot", "箱线图"),
            ("scatter", "scatter plot", "散点图"), ("timeline", "timeline", "时间线"),
            ("gantt", "Gantt chart", "甘特图"), ("calendarHeatmap", "calendar heatmap", "日历热力图")
        ] {
            for plain in ["Show the selected CSV as a \(english).", "请用所选 CSV 画\(chinese)"] {
                let response = PresentationProposal.parse(plain, offer: offer)
                #expect(response.blocks.isEmpty && response.text == plain)
            }
            let proposal = offer.header + "\n" + #"{"summary":"Data","blocks":[{"kind":"chart","source":"R1","payload":{"kind":"\#(name)"},"fallback":"Chart"}]}"#
            let block = PresentationProposal.parse(proposal, offer: offer).blocks.first
            #expect(block?.kind == "chart" && block?.source == "R1")
            #expect(block?.payload?["kind"]?.stringValue == name)
        }
    }
}
