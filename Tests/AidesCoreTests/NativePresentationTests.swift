import AidesCore
import Foundation
import Testing

struct NativePresentationTests {
    @Test func capabilityIsExplicitAndCannotBeInferredFromAMessage() throws {
        let legacy = ComponentJSON.object(["title":.string("Legacy")])
        let modern = ComponentJSON.object(["presentationVersion":.number(2)])
        #expect(NativePresentation.accepts(legacy, capability:nil))
        #expect(NativePresentation.accepts(legacy, capability:.number(2)))
        #expect(NativePresentation.accepts(modern, capability:.number(2)))
        for version: ComponentJSON? in [nil,.number(1),.number(3),.string("2"),.bool(true)] {
            #expect(!NativePresentation.accepts(modern,capability:version))
        }
    }

    @Test func unknownAndMalformedDataIsRejectedBeforeRendering() throws {
        func page(_ child:String) throws -> ComponentJSON {
            let input = #"{"presentationVersion":2,"layout":[{"type":"group","children":[\#(child)]}]}"#
            return try JSONDecoder().decode(ComponentJSON.self,from:Data(input.utf8))
        }
        try NativePresentation.validate(page(#"{"type":"stat","fields":["amount"],"columns":{"amount":{"label":"Amount","format":"decimal","scale":2,"signed":true}}}"#))
        for child in [
            #"{"type":"web"}"#, #"{"type":"binding","javascript":true}"#,
            #"{"type":"calendar","createAction":"missing"}"#, #"{"type":"sheet","title":"Empty"}"#,
            #"{"type":"text","documents":true}"#, #"{"type":"result","fields":["value"]}"#,
            #"{"type":"table","fields":["x","x"]}"#,
            #"{"type":"stat","fields":["n"],"columns":{"n":{"label":"N","format":"currency"}}}"#,
            #"{"type":"stat","fields":["n"],"columns":{"n":{"label":"N","format":"decimal","scale":9}}}"#,
            #"{"type":"stat","fields":["n"],"columns":{"n":{"label":"N","format":"dateTime","timeZone":"any"}}}"#,
            #"{"type":"stat","fields":["n"],"columns":{"x":{"label":"X","format":"text"}}}"#
        ] {
            #expect(throws: StorageError.self) { try NativePresentation.validate(page(child)) }
        }
    }
}
