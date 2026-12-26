#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

/// Pass AIDES_Q06_PACKS pointing at old/ and current/ with checksum-paired ZIPs.
/// Each upgrade owns a disposable workspace. No external services are contacted.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["AIDES_Q06_PACKS"] != nil))
struct EcoQ06Tests {
    private typealias Fields = [String:CJ]

    struct Scenario: Sendable, CustomStringConvertible {
        let package: String
        let source: String
        let page: String
        let operation: String
        var apple: String?
        var description: String { source }
    }

    static let cases = [
        Scenario(package:"calendar", source:"googlecalendar", page:"googlecalendar", operation:"events", apple:"applecalendar"),
        Scenario(package:"calendar", source:"outlookcalendar", page:"outlookcalendar", operation:"events", apple:"applecalendar"),
        Scenario(package:"tasks", source:"googletasks", page:"googletasks", operation:"tasks"),
        Scenario(package:"tasks", source:"mstodo", page:"mstodo", operation:"tasks"),
        Scenario(package:"notes", source:"onenote", page:"onenote", operation:"browse", apple:"apple-notes"),
        Scenario(package:"documents", source:"googledocs", page:"googledocs", operation:"read", apple:"applepages"),
        Scenario(package:"spreadsheets", source:"googlesheets", page:"sheets", operation:"catalog", apple:"numbers"),
        Scenario(package:"presentations", source:"googleslides", page:"slides", operation:"outline", apple:"applekeynote"),
        Scenario(package:"photos", source:"immich", page:"immich", operation:"browse", apple:"photos"),
        Scenario(package:"time-tracker", source:"toggl", page:"toggl", operation:"current")
    ]

    private func archive(_ id: String, _ stage: String) throws -> CJ {
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_Q06_PACKS"])
        let root = URL(filePath:path).appending(path:stage)
        let matches = try FileManager.default.contentsOfDirectory(at:root, includingPropertiesForKeys:nil)
            .filter { $0.lastPathComponent.hasPrefix(id + "-") && $0.pathExtension == "zip" }
        try #require(matches.count == 1)
        let file = matches[0], bytes = try Data(contentsOf:file)
        let checksum = try String(contentsOf:file.appendingPathExtension("sha256"), encoding:.utf8)
        try #require(checksum.split(separator:" ").first.map(String.init) == LocalImport.digest(bytes))
        return .string(bytes.base64EncodedString())
    }

    /// Minimal bounded OpenXML containers for byte-preservation checks, not
    /// a test of Office rendering, conversion or edits.
    private func officeCopy(_ name: String) throws -> Data {
        let office = try WorkspaceOffice(profile:name)
        let parts = """
        <Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
        <Override PartName="/\(office.mainPart)" ContentType="\(office.mime).main+xml"/>
        </Types>
        """
        let bytes = try OfficeArchive.store([
            ("[Content_Types].xml",Data(parts.utf8)),("_rels/.rels",Data("<Relationships/>".utf8)),
            (office.mainPart,Data("<root>原稿 📝</root>".utf8))
        ])
        try office.validate(.init(status:200, headers:["content-type":office.mime], body:bytes))
        return bytes
    }

    private func records(_ package: String) throws -> CJ {
        let common: Fields = ["version":.int(1),"title":.string("同名 · Sync")]
        let key: String
        let values: Fields
        switch package {
        case "calendar":
            key = "events"
            values = ["date":.string("2026-03-08"),"time":.string("10:30"),"timeZone":.string("America/Los_Angeles")]
        case "tasks":
            key = "tasks"
            values = ["status":.string("open"),"priority":.string("high"),"due":.string("2026-03-08")]
        case "notes":
            key = "notes"
            values = ["body":.string("原稿 📝"),"tags":.string("sync"),"source":.object([:])]
        default:
            let id = UUID(), operation = UUID()
            let start = CJ.string("2026-03-08T23:45:00Z")
            let event = CJ.object(["action":.string("manual"),"operationId":.id(operation),"at":start])
            let row: CJ = .object(["version":.int(1),"id":.id(id),"slot":.id(id),"project":.string("Sync"),
                "tags":.string("a"),"archived":.bool(false),"timeZone":.string("UTC"),"start":start,
                "end":.string("2026-03-09T00:30:00Z"),"pauses":.array([]),"lastOperation":.id(operation),
                "events":.array([event])])
            return .object(["sessions":.array([row])])
        }
        return .object([key:.array(["idA","idB"].map { id -> CJ in
            var row = common.merging(values) { _,v in v }
            row["id"] = .string(id)
            return .object(row)
        })])
    }

    /// Only the picker response is synthetic. The actual package checks, scope,
    /// ticket consumption, grant and binding generation all use server code.
    private func chooseApple(_ entry: String, scope: Fields, fixture: OperationFixture,
                             registry: ComponentRegistry, old: ComponentBinding? = nil) async throws {
        try await fixture.service.store.update { state in
            let installation = try #require(scope["installation"]?.uuid)
            let item = try #require(state.installed?[installation.uuidString])
            let connector = try #require(item.manifest.connectors?.first { $0.id == entry })
            let operation = try #require(item.definitions?[connector.entry]?["operations"]?.list.first)
            let op = try operation.field("id")
            var raw = scope
            raw["kind"] = .string("connector")
            raw["entry"] = .string(entry)
            raw["enabled"] = .bool(true)
            raw["projects"] = .array([])
            raw["operations"] = .array([.string(op)])
            if let old { raw["id"] = .id(old.id); raw["version"] = .int(old.version) }
            let select = CJ.object(["workspaceID":.id(try #require(state.workspaceID)),
                "revision":.int(state.contextRevision ?? 0),"target":.id(fixture.owner),
                "generation":.id(try #require(item.generation)),"hostCapabilities":HostCapability.advertisement,
                "scope":.object(raw)])
            var choice = try AppleSourceChoice(select, from:fixture.peer, in:state, registry:registry)
            choice.finish(.init(value:.object(["label":.string("Sync"),"resourceID":.string("opaque-q06")])))
            state.context.appleChoices[choice.invocation.id] = choice
            raw["appleTicket"] = .id(choice.invocation.id)
            try state.editContext(state.contextRevision ?? 0, device:fixture.peer)
            let id = try state.saveBinding(.object(raw), registry:registry, device:fixture.peer)
            let binding = try state.activeBinding(id)
            let settings = try #require(state.components.settings[id])
            let live = try AppleHost.selection(operation, caller:"view", binding:binding, settings:settings, state:state)
            #expect(live.device == fixture.owner && live.resource == "opaque-q06")
            #expect(settings["apple"]?["cloud"] == .bool(false))
            #expect(state.context.appleChoices[choice.invocation.id] == nil)
        }
    }

    @Test(arguments: cases)
    func installUpgradeDisconnectRollback(_ scenario: Scenario) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let store = f.service.store
        let registry = ComponentRegistry(workspace:f.service.host.directory, testImports:true)
        let gateway = OperationGateway(registry:registry)
        let area = try #require(f.project.areaID)
        let workspace = try #require(await store.snapshot().workspaceID)
        var register = DeviceCall(.register, workspace:workspace)
        register.profile = DeviceProfile(f.owner, alias:"Mac", enabled:true)
        register.localProof = try f.service.host.createDesktopProof(workspace:workspace, device:f.owner)
        let registrationResult = try await f.service.deviceCall(register, device:f.owner)
        try #require(registrationResult.board.host == f.owner)
        @discardableResult
        func manage(_ action: String, _ fields: Fields, peer: Bool = true) async throws -> CJ {
            var request = fields
            request["action"] = .string(action)
            request["revision"] = .int(await store.snapshot().contextRevision ?? 0)
            if ["install","bind","page","activationPreview","connect","disconnect"].contains(action) {
                request["hostCapabilities"] = HostCapability.advertisement
            }
            return try await gateway.manage(.object(request), device:peer ? f.peer : f.owner, service:f.service)
        }
        let baseline = try archive(scenario.package,"old")
        let newer = try archive(scenario.package,"current")
        let receipt = try await manage("install", ["zip":baseline])
        let id = try receipt.identifier("installation"), key = id.uuidString
        let scope: Fields = ["installation":.id(id),"area":.id(area)]
        let old = try #require(await store.snapshot().installed?[key])
        try registry.verifyContents(old)
        try #require(old.manifest.id == scenario.package)
        try await manage("join",scope.merging(["workspaceID":.id(workspace),"generation":.id(try receipt.identifier("generation"))]) { _,v in v })
        let local = try #require(old.manifest.connectors?.first)
        let view = try #require(old.manifest.views?.first)
        let body = try #require(old.definitions?[local.entry])
        let definition = body["datasets"]?.list.first
        let file = ["documents":"docx","spreadsheets":"xlsx","presentations":"pptx"][scenario.package]
        let op = file != nil ? "files" : scenario.package == "time-tracker" ? "sessions" : "list"
        var source = scope
        source["kind"] = .string("connector")
        source["entry"] = .string(local.id)
        source["operations"] = .array([.string(op)])
        var original: CJ?
        var originalFile: URL?
        let bytes = try file == nil ? Data() : officeCopy(scenario.source)
        if let definition {
            let seed = try records(scenario.package)
            try await manage("restore",["area":.id(area),"data":.object(["name":.string("Sync"),
                "definition":definition,"records":seed])])
            let dataset = try #require(await store.snapshot().components.datasets.keys.first)
            try await manage("transfer",["area":.id(area),"installation":.id(id),"dataset":.id(dataset)])
            source["dataset"] = .id(dataset)
            original = seed
        } else if let file {
            let url = f.folder.appending(path:"Sync." + file)
            try bytes.write(to:url,options:.withoutOverwriting)
            originalFile = url
            let grant = try ComponentFileGrant(pin:ComponentFilePin.choose(f.folder.resolvingSymlinksInPath(),directory:true),actions:["list"],
                resource:"source",installation:key,area:area,entry:local.id,binding:nil)
            let token = UUID()
            try LocalImport.makeDirectory(registry.data)
            try JSONEncoder().encode(grant).write(to:registry.data.appending(path:token.uuidString + ".file-grant"))
            source["resources"] = .array([.string("source")])
            source["fileTokens"] = .object(["source":.id(token)])
        }
        if local.id != scenario.apple {
            let command: Fields = ["binding":.object(source)]
            if file != nil {
                // A legacy local file ticket is host-only. A peer may use
                // the reviewed view but cannot redeem the original ticket.
                await #expect(throws:(any Error).self) { try await manage("bind",command) }
            }
            try await manage("bind",command,peer:file == nil)
        }
        if let apple = scenario.apple { try await chooseApple(apple, scope:scope, fixture:f, registry:registry) }
        let connector = try #require(await store.snapshot().bindings?.first { $0.kind == .connector && $0.entry == local.id })
        let surface = scope.merging(["kind":.string("view"),"entry":.string(view.id),"connector":.id(connector.id)]) { _,v in v }
        try await manage("bind",["binding":.object(surface)])
        let before = await store.snapshot()
        let active = try #require(before.bindings?.first { $0.kind == .view })
        func page(_ version: Int) async throws -> CJ {
            try await manage("page",["area":.id(area),"binding":.id(active.id),"version":.int(version),
                "presentationVersion":.int(4)])
        }
        let initialPage = try await page(active.version)
        #expect(initialPage["page"] == old.definition(active))
        func unchanged(_ state: ServerState) throws {
            #expect(state.componentMembership == before.componentMembership)
            #expect(Set(state.components.datasets.keys) == Set(before.components.datasets.keys))
            if let original, let dataset = source["dataset"]?.uuid {
                let set = try #require(state.components.datasets[dataset])
                #expect(set.manager == id && set.definition == definition)
                #expect(set.records == original.objectValue?.mapValues(\.list))
                #expect(set.revision == before.components.datasets[dataset]?.revision)
            }
            if let originalFile {
                #expect(try Data(contentsOf:originalFile) == bytes)
                #expect(state.components.settings[connector.id]?["fileGrants"] != nil)
            }
        }
        func replace(_ zip: CJ) async throws -> InstalledComponent {
            let previous = await store.snapshot()
            let changed = try await manage("install",["zip":zip,"installation":.id(id)],peer:false)
            #expect(changed["installation"] == .id(id))
            let state = await store.snapshot()
            let item = try #require(state.installed?[key])
            try registry.verifyContents(item)
            #expect(item.generation != previous.installed?[key]?.generation)
            try unchanged(state)
            for b in before.bindings ?? [] {
                let next = try #require(state.bindings?.first { $0.id == b.id })
                #expect(!next.enabled && !next.eligible && next.generation != b.generation)
                #expect(throws:(any Error).self) { try state.activeBinding(b.id) }
                if b.kind == .connector {
                    #expect(state.components.settings[b.id]?["operations"] == before.components.settings[b.id]?["operations"])
                }
            }
            await #expect(throws:(any Error).self) { try await page(active.version) }
            return item
        }
        func resume(_ item: InstalledComponent) async throws {
            let state = await store.snapshot()
            if let apple = scenario.apple {
                let prior = try #require(state.bindings?.first { $0.entry == apple && $0.kind == .connector })
                try await chooseApple(apple, scope:scope, fixture:f, registry:registry, old:prior)
            }
            if local.id != scenario.apple {
                var renewed = source
                renewed["fileTokens"] = nil
                renewed["id"] = .id(connector.id)
                renewed["version"] = .int(try #require(state.bindings?.first { $0.id == connector.id }).version)
                try await manage("bind",["binding":.object(renewed)])
            }
            var current = surface
            current["id"] = .id(active.id)
            current["version"] = .int(try #require(state.bindings?.first { $0.id == active.id }).version)
            try await manage("bind",["binding":.object(current)])
            let resumed = await store.snapshot()
            let row = try resumed.activeBinding(active.id)
            #expect(try resumed.pageConnector(row).id == connector.id)
            let loaded = try await page(row.version)
            #expect(loaded["page"] == item.definition(row))
            try unchanged(resumed)
        }
        let upgraded = try await replace(newer)
        let preview = try await manage("activationPreview",scope.merging([
            "workspaceID":.id(workspace),"version":.string(upgraded.manifest.version),"activationVersion":.int(1),
            "generation":.id(try #require(upgraded.generation)),"presentationVersions":.array(NativePresentation.supported.map(CJ.int)),
            "intent":.object(["repair":.bool(true)])]) { _,v in v })
        let entries = try #require(preview["entries"]?.arrayValue)
        let added = try #require(entries.first { $0["kind"] == .string("connector") && $0["entry"] == .string(scenario.source) })
        #expect(added["status"] == .string("disabled") && added["selected"] == .array([]))
        let cloud = try #require(upgraded.manifest.views?.first { $0.id == scenario.page })
        #expect(cloud.requires == ["connector:" + scenario.source])
        let declaration = try #require(upgraded.manifest.connectors?.first { $0.id == scenario.source })
        let data = try #require(upgraded.definitions?[declaration.entry])
        let read = try #require(data["operations"]?.list.first { $0["id"] == .string(scenario.operation) })
        #expect(read["availability"]?.strings.contains("view") == true)
        #expect(read["execution"]?["profile"]?["id"] == .string(scenario.source))
        #expect(data["datasets"] == nil)
        try await resume(upgraded)
        let connection = try #require(data["connections"]?.list.first)
        let origin = try connection.field("origin")
        let route = try #require(ServiceHost.adapters.flatMap { $0.routes }.first {
            $0.profile == scenario.source && $0.operation == scenario.operation
        })
        var registration: Fields = ["workspaceID":.id(workspace),"installation":.id(id),
            "entry":.string(scenario.source),"declaration":.string(scenario.source),"method":.string("token"),
            "name":.string("Sync"),"origin":.string(origin),"subject":.string("42"),"secret":.id(UUID()),
            "scopes":.array(route.scopes.sorted().map(CJ.string))]
        if route.methods.contains("oauth") {
            // An unsigned developer archive cannot enroll a private OAuth client.
            await #expect(throws:ComponentAdapterError.denied) { try await manage("connect",registration) }
            // Model a restored stale grant only in an in-memory snapshot.
            // Never supply a credential, mark a catalog entry trusted or send a request.
            var snapshot = await store.snapshot()
            let staleID = UUID()
            var stale = ComponentBinding(area:area,component:key,kind:.connector,entry:scenario.source)
            stale.enabled = true
            stale.generation = UUID()
            snapshot.components.connections[staleID] = .object(["id":.id(staleID),"installation":.id(id),
                "method":.string("oauth"),"entry":.string(scenario.source),"origin":.string(origin)])
            snapshot.components.settings[stale.id] = .object(["connection":.id(staleID),
                "operations":.array([.string(scenario.operation)])])
            snapshot.bindings?.append(stale)
            snapshot.retireAccount(staleID)
            let retired = try #require(snapshot.bindings?.first { $0.id == stale.id })
            #expect(!retired.enabled && retired.generation != stale.generation)
            #expect(snapshot.components.connections[staleID] == nil)
            _ = try snapshot.activeBinding(active.id)
            try unchanged(snapshot)
        } else {
            let user = UUID().uuidString.lowercased()
            if scenario.source == "immich" {
                registration["subject"] = .string(user)
                registration["endpoint"] = .string("https://storage.example.test")
            }
            let account = try await manage("connect",registration).identifier("connection")
            let resource = scenario.source == "immich" ? user + "/" + UUID().uuidString.lowercased() : "1-0"
            let online = scope.merging(["entry":.string(scenario.source),"kind":.string("connector"),
                "operations":.array([.string(scenario.operation)]),"connection":.id(account),
                "resources":.array([.string(resource)])]) { _,v in v }
            try await manage("bind",["binding":.object(online)])
            let connected = await store.snapshot()
            let binding = try #require(connected.bindings?.first { $0.entry == scenario.source })
            _ = try connected.activeBinding(binding.id)
            let onlinePage = scope.merging(["entry":.string(scenario.page),"kind":.string("view"),
                "connector":.id(binding.id)]) { _,v in v }
            try await manage("bind",["binding":.object(onlinePage)])
            let cloudState = await store.snapshot()
            let target = try #require(cloudState.bindings?.first { $0.entry == scenario.page && $0.kind == .view })
            let remoteFields: Fields = ["area":.id(area),"binding":.id(target.id),
                "version":.int(target.version),"presentationVersion":.int(4)]
            let onlineView = try await manage("page",remoteFields)
            #expect(onlineView["page"] == upgraded.definition(target))
            try unchanged(cloudState)
            let result = try await manage("disconnect",["workspaceID":.id(workspace),"connection":.id(account)],peer:false)
            #expect(result["local"] == .string("disconnected"))
            await #expect(throws:(any Error).self) { try await manage("page",remoteFields) }
            let revoked = await store.snapshot()
            #expect(throws:(any Error).self) { try revoked.activeBinding(binding.id) }
            await #expect(throws:(any Error).self) { try await manage("bind",["binding":.object(online)]) }
        }
        let final = await store.snapshot()
        try unchanged(final)
        _ = try final.activeBinding(active.id)
        #expect(final.components.connections.isEmpty)
        let rolled = try await replace(baseline)
        #expect(rolled.manifest.version == old.manifest.version)
        try await resume(rolled)
        let restart = try await AidesService(host:f.service.host)
        let persisted = await restart.store.snapshot()
        try unchanged(persisted)
        _ = try persisted.activeBinding(active.id)
        #expect(persisted.components.connections.isEmpty)
        print("Q06 \(scenario.source) \(old.manifest.version) -> \(upgraded.manifest.version) -> \(rolled.manifest.version) OK")
    }
}
#endif
