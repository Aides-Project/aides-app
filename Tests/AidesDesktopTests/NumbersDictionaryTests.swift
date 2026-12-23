import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct NumbersDictionaryTests {
    @Test func partialDictionariesOnlyOfferSupportedOperations() throws {
        func dictionary(valueAccess: String, addRow: String = "NMTbARab") throws -> AutomationDictionary {
            let xml = """
                <dictionary xmlns:xi="http://www.w3.org/2001/XInclude">
                <xi:include href="file:///System/Library/ScriptingDefinitions/CocoaStandard.sdef" />
                <suite>
                <class code="NmSh"/><class code="NmTb"/><class code="NmCl"/><class code="NMRw"/>
                <property code="NMCv" access="\(valueAccess)"/><property code="NMCf" access="r"/>
                <property code="NMfv" access="r"/><property code="ID  "/><property code="NMad"/>
                <property code="NmFr"/><property code="NmHC"/><property code="NmHr"/><property code="NmTr"/>
                <property code="NmTc"/><property code="NMTf"/><property code="pnam"/><property code="pwpt"/>
                <command name="add row above" code="\(addRow)"/><command name="add row below" code="NMTbARaf"/>
                <command name="remove" code="NmTbDLT "/><command name="sort" code="NmTbSORT"/>
                <command name="export" code="Nmstexpo"/><enumerator code="Npdf"/>
                </suite></dictionary>
                """
            return try AutomationDictionary(Data(xml.utf8), target: .numbers)
        }
        let readOnly = try dictionary(valueAccess: "r")
        #expect(readOnly.supports("inspect", for: .numbers))
        for operation in ["cells", "formula", "sort", "export", "templates", "format", "columns"] {
            #expect(!readOnly.supports(operation, for: .numbers))
        }
        let incomplete = try dictionary(valueAccess: "rw", addRow: "unusable")
        #expect(incomplete.supports("formula", for: .numbers))
        #expect(!incomplete.supports("rows", for: .numbers))
        #expect(readOnly.supports("rows", for: .numbers))
    }
}
