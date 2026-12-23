import AidesCore
import Foundation
import Testing

struct ConnectorLabelTests {
    @Test func onlyModernSetupUsesFieldLabelsAndNeverOptionValues() throws {
        var files = [
            "component.json": Data(#"""
                {"minAidesVersion":"0.7.0","connectors":[{"id":"custom","entry":"connector/custom.json"}],
                 "views":[{"id":"demo","entry":"views/demo.json"}]}
                """#.utf8),
            "connector/custom.json": Data(#"""
                {"configuration":{"type":"object","properties":{"field":{
                    "type":"string","title":"@l10n:field.name","description":"@l10n:field.help",
                    "default":"@l10n:literal","enum":["@l10n:literal"]}}}}
                """#.utf8),
            "views/demo.json": Data(#"""
                {"presentationVersion":3,"title":"Demo","layout":[{"type":"text","text":"Demo"}]}
                """#.utf8),
            "locales/en.json": Data(#"{"field.name":"Choose","field.help":"Help"}"#.utf8)
        ]
        _ = try ComponentMessages.preflight(files)
        files["locales/en.json"] = Data(#"{"field.name":"Only title"}"#.utf8)
        #expect(throws: (any Error).self) { try ComponentMessages.preflight(files) }
        files["locales/en.json"] = Data(#"{"field.name":"{value}","field.help":"Help"}"#.utf8)
        #expect(throws: (any Error).self) { try ComponentMessages.preflight(files) }
        files["locales/en.json"] = nil
        files["views/demo.json"] = Data(#"""
            {"presentationVersion":2,"title":"Demo","layout":[{"type":"text","text":"Demo"}]}
            """#.utf8)
        _ = try ComponentMessages.preflight(files)
    }
}
