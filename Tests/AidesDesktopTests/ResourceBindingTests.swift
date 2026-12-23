import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct ResourceBindingTests {
    let fixture = ResourceChoiceTests()
    func selected(_ scope: ResourceScope) throws -> ReadyResource {
        try ReadyResource(fixture.row(scope),scope:scope,requester:fixture.client)
    }

    @Test func singleUseReferencesAreScopedToDraftAndDevice() throws {
        let draft = fixture.binding
        let source = ResourceScope(target:fixture.host,binding:draft,purpose:"source",folder:false,actions:["read"])
        let selected = try selected(source)
        var files = ComponentFileChoices()
        files.removed.insert("source")
        files.accept(selected)
        #expect(files.roles == ["source"] && files.removed.isEmpty && files.actions == ["read"])
        let wire = try files.applyRemote(to:draft,host:fixture.host,device:fixture.client)
        #expect(wire["fileTokens"] == .object(["source":.string(fixture.ticket.uuidString)]))
        #expect(!wire.prettyJSON.contains(selected.name))
        for field in ["installation","area","id","version","entry","connection","projects","resources"] {
            #expect(throws:(any Error).self) {
                try files.applyRemote(to:draft.updating(field,nil),host:fixture.host,device:fixture.client)
            }
        }
        #expect(throws:(any Error).self) { try files.applyRemote(to:draft,host:UUID(),device:fixture.client) }
        #expect(throws:(any Error).self) { try files.applyRemote(to:draft,host:fixture.host,device:UUID()) }
        files.actions.insert("delete")
        #expect(throws:(any Error).self) { try files.applyRemote(to:draft,host:fixture.host,device:fixture.client) }
        var mail = BindingDraft(existing:draft)
        mail.selectMailAccount(UUID().uuidString,files:&files)
        #expect(files.remote.isEmpty)
    }

    @Test func remoteGitRequiresVerifiedSelectionAndFreshGrant() throws {
        var draft = BindingDraft(existing:fixture.binding.updating("enabled",.bool(true)))
        let remote = try selected(ResourceScope(target:fixture.host,binding:draft.value))
        draft.changeRepository(revoke:false)
        #expect(!draft.canSaveRepository(selected:false,local:false,remote:remote))
        draft.repositoryAlias = "Repository"
        draft.value = draft.value.updating("operations",.array([.string("summary")]))
        #expect(draft.canSaveRepository(selected:false,local:false,remote:remote))
        #expect(!draft.canSaveRepository(selected:true,local:false,remote:remote))
        #expect(!draft.canSaveRepository(selected:false,local:true,remote:remote))
        draft.value = draft.value.updating("projects",.array([]))
        #expect(!draft.canSaveRepository(selected:false,local:false,remote:remote))
    }

    @Test func cellReferenceDoesNotExposeWorkbookName() throws {
        let draft = fixture.binding
        let cell = ComponentCellMetric(sheet:"Summary",cell:"A2")
        let scope = ResourceScope(target:fixture.host,binding:draft,purpose:"source",folder:false,actions:["metric"],metric:cell)
        let ready = try ReadyResource(fixture.row(scope).updating("name",nil),scope:scope,requester:fixture.client)
        var files = ComponentFileChoices()
        files.accept(ready)
        files.metricSheet = cell.sheet
        files.metricCell = cell.cell
        let wire = try files.applyRemote(to:draft,host:fixture.host,device:fixture.client)
        #expect(wire["sheet"] == nil && wire["cell"] == nil && wire["name"] == nil)
        files.metricCell = "A3"
        #expect(throws:(any Error).self) { try files.applyRemote(to:draft,host:fixture.host,device:fixture.client) }
        let option = ComponentJSON.object(["reuse":.string(fixture.ticket.uuidString),"folder":.bool(false),"name":.string("")])
        #expect(ResourceOption(option,folder:false,metric:true) != nil)
        #expect(ResourceOption(option,folder:false) == nil)
    }

    @Test func distinguishRejectionExpiryLegacyAndOffline() {
        let messages = [404,403,409].map { ResourceNotice.message(ServerError.response(status:$0,message:"hidden")) }
        #expect(Set(messages + [ResourceNotice.message(URLError(.notConnectedToInternet))]).count == 4)
        #expect(!messages.contains("hidden"))
    }
}
