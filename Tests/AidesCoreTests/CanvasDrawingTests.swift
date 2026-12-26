import AidesCore
import Foundation
import Testing

struct CanvasDrawingTests {
    private func json(_ string: String) throws -> ComponentJSON {
        try JSONDecoder().decode(ComponentJSON.self, from: Data(string.utf8))
    }

    private func drawing(_ node: ComponentJSON, duration: ComponentJSON = .number(4)) -> ComponentJSON {
        .object(["width": .number(640), "height": .number(320), "duration": duration, "nodes": .array([node])])
    }

    @Test func interpolatesTransformsAndHoldsUnspecifiedProperties() throws {
        let circle = try json(#"""
        {"shape":"circle","x":50,"y":20,"r":6,"fill":"#eAB800","hit":"restart",
         "frames":[{"t":0,"x":0},{"t":0.5,"x":320,"rotation":4,"scale":2},{"t":1,"x":640}]}
        """#)
        let drawing = try CanvasDrawing(drawing(circle))
        let node = try #require(drawing.nodes.first)
        #expect(drawing.duration == 4)
        #expect(node.fill == 0xeab800)
        #expect(node.pose(at: -1).x == 0)
        #expect(node.pose(at: 0.25).x == 160)
        #expect(node.pose(at: 0.25).y == 20)
        #expect(node.pose(at: 0.5).scale == 2)
        #expect(node.pose(at: 0.75).rotation == 2)
        #expect(node.pose(at: 1).x == 640)
        #expect(node.hit == "restart")
    }

    @Test func rejectsUnexpectedFieldsMalformedGeometryAndMotion() throws {
        for node in [
            #"{"shape":"image","src":"https://invalid.example"}"#,
            #"{"shape":"circle","r":5,"onclick":"native()"}"#,
            #"{"shape":"circle","r":5,"hit":"constructor"}"#,
            #"{"shape":"circle","r":5,"hit":"file:bad"}"#,
            #"{"shape":"circle","r":5,"fill":"url(#abcd)"}"#,
            #"{"shape":"rect","width":1,"height":0}"#,
            #"{"shape":"group","children":[]}"#,
            #"{"shape":"path","points":[[0,1],[3,4,5]]}"#,
            ##"{"shape":"path","points":[[0,1],[3,4]],"fill":"#123456"}"##,
            #"{"shape":"text","text":"hello","font":"file:///x"}"#,
            #"{"shape":"text","text":"a\nb"}"#,
            #"{"shape":"circle","r":1,"frames":[{"t":0},{"t":1},{"t":1}]}"#,
            #"{"shape":"circle","r":1,"frames":[{"t":0},{"t":0.9}]}"#,
            #"{"shape":"circle","r":1,"frames":[{"t":0},{"t":1,"script":"alert()"}]}"#
        ] {
            let value = drawing(try json(node))
            #expect(throws: (any Error).self) { try CanvasValidators.validateDrawing(value) }
        }
        let basic = try json(#"{"shape":"circle","r":1}"#)
        for bad in [Double.infinity, -.infinity, .nan, -2, 601] {
            let value = drawing(basic, duration: .number(bad))
            #expect(throws: (any Error).self) { try CanvasValidators.validateDrawing(value) }
        }
    }

    @Test func aggregateLimitsApplyToNestedGroups() throws {
        let circle = try json(#"{"shape":"circle","r":1}"#)
        let point = ComponentJSON.array([.number(0), .number(0)])
        let path = ComponentJSON.object(["shape": .string("path"), "points": .array(Array(repeating: point, count: 4097))])
        func group(_ children: [ComponentJSON]) -> ComponentJSON {
            .object(["shape": .string("group"), "children": .array(children)])
        }
        let ok = drawing(group(Array(repeating: circle, count: 255)))
        #expect(try CanvasDrawing(ok).duration == nil)
        let loop = try json(#"{"shape":"circle","r":2,"frames":[{"t":0},{"t":1}]}"#)
        let deep = (0..<6).reduce(circle) { result, _ in group([result]) }
        let scale = try json(#"{"shape":"group","scale":3,"children":[{"shape":"circle","r":2,"scale":3}]}"#)
        let huge = ComponentJSON.object(["shape": .string("text"), "text": .string(String(repeating: "字", count: 171))])
        for node in [group(Array(repeating: circle, count: 256)), group([path, path]), deep, scale, huge] {
            let value = drawing(node)
            #expect(throws: (any Error).self) { try CanvasValidators.validateDrawing(value) }
        }
        let noDuration = ComponentJSON.object(["width": .number(80), "height": .number(80), "nodes": .array([loop])])
        #expect(throws: (any Error).self) { try CanvasValidators.validateDrawing(noDuration) }
    }

    @Test func validatesBothTheProposalAndEveryFrame() throws {
        let valid = drawing(try json(#"{"shape":"path","points":[[0,1],[2,3]]}"#))
        let bad = drawing(try json(#"{"shape":"rect","width":1,"height":2,"source":"file://test"}"#))
        let work = CanvasWork(title: "A", purpose: "B", summary: "C", interaction: "D", controls: [],
                              initialState: .object([:]), script: "return {state}", drawing: valid)
        let validators = CanvasValidators(drawing: CanvasValidators.validateDrawing)
        try work.validate(validators: validators)
        try CanvasFrame(state: .object([:]), drawing: valid).validate(for: work, validators: validators)
        #expect(throws: CanvasValidationError.self) {
            try CanvasFrame(state: .object([:]), drawing: bad).validate(for: work, validators: validators)
        }
    }
}
