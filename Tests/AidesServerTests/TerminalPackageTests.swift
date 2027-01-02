import Foundation
import AidesCore
@testable import AidesExecution
import Testing
@testable import AidesServer

/// Consume the final archive from a separate checkout. Ordinary app builds and
/// tests require neither the component repository nor any network access.
struct TerminalPackageTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TERMINAL_ZIP"] != nil))
    func localArchiveAndExplicitApproval() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_TERMINAL_ZIP"])
        try await exerciseView(path)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_LEGACY_TERMINAL_ZIP"] != nil))
    func legacyArchiveWithoutChatSummary() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_LEGACY_TERMINAL_ZIP"])
        try await exerciseView(path, legacy: true)
    }

    private func exerciseView(_ path: String, legacy: Bool = false) async throws {
        let root = URL(fileURLWithPath:"/private/tmp/aides-package-" + UUID().uuidString)
        let folder = root.appending(path:"input")
        try FileManager.default.createDirectory(at:folder, withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:root) }
        let files = ["Draft.txt","Notes.md",".hidden"]
        for name in files { try Data("private fixture".utf8).write(to:folder.appending(path:name)) }
        let host = try Host(environment:["AIDES_DATA_DIR":root.appending(path:"workspace").path])
        let service = try await AidesService(host:host)
        let registry = ComponentRegistry(workspace:host.directory)
        let paired = PairedDevice(name:"Local")
        let other = PairedDevice(name:"Other")
        let area = Area(name:"Test",icon:.book,sortOrder:0)
        let source = try ComponentArchive.unpack(Data(contentsOf:URL(fileURLWithPath:path)))
        let page = try await service.store.update { state in
            state.app.devices += [paired,other]
            state.app.areas.append(area)
            try registry.install(source,state:&state)
            let installation = try #require(state.installed?.keys.first)
            let token = UUID()
            try JSONEncoder().encode(["path":folder.path]).write(to:registry.data.appending(path:token.uuidString+".directory"))
            try state.saveBinding(.object([
                "installation":.string(installation),"area":.id(area.id),"directoryToken":.id(token),
                "kind":.string("connector"),"entry":.string("folder"),"operations":.array([.string("location"),.string("entries")])
            ]),registry:registry)
            let connector = try #require(state.bindings?.first)
            try state.saveBinding(.object([
                "installation":.string(installation),"area":.id(area.id),"connector":.id(connector.id),
                "kind":.string("view"),"entry":.string("inspect")
            ]),registry:registry)
            return try #require(state.bindings?.first(where:{ $0.kind == .view }))
        }
        let snapshot = await service.store.snapshot()
        let presentation = snapshot.installed?[page.component]?.definition(page)?["presentationVersion"] ?? .int(2)
        let chat = snapshot.installed?[page.component]?.definition(page)?["chat"] != nil
        if legacy { #expect(!chat) }
        let capabilities: CJ = chat ? HostCapability.advertisement : .object([:])
        func action(_ operation: String) async throws -> UUID {
            let id = UUID()
            let result = try await service.invokePage(.object([
                "hostCapabilities":capabilities,"presentationVersion":presentation,"action":.string("invoke"),"area":.id(area.id),"binding":.id(page.id),
                "requestID":.id(id),"version":.int(page.version),"operation":.string(operation),
                "readOnly":.bool(false),"input":.object([:])
            ]),device:paired.id)
            #expect(result["status"] == .string("waiting"))
            #expect(result["approval"] == .id(id))
            let summary = try #require(result["summary"]?.stringValue)
            let review = try #require(result["review"])
            #expect(review["operation"] == .string(operation))
            #expect(review["arguments"] == .string("{}"))
            let waiting = try await service.invokePage(.object([
                "hostCapabilities":capabilities,"presentationVersion":presentation,"action":.string("approve"),
                "area":.id(area.id),"binding":.id(page.id),"approval":.id(id),"version":.int(page.version),
                "inspect":.bool(true)
            ]),device:paired.id)
            #expect(waiting["review"] == review)
            #expect(summary.contains(operation == "location" ? "/bin/pwd -P" : "/bin/ls -1"))
            let displayed = try #require(summary.split(separator:"\n").first { $0.hasSuffix("/input") })
            let directory = URL(fileURLWithPath:String(displayed))
            #expect(try ComponentAdapterHost.directoryID(directory) == ComponentAdapterHost.directoryID(folder))
            return id
        }
        func approve(_ id:UUID, _ allow:Bool, _ device:UUID) async throws -> CJ {
            try await service.invokePage(.object([
                "hostCapabilities":capabilities,"presentationVersion":presentation,"action":.string("approve"),"area":.id(area.id),"binding":.id(page.id),
                "approval":.id(id),"version":.int(page.version),"allow":.bool(allow)
            ]),device:device)
        }
        if presentation == .int(3) {
            let gateway = OperationGateway(registry:registry)
            let old: [String:CJ] = ["presentationVersion":.int(2),"action":.string("page"),
                "area":.id(area.id),"binding":.id(page.id),"version":.int(page.version)]
            await #expect(throws:(any Error).self) {
                try await gateway.manage(.object(old),device:paired.id,service:service)
            }
            let localCatalog = try await gateway.manage(.object(["action":.string("catalog"),"localeCapability":.int(3),
                "area":.id(area.id)]),device:paired.id,service:service)
            let tables = try #require(localCatalog["installations"]?.list.first?["locales"]?.objectValue)
            #expect(tables["zh-Hans"]?["inspect.showPath"] == .string("显示文件夹路径"))
            let current = old.merging(["presentationVersion":presentation]) { _,new in new }
            if chat {
                let item = try #require(localCatalog["installations"]?.list.first)
                #expect(item["upgradeClient"] == .bool(true))
                await #expect(throws:(any Error).self) {
                    try await gateway.manage(.object(current),device:paired.id,service:service)
                }
            }
            let loaded = try await gateway.manage(.object(current.merging(["hostCapabilities":capabilities]) { _,new in new }),
                                                   device:paired.id,service:service)
            #expect(loaded["page"]?["title"] == .string("@l10n:inspect.title"))
            #expect(loaded["locales"] == nil)
            try ComponentMessages(tables).validate(pages:[try #require(loaded["page"])])
        }
        let refused = try await action("entries")
        if presentation == .int(3) {
            await #expect(throws:(any Error).self) {
                try await service.invokePage(.object(["presentationVersion":.int(2),"action":.string("approve"),
                    "area":.id(area.id),"binding":.id(page.id),"version":.int(page.version),
                    "approval":.id(refused),"allow":.bool(true)]),device:paired.id)
            }
        }
        #expect(try await approve(refused,false,paired.id)["status"] == .string("denied"))
        let pwd = try await action("location")
        await #expect(throws:(any Error).self) { try await approve(pwd,true,other.id) }
        let result = try await approve(pwd,true,paired.id)
        #expect(result["data"]?["exitCode"]?.intValue == 0)
        #expect(result["data"]?["output"]?.stringValue?.trimmingCharacters(in:.newlines) == folder.path)
        await #expect(throws:(any Error).self) { try await approve(pwd,true,paired.id) }
        let entries = try await action("entries")
        let listing = try await approve(entries,true,paired.id)
        #expect(listing["data"]?["output"]?.stringValue == "Draft.txt\nNotes.md\n")
        let pending = try await action("location")
        let moved = root.appending(path:"original")
        try FileManager.default.moveItem(at:folder,to:moved)
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false)
        await #expect(throws:(any Error).self) { try await approve(pending,true,paired.id) }
        _ = try await service.store.update { state in
            try OperationGateway(registry:registry).apply(.init(state.contextRevision ?? 0,.uninstall(page.component,[area.id])),
                                                           device:paired.id,state:&state)
        }
        await #expect(throws:(any Error).self) { try await action("location") }
        #expect(await service.store.snapshot().installed?.isEmpty == true)
        for name in files { #expect(try Data(contentsOf:moved.appending(path:name)) == Data("private fixture".utf8)) }
    }
}

extension TerminalPackageTests {
    /// Exercise the actual CLI adapter and review handoff with a synthetic model.
    /// A view grant permits navigation, never command replay or an output field.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TERMINAL_ZIP"] != nil),
          arguments: ["location", "entries"])
    func approvedStatusOnly(_ operation: String) async throws {
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_TERMINAL_ZIP"])
        let archive = try ComponentArchive.unpack(Data(contentsOf: URL(fileURLWithPath: path)))
        let f = try await OperationFixture()
        defer { f.cleanup() }
        if operation == "entries" {
            let filler = String(repeating: "test.", count: 20)
            for name in ["$(echo file)", "api-token.txt"] + (0..<48).map({ "z-\($0)-" + filler }) {
                try Data().write(to: f.folder.appending(path:name))
            }
        }
        let service = f.service
        let registry = ComponentRegistry(workspace: service.host.directory)
        let area = try #require(f.chat.areaID)
        let (connector, view, declaresCard) = try await service.store.update { state -> (UUID, UUID, Bool) in
            try registry.install(archive, state: &state)
            let package = try #require(state.installed?.values.first)
            state.components.areaMembers = [area:[package.storageKey]]
            let key = CJ.string(package.storageKey)
            let token = UUID()
            try LocalImport.makeDirectory(registry.data)
            try JSONEncoder().encode(["path":f.folder.resolvingSymlinksInPath().path])
                .write(to:registry.data.appending(path:token.uuidString+".directory"))
            try state.saveBinding(.object(["installation":key, "area":.id(area), "entry":.string("folder"),
                "kind":.string("connector"), "directoryToken":.id(token), "eligible":.bool(true),
                "operations":.array([.string(operation)])]), registry:registry)
            let connector = try #require(state.bindings?.last?.id)
            try state.saveBinding(.object(["installation":key, "area":.id(area), "entry":.string("inspect"),
                "kind":.string("view"), "connector":.id(connector)]), registry:registry)
            let view = try #require(state.bindings?.last)
            return (connector, view.id, package.definition(view)?["chat"] != nil)
        }
        let latest: @Sendable () async -> ServerState = { await service.store.snapshot() }
        var choice = TurnSelection(revision: await latest().contextRevision ?? 0)
        choice.lookup = true
        choice.modelID = f.model.id
        choice.approved = [connector]
        let input = NewMessage(text: operation == "entries" ? "List visible entries" : "显示文件夹路径",
            modelID:f.model.id, approveCloud:false, cloudPreferenceRevision:nil, computerObservation:nil,
            attachments:nil, toolkitResourceID:nil, toolkitMailAccountID:nil, selection:choice)
        _ = try await service.message(in:f.chat.id, input:input, deviceID:f.owner)
        func turn(_ claim: ClaimedReply, recovering: Bool) async throws -> TurnSession {
            let state = await latest()
            let request = try #require(state.context.requests[claim.run.id])
            let context = try ChatContextPreparation.prepare(work:claim.run, model:f.model, snapshot:state)
            return try await TurnSession(request, latest:latest, work:claim.run, model:f.model, registry:registry,
                base:context, recovering:recovering, componentStore:service.store, componentHost:service.host)
        }
        let claim = try #require(try await service.store.claimQueuedReply())
        let task = claim.run.id
        var session = try await turn(claim, recovering:false)
        let prompt = try session.plan(.lookup, model:f.model).input.reviewableText()
        let op = try #require(session.catalog.operations.first { $0.binding.id == connector && $0.id == operation })
        let range = try #require(prompt.range(of:op.handle + "-[0-9A-Fa-f]{8}", options:.regularExpression))
        let command = #"{"requests":[{"op":"invoke_operation","handle":"\#(prompt[range])","input":{}}]}"#
        await #expect(throws:ApprovalWait.self) { try await session.evaluate(command, latest:latest) }
        #expect(await latest().context.chatCards[task] == nil)
        let detail = try await service.operationDetails(task, device:f.owner)
        let row = try #require(detail.componentReview)
        let decision = OperationDecision(id:try row.identifier("operationID"), fingerprint:try row.field("digest"),
            sequence:try #require(detail.sequence), approve:true)
        _ = try await service.decide(task, input:decision, device:f.owner)
        let retry = try #require(try await service.store.claimQueuedReply())
        var resumed = try await turn(retry, recovering:true)
        try await resumed.continueActions(latest:latest)
        let plan = try resumed.plan(.reply, model:f.model)
        let text = try plan.input.reviewableText()
        #expect(text.contains("exitCode") && !text.contains(f.folder.path) && !text.contains("check.sh"))
        let gateway = ModelGateway(host:service.host, store:service.store, chatGPT:service.chatGPT,
            localModels:service.localModels, client:ModelClient())
        let answer = try await gateway.invoke(DispatchPolicy(claim:retry, model:f.model, plan:plan, registry:registry))
        try await service.store.update { state in
            try state.completeReply(retry, model:f.model, result:answer, trace:plan.trace)
        }
        let display = CommandDisplayRequest(chatID:f.chat.id, operationID:nil, purpose:.display)
        let result = try #require(try await service.commandDisplays(task, request:display, device:f.owner).first)
        #expect(result.exitCode == 0 && result.redacted && result.standardError == "")
        if operation == "entries" {
            #expect(result.program == .entries && result.output.contains("$(echo file)"))
            #expect(result.truncated && result.output.utf8.count <= CommandSnippet.maximum)
            #expect(!result.output.contains("api-token.txt"))
        } else {
            #expect(result.program == .physicalLocation && result.output.isEmpty)
        }
        let state = await latest()
        let message = try #require(state.app.chats.first?.messages.first { $0.id == task })
        let projection = state.projectChatCards(message, device:f.owner)
        let ids = projection.presentation?.blocks.compactMap(\.componentChatID) ?? []
        #expect(ids.count == (declaresCard ? 1 : 0))
        #expect(try state.workspaceRows()["cards:" + task.uuidString] == nil)
        guard declaresCard else { return }
        let id = try #require(ids.first)
        let card = try state.chatCard(task:task, id:id, device:f.owner)
        #expect(card.operation == operation && card.page == view && card.action == nil)
        let labels = try state.chatCardLabels(task:task, id:id, device:f.owner)
        #expect(labels["columns"]?["exitCode"]?["label"] == .string("@l10n:inspect.exitCode"))
        #expect(labels["locales"]?["zh-Hans"]?["inspect.exitCode"] == .string("退出码"))
        #expect(labels["locales"]?["en"]?["inspect.exitCode"] == .string("Exit code"))
        #expect(card.rows == [["exitCode":.int(0)]] && card.expires != nil)
        #expect(try state.chatCardDestination(task:task, id:id, device:f.owner, index:0) == .object(["view":.id(view)]))
        #expect(throws:(any Error).self) { try state.chatCard(task:task, id:id, device:f.peer) }
        var expired = state
        expired.pruneChatCards(now:.distantFuture)
        #expect(throws:(any Error).self) { try expired.chatCard(task:task, id:id, device:f.owner) }
        try await service.store.update { $0.detach([connector]) }
        let revoked = await latest()
        #expect(throws:(any Error).self) { try revoked.chatCardDestination(task:task, id:id, device:f.owner, index:0) }
    }
}
