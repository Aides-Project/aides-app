import AidesCore
@testable import AidesDesktop
import Foundation
import Testing

struct ChatCardPlotTests {
    typealias Row = [String: ComponentJSON]
    private let fields = ["preview.series","preview.x","preview.y","preview.move"]
    private var metadata: ComponentJSON {
        .object(["arrays":.object(Dictionary(uniqueKeysWithValues:fields.map { ($0, .string("preview")) }))])
    }

    private func card(_ rows: [Row], partial: Bool = false, layout: String = "chart",
                      count: Int? = nil, omit: String? = nil) -> ComponentChatCard {
        var keys = ["status"] + fields.filter { $0 != omit }
        var summary: Row = ["status":.string("ok")]
        if let count { keys.append("previewCount"); summary["previewCount"] = .number(Double(count)) }
        return ComponentChatCard(id:UUID(), task:UUID(), installation:UUID(), binding:UUID(), page:UUID(),
                                 component:"Synthetic", operation:"sample", source:"Test", layout:layout,
                                 fields:keys, rows:[summary] + rows, partial:partial, createdAt:.now,
                                 expires:nil, action:nil)
    }

    private func point(_ series: String, _ x: Double, _ y: Double, move: Bool = false) -> Row {
        ["preview.series":.string(series),"preview.x":.number(x),"preview.y":.number(y),"preview.move":.bool(move)]
    }

    @Test func curvesFollowReceiptOrderAndKeepTheirOwnBreaks() throws {
        let card = card([point("f",-1,-1),point("f",1,1,move:true),point("f",2,0.5),
                         point("g",-5,7),point("g",2,3)])
        let order = card.order(by:"preview.y",descending:true)
        #expect(order != Array(card.rows.indices))
        let plot = try #require(ChatCardPlot(card,metadata:metadata))
        #expect(plot.summary == 0)
        #expect(plot.data.series.map(\.name) == ["f(x)", "g(x)"])
        #expect(plot.data.series.map(\.style) == [.curve, .curve])
        #expect(plot.data.series[0].points.map(\.x) == [-1,1,2])
        #expect(plot.data.series[0].points.map(\.move) == [false,true,false])
        #expect(plot.data.series[1].points.map(\.x) == [-5,2])
        let columns = card.fields.map { PageColumn(path:$0,labels:metadata) }
        #expect(ChatCardSeries.resolve(card:card,metadata:metadata,columns:columns,order:order).isEmpty)
    }

    @Test func scatterPreservesRepeatsAndFollowsDataRange() throws {
        let rows = [point("scatter",5,1),point("scatter",-9,-10),point("scatter",5,1)]
        let plot = try #require(ChatCardPlot(card(rows,count:3),metadata:metadata))
        let series = try #require(plot.data.series.first)
        #expect(series.style == .scatter)
        #expect(series.points.map(\.x) == [5,-9,5])
        let viewport = PlotViewport(plot.data)
        #expect(series.points.allSatisfy(viewport.contains))
        #expect(viewport.x.lowerBound < -9 && viewport.y.lowerBound < -10)
    }

    @Test func incompleteProjectionCannotBridgeMissingPoints() {
        let samples = [point("f",-1,0),point("f",1,2,move:true)]
        #expect(ChatCardPlot(card(samples,partial:true),metadata:metadata) == nil)
        #expect(ChatCardPlot(card(samples,partial:true,count:2),metadata:metadata) != nil)
        #expect(ChatCardPlot(card(samples,partial:true,count:3),metadata:metadata) == nil)
        #expect(ChatCardPlot(card(samples,count:1),metadata:metadata) == nil)
        var omitted = samples
        omitted[1]["preview.move"] = nil
        #expect(ChatCardPlot(card(omitted,partial:true,count:2),metadata:metadata) == nil)
        #expect(ChatCardPlot(card(omitted,count:2),metadata:metadata) == nil)
        #expect(ChatCardPlot(card(omitted),metadata:metadata) != nil)
        #expect(ChatCardPlot(card(samples,layout:"table"),metadata:metadata) == nil)
        #expect(ChatCardPlot(card(samples,omit:"preview.move"),metadata:metadata) == nil)
        let wrong = metadata.updating("arrays",metadata["arrays"]?.updating("preview.x",.string("other")))
        #expect(ChatCardPlot(card(samples),metadata:wrong) == nil)
    }

    @Test func rejectedPointsNeverBecomeBars() {
        let f = point("f",1,2), g = point("g",1,2), scatter = point("scatter",1,2)
        var missing = f, malformed = f
        missing["preview.y"] = nil
        malformed["preview.move"] = .string("false")
        let cases = [[f,f],[g],[g,f],[f,g,f],[scatter,f],[f,scatter],[point("scatter",0,1,move:true)],
                     [missing],[malformed],[point("f",.infinity,0)],[point("f",1,1e13)],
                     [point("other",1,2)],[point("f",1,0,move:true)],Array(repeating:scatter,count:48)]
        for rows in cases {
            let card = card(rows)
            #expect(ChatCardPlot(card,metadata:metadata) == nil)
            let columns = card.fields.map { PageColumn(path:$0,labels:metadata) }
            #expect(ChatCardSeries.resolve(card:card,metadata:metadata,columns:columns,
                                           order:Array(card.rows.indices)).isEmpty)
        }
    }
}
