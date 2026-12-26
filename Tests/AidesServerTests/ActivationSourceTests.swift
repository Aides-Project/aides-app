#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct ActivationSourceTests {
    @Test(arguments: [true, false])
    func firstStageAndPeerSelection(directory: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await f.registerResourceHost()
        let area = try #require(f.project.areaID)
        let registry = ComponentRegistry(workspace:f.service.host.directory,testImports:true)
        let gateway = OperationGateway(registry:registry)
        let manifest = #"""
        {"id":"demo","name":"Demo","schemaVersion":1,"minAidesVersion":"0.8.0","version":"1.0.0",
        "connectors":[{"id":"source","name":"Source","entry":"connector/source.json"}]}
        """#
        let execution = directory ?
            #"{"adapter":"host","capability":"command","action":"status","profile":{"id":"git"},"version":1}"# :
            #"{"adapter":"host","capability":"file","action":"list","version":1}"#
        let name = directory ? "status" : "list"
        let resource = directory ? "repository" : "file"
        let connector = #"""
        {"resources":[{"id":"\#(resource)","type":"directory"}],"operations":[
            {"id":"\#(name)","name":"Test","effects":["read"],"availability":["view"],
             "resources":["\#(resource)"],"input":{"type":"object","additionalProperties":true},
             "output":{"type":"object","additionalProperties":true},"execution":\#(execution)}]}
        """#
        let archive = LocalImport(source:"test",files:["component.json":Data(manifest.utf8),
            "connector/source.json":Data(connector.utf8)])
        try await f.service.store.update { state in
            try registry.install(archive,state:&state)
            state.contextRevision = 0
        }
        let start = await f.service.store.snapshot()
        let package = try #require(start.installed?.values.first)
        let workspace = try #require(start.workspaceID)
        let identity = try #require(package.installation)
        let generation = try #require(package.generation)
        let base: [String:CJ] = [
            "activationVersion":.int(1),"hostCapabilities":HostCapability.advertisement,
            "workspaceID":.id(workspace),"area":.id(area),"installation":.id(identity),
            "generation":.id(generation),"version":.string(package.manifest.version),
            "presentationVersions":.array(NativePresentation.supported.map(CJ.int))
        ]
        func call(_ action: String, revision: Int, intent: CJ, digest: CJ? = nil, device: UUID? = nil) async throws -> CJ {
            var fields = base
            fields["action"] = .string(action)
            fields["intent"] = intent
            fields["revision"] = .int(revision)
            if let digest {
                fields["digest"] = digest
                fields["requestID"] = .id(UUID())
            }
            return try await gateway.manage(.object(fields),device:device ?? f.peer,service:f.service)
        }
        let first = try await call("activationPreview", revision:0, intent:.object([:]))
        #expect(first["entries"]?.list.first?["status"] == .string("needsChoice"))
        let joined = try await call("activate",revision:0,intent:.object([:]),digest:first["digest"])
        #expect(joined["bindings"] == .array([]))
        #expect(joined["pending"]?.list.count == 1)
        let joinedRevision = try #require(joined["revision"]?.intValue)
        let member = await f.service.store.snapshot()
        #expect(member.componentMembership[area] == [identity.uuidString])
        #expect(member.components.settings.isEmpty)
        var selection: [String:CJ] = [
            "area":.id(area),"installation":.id(identity),"target":.id(f.owner),"entry":.string("source"),
            "op":.string("start"),"purpose":.string(directory ? "directory" : "source")
        ]
        if !directory {
            selection["resource"] = .string(resource)
            selection["actions"] = .array([.string("read")])
            selection["folder"] = .bool(false)
        }
        let ops = CJ.array([.string(name)])
        func intent(for ticket: UUID) -> CJ {
            var source: [String:CJ] = [
                "kind":.string("connector"),"entry":.string("source"),"area":.id(area),
                "installation":.id(identity),"enabled":.bool(true),"operations":ops,
                "resources":.array([.string(resource)]),"projects":.array([]),"eligible":.bool(false)
            ]
            if directory { source["directoryToken"] = .id(ticket) }
            else { source["fileTokens"] = .object(["source":.id(ticket)]) }
            return .object(["sources":.object(["source":.object(source)]),"operations":.object(["source":ops])])
        }
        let target = directory ? f.folder : f.folder.appending(path:"check.sh")
        let cancelled = try await f.chooseResource(selection).identifier("id")
        _ = try await f.selectResource(cancelled,target)
        let preview = try await call("activationPreview",revision:joinedRevision,intent:intent(for:cancelled))
        #expect(preview["entries"]?.list.first?["status"] == .string("ready"))
        let rendered = String(decoding:try JSONEncoder().encode(preview),as:UTF8.self)
        #expect(!rendered.contains(cancelled.uuidString) && !rendered.contains(f.root.path))
        let before = await f.service.store.snapshot()
        #expect(before.context.resourceChoices[cancelled] != nil)
        #expect(before.bindings?.isEmpty != false)
        _ = try await f.chooseResource(["op":.string("cancel"),"id":.id(cancelled)])
        await #expect(throws:(any Error).self) {
            try await call("activate",revision:joinedRevision,intent:intent(for:cancelled),digest:preview["digest"])
        }
        let after = await f.service.store.snapshot()
        #expect(after.contextRevision == joinedRevision && after.components.settings.isEmpty)
        #expect(after.componentMembership[area] == [identity.uuidString])
        let ticket = try await f.chooseResource(selection).identifier("id")
        _ = try await f.selectResource(ticket,target)
        let selected = intent(for:ticket)
        await #expect(throws:(any Error).self) {
            try await call("activationPreview",revision:joinedRevision,intent:selected,device:f.owner)
        }
        let ready = try await call("activationPreview",revision:joinedRevision,intent:selected)
        let result = try await call("activate",revision:joinedRevision,intent:selected,digest:ready["digest"])
        #expect(result["pending"] == .array([]))
        let saved = await f.service.store.snapshot()
        let binding = try #require(saved.bindings?.first)
        let settings = try #require(saved.components.settings[binding.id])
        #expect(saved.context.resourceChoices[ticket] == nil)
        #expect(saved.components.receipts.isEmpty && saved.components.rules.isEmpty)
        #expect(settings["operations"] == ops)
        if directory {
            #expect(settings["directoryTarget"] == .id(f.owner))
        } else {
            let grant = try #require(try HostFileSelection.grants(settings)["source"])
            #expect(grant.binding == binding.id && grant.target == f.owner && grant.actions == ["read"])
            try Data("changed".utf8).write(to:target, options:.atomic)
            #expect(throws:(any Error).self) { try saved.verifyActivationSource(binding) }
        }
        var revoked = saved
        revoked.devices?.profiles.removeAll { $0.id == f.owner }
        #expect(throws:(any Error).self) { try revoked.verifyActivationSource(binding) }
    }

    @Test func appleSelectionIsBoundToDeviceRevisionAndReviewedScope() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let fixture = try await AppleSourceFixture(f)
        var state = await f.service.store.snapshot()
        let package = try #require(state.installed?[fixture.instance.uuidString])
        let definition = try #require(package.definitions?["connector/source.json"])
        var scope = fixture.scope
        scope["projects"] = .array([])
        scope["eligible"] = .bool(false)
        let choice = try fixture.choose(scope,state:&state)
        scope["appleTicket"] = .id(choice.invocation.id)
        func request(_ source: [String:CJ]) -> CJ {
            .object(["area":.id(fixture.area),"installation":.id(fixture.instance),
                     "intent":.object(["sources":.object(["source":.object(source)])])])
        }
        func preview(_ state: ServerState, _ raw: [String:CJ], from actor: UUID) throws -> CJ? {
            try state.activationSource(request(raw),device:actor,package:package,entry:"source",
                                       definition:definition,existing:nil,operations:["list"])
        }
        let ready = try preview(state,scope,from:f.peer)
        #expect(ready?["operations"] == .array([.string("list")]))
        #expect(state.context.appleChoices.count == 1)
        #expect(throws:(any Error).self) { try preview(state,scope,from:f.owner) }
        var stale = state
        stale.contextRevision = 99
        #expect(throws:(any Error).self) { try preview(stale,scope,from:f.peer) }
        stale = state
        stale.revokeResourceChoices(for:f.owner)
        #expect(throws:(any Error).self) { try preview(stale,scope,from:f.peer) }
        for (key,value) in ["appleCloud":CJ.bool(true),"eligible":.bool(true),"area":.id(UUID()),
                            "appleTicket":.id(UUID()),"fileGrants":.object([:]),"slots":.object([:])] {
            var changed = scope
            changed[key] = value
            #expect(throws:(any Error).self) { try preview(state,changed,from:f.peer) }
        }
        var confirmation = request(scope).objectValue ?? [:]
        confirmation["action"] = .string("activate")
        let snapshot = state
        let offline = CJ.object(confirmation)
        await #expect(throws:(any Error).self) {
            try await OperationGateway(registry:fixture.registry).activationSourceProof(
                offline,state:snapshot,device:f.peer,service:f.service)
        }
        #expect(state.context.appleChoices.count == 1)
        #expect(state.components.settings.isEmpty)
    }

    @Test func mixedLocalEntryAndTerminalWithoutResourceDeclarations() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let fixture = try await AppleSourceFixture(f)
        let state = await f.service.store.snapshot()
        let package = try #require(state.installed?[fixture.instance.uuidString])
        let apple = try #require(package.definitions?["connector/source.json"]?["operations"]?.list.first)
        let cli = CJ.object(["id":.string("pwd"),"execution":.object(["adapter":.string("cli")])])
        let local = CJ.object(["id":.string("items"),"execution":.object(["adapter":.string("storage")])])
        let request = CJ.object(["area":.id(fixture.area)])
        let mixed = try state.activationSource(request,device:f.peer,package:package,entry:"source",
            definition:.object(["operations":.array([apple,local])]),existing:nil,operations:["list","items"])
        #expect(mixed?["status"] == .string("ready"))
        #expect(mixed?["operations"] == .array([.string("items")]))
        #expect(mixed?["pendingOperations"] == .array([.string("list")]))
        let terminal = try state.activationSource(request,device:f.peer,package:package,entry:"source",
            definition:.object(["operations":.array([cli])]),existing:nil,operations:["pwd"])
        #expect(terminal?["status"] == .string("needsChoice"))
        #expect(terminal?["reason"] == .string("directory"))
        #expect(state.components.receipts.isEmpty)
    }
}
#endif
