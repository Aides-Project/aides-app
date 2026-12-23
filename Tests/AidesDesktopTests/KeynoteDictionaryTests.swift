import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct KeynoteDictionaryTests {
    private func dictionary(readOnly: Set<String> = [], absent: Set<String> = []) throws -> AutomationDictionary {
        let fields = ["ID  ", "pnam", "pwpt", "aupy", "Plng", "Kndt", "smas", "Kbsh", "Ktsh", "ksnt",
                      "pDTx", "sdti", "sdbi", "Kskp", "sitw", "sith", "sipo", "file", "KSdN", "crsl",
                      "NmTr", "NmTc", "NmHr", "NmHC", "NMCv", "NMCT", "KxRC", "Kxps", "Kxpw", "Kxif"]
        let codes = ["KnSd", "Knth", "KnMs", "imag", "NmTb", "shct", "NMRw", "NmCl", "ctxt", "KCdt", "KCct",
                     "KCcn", "KCrn", "KCgb", "KCgr", "pie2", "lin2", "vbr2", "kfro", "kfil", "exft", "expr",
                     "Kpdf", "Kpwi", "Kppt", "Kimg", "Kifp"]
        let commands = ["start": "KnstplaY", "show next": "KntcsteF", "show previous": "KntcsteB",
                        "stop": "KnststoP", "add chart": "KntcAddc", "export": "Knstexpo"]
        var xml = """
            <dictionary xmlns:xi="http://www.w3.org/2001/XInclude">
            <xi:include href="file:///System/Library/ScriptingDefinitions/CocoaStandard.sdef" /><suite>
            """
        for field in fields where !absent.contains(field) {
            xml += "<property code='\(field)' access='\(readOnly.contains(field) ? "r" : "rw")'/>"
        }
        for code in codes where !absent.contains(code) { xml += "<enumerator code='\(code)'/>" }
        for (name, code) in commands where !absent.contains(code) { xml += "<command name='\(name)' code='\(code)'/>" }
        return try AutomationDictionary(Data((xml + "</suite></dictionary>").utf8), target: .keynote)
    }

    @Test func gateExactKeynoteCapabilitiesBeforeOpeningAnyDocument() throws {
        let all = try dictionary()
        for route in AppleRoute.all where route.profile == "apple.keynote" {
            #expect(all.supports(route.operation, for: .keynote))
        }
        let restricted = try dictionary(readOnly: ["ksnt", "smas", "pDTx", "NMCv"])
        #expect(restricted.supports("inspect", for: .keynote))
        for operation in ["create", "notes", "layout", "addslide", "text", "table"] {
            #expect(!restricted.supports(operation, for: .keynote))
        }
        for (operation, term) in [("present", "kfro"), ("next", "KntcsteF"), ("previous", "crsl"),
                                  ("stop", "KnststoP"), ("export", "Kpwi"), ("export", "Kxps"),
                                  ("export", "Kifp"), ("chart", "KCdt"), ("image", "sipo"), ("open", "aupy")] {
            let partial = try dictionary(absent: [term])
            #expect(!partial.supports(operation, for: .keynote))
            #expect(partial.supports("templates", for: .keynote))
        }
    }
}
