import Foundation
import Testing
@testable import AidesCore

struct PlotPresentationTests {
    private func json(_ raw: String) throws -> ComponentJSON {
        try JSONDecoder().decode(ComponentJSON.self, from: Data(raw.utf8))
    }

    private let page = #"""
    {"presentationVersion":4,"state":{"a":1},"actions":[{"id":"go","operation":"draw"}],"layout":[
     {"type":"slider","id":"a","range":[-2,2,0.1],"title":"Parameter"},
     {"type":"plot","action":"go","title":"Projection","fields":["graph"]},
     {"type":"formula","action":"go","title":"Formula","fields":["latex"]}]}
    """#

    @Test func validateControlsAndSlider() throws {
        let definition = try json(page)
        try NativePresentation.validate(definition)
        let slider = try #require(PlotSlider(PlotPresentation.nodes(definition)[0]))
        for index in 0...slider.steps { #expect(slider.index(slider.value(index)) == index) }
        #expect(slider.value(20) == .number(0))
        #expect(slider.index(.number(-2.1)) == nil)
        #expect(slider.index(.number(1.05)) == nil)
        for (from,to) in [("[-2,2,0.1]","[-2,2,0]"), ("[-2,2,0.1]","[0,1,0.000001]"),
                         ("[-2,2,0.1]","[-2,2,0.3]"), ("[-2,2,0.1]","[1,0,1]"),
                         ("Version\":4","Version\":3"), ("\"a\":1","\"a\":3"),
                         ("\"graph\"","\"a\",\"b\""), ("\"graph\"",""),
                         ("\"action\":\"go\"","\"action\":\"other\""),
                         ("\"plot\"","\"plot\",\"range\":[]"), ("\"plot\"","\"plot\",\"source\":\"go\"")] {
            let bad = try json(page.replacingOccurrences(of: from, with: to))
            #expect(throws: StorageError.self) { try NativePresentation.validate(bad) }
        }
    }

    @Test func strictDataAndReuse() throws {
        let definition = try json(page)
        let raw = #"{"series":[{"name":"Budget","style":"line","points":[{"x":0,"y":0},{"x":2,"y":1,"move":true}]}],"xRange":[0,2],"intersections":[{"x":2,"y":1}]}"#
        for (name,style) in [("Budget","line"),("Temperature °C","scatter"),("sin(x)","curve")] {
            let graph = try json(raw.replacingOccurrences(of:"Budget",with:name).replacingOccurrences(of:"line",with:style))
            try PlotPresentation.validateOutput(.object(["graph":graph]), page:definition, operation:"draw",read:false)
            let data = try PlotData(graph)
            #expect(data.series[0].points[1].move && data.intersections.count == 1)
            #expect(data.series[0].style.rawValue == style && data.series[0].name == name)
        }
        for (from,to) in [("Budget"," "), ("Budget","abc\u{202e}"), ("line","script"), ("[0,2]","[0,0]"),
                         ("[0,2]","[1,1.0000000001]"), ("[0,2]","[0,2e12]"), ("true","1"),
                         ("\"x\":0","\"url\":0"), ("\"y\":1","\"y\":1,\"code\":1")] {
            let bad = try json(raw.replacingOccurrences(of:from,with:to))
            #expect(throws: StorageError.self) {
                try PlotPresentation.validateOutput(.object(["graph":bad]),page:definition,operation:"draw",read:false)
            }
        }
        let over = ComponentJSON.array(Array(repeating:try json(#"{"x":1,"y":2}"#),count:4097))
        #expect(throws: StorageError.self) {
            try PlotData(.object(["series":.array([.object(["name":.string("A"),"style":.string("line"),"points":over])])]))
        }
    }

    @Test func pageBudgetAndMissingSignals() throws {
        let definition = try json(page)
        let plot = try #require(PlotPresentation.nodes(definition).first { $0["type"] == .string("plot") })
        var values = try #require(definition.objectValue)
        values["layout"] = .array(Array(repeating:plot,count:5))
        let excess = ComponentJSON.object(values)
        #expect(throws: StorageError.self) { try NativePresentation.validate(excess) }
        let bad = try json(#"{"graph":{"series":[]},"latex":"\\input{a}"}"#)
        try PlotPresentation.validateOutput(.object([:]),page:definition,operation:"draw",read:false)
        try PlotPresentation.validateOutput(bad,page:definition,operation:"other",read:false)
        try PlotPresentation.validateOutput(bad,page:definition,operation:"draw",read:true)
        #expect(throws: StorageError.self) {
            try PlotPresentation.validateOutput(bad,page:definition,operation:"draw",read:false)
        }
    }

    @Test func typesetOnlyFixedLatex() throws {
        let formula = try DisplayFormula(.string(#"\int_{0}^{2\pi} \sin(x) + \frac{1}{\sqrt{x}}"#))
        #expect(formula.runs.map(\.text).joined() == "∫02π sin(x) + (1)⁄(√(x))")
        #expect(formula.runs[1].script == -1 && formula.runs[2].script == 1)
        for bad in [#"\href{a}{b}"#, #"\include{file}"#,"", "x}", "x^", #"\frac{1}"#, #"\def\a{x}"#,
                    "a\u{202e}",String(repeating:"x", count:1025),
                    String(repeating:"{",count:13)+"x"+String(repeating:"}",count:13)] {
            #expect(throws: StorageError.self) { try DisplayFormula(.string(bad)) }
        }
    }

    @Test func displayCapabilityIsNotExecutable() {
        #expect(HostCapability(rawValue:"plotView") == nil)
        let required = ComponentJSON.object(["plotView":.number(1)])
        #expect(!HostCapability.accepts(required, advertised:HostCapability.capabilities(for:"0.8.0")))
        #expect(HostCapability.accepts(required, advertised:HostCapability.capabilities(for:"0.8.1")))
    }
}
