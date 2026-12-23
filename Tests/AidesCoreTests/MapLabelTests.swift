import AidesCore
import Foundation
import Testing

struct MapLabelTests {
    @Test func onlyDedicatedMapControlsUseTheseLabels() throws {
        let page = try JSONDecoder().decode(ComponentJSON.self, from:Data(#"""
        {"presentationVersion":4,"title":"Map","layout":[{"type":"map","title":"Map"}],
         "state":{"query":""},"actions":[{"id":"search","operation":"search","input":{"query":"$state.query"}}]}
        """#.utf8))
        try NativePresentation.validate(page)
        let other = ComponentJSON.object(["presentationVersion":.number(4),"title":.string("Other"),
                                          "layout":.array([.object(["type":.string("text"),"text":.string("Other")])])])
        for suffix in ["search","geocode","query","from","to","walking","driving","route",
                       "latitude","longitude","select","center","choose","clear"] {
            let key = "ui.maps." + suffix
            let valid = ComponentMessages(["en":.object([key:.string("Label")])])
            try valid.validate(pages:[page])
            let invalid = ComponentMessages(["en":.object([key:.string("{value}")])])
            #expect(throws:(any Error).self) { try invalid.validate(pages:[page]) }
            try invalid.validate(pages:[other])
        }
        for suffix in ["locate","open","approval"] {
            let custom = ComponentMessages(["en":.object(["ui.maps." + suffix:.string("{value}")])])
            try custom.validate(pages:[page])
        }
    }
}
