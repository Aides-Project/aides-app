import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct ServiceResourceSelectionTests {
    private func selection(_ id: String = "todoist", profile: String? = nil) throws -> ServiceResourceSelection {
        let operation = ComponentJSON.object(["id":.string("tasks"),"connection":.string(id),
            "resources":.array([.string("target")]), "execution":.object(["adapter":.string("host"),
                "profile":.object(["id":.string(profile ?? id)])])])
        let connector = ComponentJSON.object([
            "connections":.array([.object(["id":.string(id),"origin":.string("https://api.example")])]),
            "resources":.array([.object(["id":.string("target"),"type":.string("resource")])]),
            "operations":.array([operation,operation.updating("id",.string("create")),
                operation.updating("id",.string("local")).updating("connection",nil).updating("resources",nil)])])
        return try #require(ServiceResourceSelection(connector:connector,entry:id,installation:"fixture"))
    }

    private let connection = UUID().uuidString
    private var account: ComponentJSON {
        .object(["id":.string(connection),"installation":.string("fixture"),"entry":.string("todoist"),
            "declaration":.string("todoist"),"origin":.string("https://api.example"),"method":.string("oauth"),
            "serviceOperations":.array([.string("tasks")])])
    }
    private var binding: ComponentJSON {
        .object(["kind":.string("connector"),"installation":.string("fixture"),"entry":.string("todoist"),
            "connection":.string(connection),"operations":.array([.string("tasks"),.string("local")]),
            "resources":.array([.string("123")]),"eligible":.bool(true),
            "dataPurposes":.array([.string("display"),.string("cloudModel")]),
            "resourcePurposes":.object(["123":.array([.string("display")])])])
    }

    @Test func reviewedOperationsBelongToOneAccountAndInstallation() throws {
        let service = try selection()
        #expect(service.accepts(account))
        #expect(service.valid(binding,account:account))
        #expect(service.permitted(account) == ["local","tasks"])
        #expect(service.permitted(nil) == ["local"])
        #expect(!service.valid(binding.updating("operations",.array([.string("create")])),account:account))
        #expect(!service.valid(binding.updating("resources",.array([])),account:account))
        #expect(!service.valid(binding.updating("resources",.array([.string("123"),.string("123")])),account:account))
        for key in ["installation","entry","declaration","origin","id","method","serviceOperations"] {
            #expect(!service.accepts(account.updating(key,nil)))
        }
    }

    @Test func switchingPrincipalsRetainsLocalActionsWithoutCopyingResources() throws {
        let service = try selection()
        var draft = BindingDraft(existing:binding)
        #expect(service.switching(draft.value,to:connection) == draft.value)
        draft.value = service.switching(draft.value,to:UUID().uuidString)
        #expect(draft.value.strings("operations") == ["local"])
        #expect(draft.value.strings("resources").isEmpty)
        #expect(!draft.value.flag("eligible"))
        #expect(draft.value.strings("dataPurposes") == ["display"])
        #expect(draft.value["resourcePurposes"] == .object([:]))
        draft.value = service.switching(draft.value,to:"")
        #expect(service.valid(draft.value,account:nil))
    }

    @Test func signedAndPersonalSelectorsAreNotFreeForm() throws {
        let signed = try selection("demo", profile:"oauth.v2.demo")
        #expect(signed.fixed == "demo")
        #expect(signed.unscopedCreation.isEmpty)
        #expect(!signed.validID("other"))
        let readwise = try selection("readwise")
        #expect(readwise.fixed == "library")
        let zotero = try selection("publiclibrary",profile:"zotero")
        #expect(zotero.validID("groups/42"))
        #expect(!zotero.validID("https://api.zotero.org/users/42"))
        #expect(!zotero.validID("groups/abc"))
    }
}
