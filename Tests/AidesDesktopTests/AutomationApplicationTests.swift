import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct AutomationApplicationTests {
    @Test func dictionaryRejectsMissingTermsAndConflicts() throws {
        let baseline = """
            <dictionary xmlns:xi="http://www.w3.org/2001/XInclude">
            <xi:include href="file:///System/Library/ScriptingDefinitions/CocoaStandard.sdef" />
            <suite><class code="tmpl"/><property code="ID  "/><property code="pTxt"/><property code="pDbo"/>
            <command name="export" code="Pgstexpo"/><enumerator code="Ppdf"/></suite></dictionary>
            """
        let dictionary = try AutomationDictionary(Data(baseline.utf8), target: .pages)
        #expect(dictionary.supports("export", for: .pages))
        #expect(!dictionary.supports("section", for: .pages))
        for value in [
            baseline.replacingOccurrences(of: "pDbo", with: "xxxx"),
            baseline.replacingOccurrences(of: "file:///", with: "https://"),
            baseline.replacingOccurrences(of: "</suite>", with: "<command name=\"export\" code=\"badcode!\"/></suite>"),
            "<dictionary/>"
        ] {
            #expect(throws: AppleFailure.unsupported) { try AutomationDictionary(Data(value.utf8), target: .pages) }
        }
        #expect(throws: AppleFailure.unsupported) { try AutomationDictionary(Data(baseline.utf8), target: .notes) }
    }

    @Test func rejectsWrongIdentityAndUnsignedApplication() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".app")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(throws: AppleFailure.unsupported) {
            try AutomationApplication(.pages, identifier: "com.apple.Pages", url: url, discovery: false)
        }
        #expect(throws: AppleFailure.unsupported) {
            try AutomationApplication(.notes, identifier: "com.apple.Pages", url: url, discovery: true)
        }
    }
}
