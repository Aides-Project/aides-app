import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct PlotDesktopTests {
    func json(_ raw: String) throws -> ComponentJSON {
        try JSONDecoder().decode(ComponentJSON.self,from:Data(raw.utf8))
    }

    private var graph: ComponentJSON {
        get throws {
            try json(#"""
            {"xRange":[0,6.283185307179586],"yRange":[-1.5,1.5],
             "series":[{"name":"sin(x)","style":"curve","points":[{"x":0,"y":0},{"x":1.57,"y":1},{"x":3.14,"y":0},{"x":4.71,"y":-1},{"x":6.28,"y":0}]},
                       {"name":"cos(x)","style":"line","points":[{"x":0,"y":1},{"x":1.57,"y":0},{"x":3.14,"y":-1},{"x":4.71,"y":0},{"x":6.28,"y":1}]},
                       {"name":"=a,\"b\"","style":"scatter","points":[{"x":3,"y":1,"move":true}]}],
             "intersections":[{"x":0.785398,"y":0.707107},{"x":3.926991,"y":-0.707107}]}
            """#)
        }
    }

    @Test func liveActionAndPreviewHaveDistinctSources() throws {
        let layout = try json(#"""
        {"presentationVersion":4,"title":"Test","state":{"a":0},
         "actions":[{"id":"go","operation":"draw","input":{"amplitude":"$state.a"}}],
         "dataSources":[{"id":"read","operation":"read"}],
         "layout":[{"type":"slider","range":[-1,1,0.25],"title":"A","id":"a"},
                   {"type":"plot","title":"@l10n:graph","action":"go","fields":["graph"]},
                   {"type":"formula","title":"@l10n:result","source":"read","fields":["latex"]}]}
        """#)
        let locale = try json(#"{"graph":"Curves","result":"Formula"}"#)
        let page = try ComponentPage(layout,tables:["en":locale,"fr":try json(#"{"graph":"Courbes"}"#)],preferences:["fr"])
        #expect(page.localize("@l10n:graph") == "Courbes")
        #expect(page.localize("@l10n:result") == "Formula")
        let slider = page.controls[0]
        let scale = try #require(PlotSlider(slider))
        #expect(PageField.valid(slider,value:scale.value(6),choices:[]))
        #expect(!PageField.valid(slider,value:.number(0.6),choices:[]))
        var form = ComponentActionForm()
        form.fields = .object(["a":scale.value(6)])
        let action = try #require(page.action("go"))
        let input = try form.begin(action,row:.null,data:[:],page:page)
        #expect(input["amplitude"] == .number(0.5))
        let payload = ComponentJSON.object(["graph":try graph])
        form.result = payload
        let fixture = ["go":payload,"read":try json(#"{"latex":"x^2"}"#)]
        func projected(_ index: Int, action:String?, preview:Bool = false) -> ComponentJSON? {
            PlotProjection(title:"Test",node:page.controls[index],data:fixture,result:form.result,
                           resultAction:action,preview:preview).value
        }
        #expect(projected(1,action:"go") == payload["graph"])
        #expect(projected(1,action:"other") == nil)
        #expect(projected(2,action:"go") == .string("x^2"))
        form.fields = .object(["a":scale.value(7)])
        #expect(projected(1,action:"go") == nil)
        #expect(projected(1,action:nil,preview:true) == payload["graph"])
    }

    @Test func zoomAndProjectionStayFinite() throws {
        let data = try PlotData(graph)
        let original = PlotViewport(data)
        let zoom = try #require(original.zoom(0.5))
        #expect(zoom.y == -0.75...0.75)
        #expect(zoom.zoom(2) == original)
        #expect(PlotViewport(0,1e-11,-1,1) == nil)
        #expect(PlotViewport(1,0,-1,1) == nil)
        #expect(PlotViewport(0,1,-1,.infinity) == nil)
        let bounds = try #require(PlotViewport.clipped(CGPoint(x:-1e10,y:0),CGPoint(x:1e10,y:1)))
        #expect(bounds.0.x == 0 && bounds.1.x > 0.99 && bounds.1.x <= 1)
        #expect(PlotViewport.clipped(CGPoint(x:2,y:0),CGPoint(x:2,y:1)) == nil)
        let rows = PlotRow.rows(data,intersections:"Crossing")
        #expect(rows.count == 13 && rows[0].series == "Crossing")
        #expect(rows[0].marker && rows[1].marker && !rows[2].marker)
        #expect(rows[12].point.move)
    }

    @Test func tightZoomPreservesDistinctCoordinatesAndCountsOnlyVisibleMarkers() throws {
        let labels = PlotViewport.ticks(999999.999999...1000000)
        #expect(Set(labels).count == 5)
        #expect(labels.compactMap(Double.init).count == 5)
        let high = 1e12
        let narrow = try #require(PlotViewport(high.nextDown, high, -1, 1))
        #expect(narrow.zoom(0.5) == nil)
        #expect(PlotViewport.ticks(narrow.x).filter { !$0.isEmpty }.count == 2)
        let data = try PlotData(graph)
        let subset = try #require(PlotViewport(0,1,-1,1))
        #expect(data.intersections.filter(subset.contains) == [data.intersections[0]])
        #expect(subset.markerCount(data) == "1 / 2")
        #expect(PlotViewport(data).markerCount(data) == "2")
        let all = String(decoding:PlotExport.csv(data),as:UTF8.self)
        #expect(all.components(separatedBy:",intersection,").count == 3)
        let roots = [0.12345678,0.12345679]
        #expect(Set(PlotViewport.labels(roots,minimum:6)).count == 2)
    }

    @Test func writesInertCSVAndRefusesReplacement() throws {
        let bytes = try PlotExport.csv(PlotData(graph))
        let text = String(decoding:bytes,as:UTF8.self)
        #expect(text.contains("\"'=a,\"\"b\"\"\",scatter,3.0,1.0,true"))
        #expect(text.contains(",intersection,0.785398,0.707107,false"))
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".csv")
        defer { try? FileManager.default.removeItem(at:file) }
        try PlotExport.write(bytes,to:file)
        #expect(throws:(any Error).self) { try PlotExport.write(Data(),to:file) }
        #expect(try Data(contentsOf:file) == bytes)
    }

    @Test func nativePNGContainsChartInBothAppearances() throws {
        let data = try PlotData(graph)
        var images = [Data]()
        for dark in [false,true] {
            let palette = DesktopPalette(accent:.init(1,0.8,0),dark:dark,increased:dark)
            let graphic = PlotGraphic(data:data,viewport:PlotViewport(data),palette:palette,
                                      typography:DesktopTypography(ui:20),markerLabel:"Intersections")
            let png = try #require(PlotExport.png(graphic,title:"Test"))
            let decoded = try #require(NSBitmapImageRep(data:png))
            #expect(decoded.pixelsWide == 1920 && decoded.pixelsHigh >= 540)
            #expect(png.starts(with:[137,80,78,71,13,10,26,10]))
            images.append(png)
        }
        #expect(images[0] != images[1])
    }
}
