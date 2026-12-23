#if DEBUG
import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct AccountBusinessTests {
    @Test func inactivePagesAndChatChooserAreScopedAndCredentialFree() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await AccountFixture(root)
        let school = try await f.connect(["subject":.string("private-subject")])
        let personal = try await f.connect()
        let (grant, page) = try await f.bind(school, in:f.area)
        let (_, other) = try await f.bind(personal, in:f.area)
        let owner = try #require(await f.service.store.snapshot().accounts.links[school.id]?.account)
        try await f.service.store.update { $0.accounts.identities[owner]?.name = "University" }
        let gateway = OperationGateway(registry: ComponentRegistry(workspace:f.service.host.directory))
        let chat = Chat(title:"",role:.task,areaID:f.area.id)
        let options = OptionsRequest(chat)
        let initial = try gateway.options(options,device:f.owner.id,in:await f.service.store.snapshot())
        #expect(initial.options().first(where: { $0.id == grant.id })?.label.contains("University") == true)
        _ = try await f.manage("pauseAccount",["workspaceID":.id(school.workspace),"account":.id(owner),
                                               "paused":.bool(true)],as:f.remote.id)
        let state = await f.service.store.snapshot()
        let chooser = try gateway.options(options,device:f.owner.id,in:state)
        #expect(!chooser.options().contains(where: { $0.id == grant.id }))
        let issues = state.unavailableAccountTools(in:chooser.scope)
        #expect(issues.map(\.id) == [grant.id])
        let issue = try #require(issues.first)
        #expect(issue.workspace == school.workspace && issue.connection == school.id && issue.status == .paused)
        #expect(issue.label.contains("University") && issue.label.contains("Same name"))
        let second = try gateway.options(OptionsRequest(Chat(title:"",role:.task,areaID:f.second.id)),
                                         device:f.remote.id,in:state)
        #expect(state.unavailableAccountTools(in:second.scope).isEmpty)
        let catalog = try await f.manage("catalog",["area":.id(f.area.id)])
        #expect(catalog["unavailablePages"]?.list == [.id(page.id)])
        #expect(catalog["accountAccess"]?[school.id.uuidString]?["status"] == .string("paused"))
        #expect(catalog["accountAccess"]?[personal.id.uuidString]?["status"] == .string("active"))
        #expect(catalog["bindings"]?.list.first(where: { $0["id"] == .id(other.id) })?["enabled"] == .bool(true))
        let encoded = try JSONEncoder().encode(catalog) + JSONEncoder().encode(issues)
        for value in ["synthetic-access","private-subject",school.generation.uuidString,owner.uuidString] {
            #expect(encoded.range(of:Data(value.utf8)) == nil)
        }
        var retired = state
        retired.accounts.links[school.id]?.status = .disconnected
        let choice = CJ.object(["id":.id(grant.id),"area":.id(grant.area),"version":.int(grant.version),"enabled":.bool(true)])
        retired.accounts.links[school.id]?.recovery = .object(["row":try .encoding(school),"choices":.array([choice])])
        retired.retireAccount(school.id)
        let removed = try retired.componentCatalog(.object(["area":.id(f.area.id)]))
        #expect(removed["unavailablePages"]?.list == [.id(page.id)])
        #expect(removed["accountAccess"]?[school.id.uuidString]?["status"] == .string("disconnected"))
        #expect(throws: (any Error).self) { try retired.activeBinding(page.id) }
        retired.accounts.links[school.id] = nil
        #expect(try retired.componentCatalog(.object(["area":.id(f.area.id)]))["unavailablePages"]?.list.isEmpty == true)
    }

    @Test func delayedReadAfterPauseAndResumeIsNeverReturned() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await AccountFixture(root)
        let school = try await f.connect()
        let (_, page) = try await f.bind(school,in:f.area)
        let owner = try #require(await f.service.store.snapshot().accounts.links[school.id]?.account)
        let delivery = ComponentDelivery(testHostHandler:{ request in
            _ = try await request.account()
            for paused in [true,false] {
                // The management request must outlive cancellation of the read it pauses.
                _ = try await Task {
                    try await f.manage("pauseAccount", ["workspaceID":.id(school.workspace),
                        "account":.id(owner), "paused":.bool(paused)], as: f.remote.id)
                }.value
            }
            return .object(["ok":.bool(true)])
        })
        await #expect(throws: (any Error).self) { try await f.call(page,"list",using:delivery) }
        let current = try await f.service.store.snapshot().activeBinding(page.id)
        #expect(current.version > page.version)
        #expect(try await f.call(current)["status"] == .string("ok"))
    }

    @Test func unavailablePeerCannotImplicitlySelectPersonalAccount() async throws {
        let f = try await ActionFixture(cloud:false,selected:false)
        defer { f.base.cleanup() }
        let store = f.service.store
        _ = try await f.service.cancelTask(f.request.taskID)
        let disabled = try await store.update { state -> UUID in
            let binding = ComponentBinding(area:f.binding.area,component:f.binding.component,kind:.connector,entry:f.binding.entry)
            var fields = try #require(state.components.settings[f.binding.id]?.objectValue)
            let account = UUID()
            state.components.connections[account] = .object(["installation":.string(f.binding.component),
                "entry":.string(f.binding.entry),"id":.id(account),"name":.string("School"),"origin":.string("https://example.org")])
            fields["connection"] = .id(account)
            try state.bind(binding)
            state.components.settings[binding.id] = .object(fields)
            state.reconcileAccounts()
            state.accounts.links[account]?.status = .reauthorizationRequired
            state.revise()
            return binding.id
        }
        let gateway = OperationGateway(registry:f.registry)
        var selection = TurnSelection(revision:await f.latest().contextRevision ?? 0)
        selection.modelID = f.model.id
        selection.lookup = true
        selection.approved = [disabled]
        await #expect(throws:(any Error).self) { try await f.submit("Check plans",modelID:f.model.id,selection:selection) }
        let claim = try await f.submit("Check plans",modelID:f.model.id)
        let request = try #require(await f.latest().context.requests[claim.run.id])
        await #expect(throws:(any Error).self) {
            try await gateway.invokeAgent(store:store,request:request,binding:f.binding,operation:"list",input:.object([:]))
        }
        _ = try await f.service.cancelTask(request.taskID)
        selection.revision = await f.latest().contextRevision ?? 0
        selection.approved = [f.binding.id]
        let next = try await f.submit("Check plans",modelID:f.model.id,selection:selection)
        let approved = try #require(await f.latest().context.requests[next.run.id])
        let result = try await gateway.invokeAgent(store:store,request:approved,binding:f.binding,operation:"list",input:.object([:]))
        #expect(result["total"] == .int(1))
    }

    @Test func approvalCannotSurviveSuspensionAndAliasIsHumanOnly() async throws {
        let f = try await ActionFixture(cloud:true)
        defer { f.base.cleanup() }
        let state = await f.latest()
        let connection = try #require(state.components.settings[f.binding.id]?["connection"]?.uuid)
        let owner = try #require(state.accounts.links[connection]?.account)
        try await f.service.store.update { $0.accounts.identities[owner]?.name = "Confidential University" }
        var session = try await f.turn()
        let prompt = try session.plan(.lookup,model:f.model).input.reviewableText()
        #expect(!prompt.contains("Confidential University"))
        try await f.proposeChange()
        let review = try await f.service.operationDetails(f.request.taskID,device:f.base.owner)
        #expect(review.componentReview?["review"]?["account"]?.text.contains("Confidential University") == true)
        let decision = try await f.review(allow:true)
        try await f.service.store.update { current in
            current.accounts.links[connection]?.paused = true
            try current.stopConnectionWork([connection])
            current.revise()
        }
        await #expect(throws:(any Error).self) {
            try await f.service.decide(f.request.taskID,input:decision,device:f.base.owner)
        }
        #expect(await f.latest().components.datasets[f.data]?.records["rows"]?.count == 1)
    }
}
#endif
