#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct NoteSelectionTests {
    @Test func reviewIsExplicitAndPlainTextIsBounded() throws {
        for operation in ["create", "update", "append", "open", "get"] {
            let route = try #require(AppleRoute.resolve(profile: "apple.notes", operation: operation))
            let notice = AppleHost.impact(route, input: .object([:]))
            switch operation {
            case "get": #expect(notice == nil)
            case "open": #expect(notice?.contains("open") == true)
            default: #expect(notice?.contains("sync") == true)
            }
        }
        #expect(AppleNoteText.accepts("新", appendingTo: String(repeating: "a", count: 65_532)))
        #expect(!AppleNoteText.accepts("新", appendingTo: String(repeating: "a", count: 65_533)))
        for bad in ["", "\n ", "a\u{0}", "a\u{fffc}", "a\u{01}"] {
            #expect(!AppleNoteText.accepts(bad))
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_NOTES_ZIP"] != nil))
    func oneSelectedCopyRequiresBothActiveGrantsThroughRemoteDecision() async throws {
        let file = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["AIDES_NOTES_ZIP"]))
        let bytes = try Data(contentsOf: file)
        let sum = try String(contentsOf: file.appendingPathExtension("sha256"), encoding: .utf8)
        #expect(sum.contains(LocalImport.digest(bytes)))
        let fixture = try await OperationFixture()
        defer { fixture.cleanup() }
        let service = fixture.service
        let registry = ComponentRegistry(workspace: service.host.directory, testImports: true)
        let area = try #require(fixture.chat.areaID)
        // Use the paired debug installer that negotiates host capabilities.
        // The legacy ComponentEdit import has no capability advertisement.
        let archive = try ComponentArchive.unpack(bytes)
        let (manifest, definitions) = try PackageContract(files: archive.files).validate()
        let requirements = InstalledComponent.hostRequirements(manifest, definitions: definitions)
        let gateway = OperationGateway(registry: registry)
        let revision = try await service.store.update { state -> Int in
            state.contextRevision = state.contextRevision ?? 0
            return state.contextRevision ?? 0
        }
        func install(_ capabilities: CJ) async throws {
            _ = try await gateway.manage(.object(["action": .string("install"), "revision": .int(revision),
                "zip": .string(bytes.base64EncodedString()), "hostCapabilities": capabilities]),
                device: fixture.owner, service: service)
        }
        let legacy = HostCapability.capabilities(for: "0.8.2")
        if requirements[HostCapability.ecosystemServices] != nil && !HostCapability.accepts(requirements, advertised: legacy) {
            await #expect(throws: StorageError.self) { try await install(legacy) }
            #expect(await service.store.snapshot().installed?.isEmpty != false)
        }
        try await service.installFixtureArchive(archive, as: fixture.owner)
        let (workspace, generation, source, target) = try await service.store.update { state in
            let package = try #require(state.installed?.values.first(where: { $0.manifest.id == "notes" }))
            try registry.verifyContents(package)
            let key = package.storageKey
            state.components.areaMembers = [area: [key]]
            var board = DeviceBoard()
            board.host = fixture.owner
            board.profiles = [fixture.owner, fixture.peer].map { id in
                var device = DeviceProfile(id, alias: "Mac", enabled: false)
                device.verifiedHost = id == fixture.owner
                return device
            }
            state.devices = board
            func bind(_ device: UUID, actions: [String]) throws -> (page: ComponentBinding, connector: ComponentBinding) {
                try state.bind(ComponentBinding(area: area, component: key, kind: .connector, entry: "apple-notes"))
                let binding = try #require(state.bindings?.last)
                let ops = CJ.array(actions.map(CJ.string))
                state.components.settings[binding.id] = .object([
                    "operations": ops, "resources": .array([.string("apple")]),
                    "apple": .object(["profile": .string("apple.notes"), "actions": ops, "device": .id(device),
                        "grant": .id(UUID()), "resource": .string(UUID().uuidString), "label": .string("Test folder"),
                        "revision": .int(binding.version), "cloud": .bool(false)])])
                try state.saveBinding(.object(["installation": .string(key), "area": .id(area), "kind": .string("view"),
                    "entry": .string("apple-notes"), "connector": .id(binding.id)]), registry: registry)
                return (try #require(state.bindings?.last), binding)
            }
            return try (#require(state.workspaceID), #require(package.generation),
                        bind(fixture.owner, actions: ["list", "get"]), bind(fixture.peer, actions: ["create"]))
        }
        let proof = CJ.object(["workspace": .id(workspace), "generation": .id(generation),
            "page": .id(source.page.id), "version": .int(source.page.version),
            "connector": .id(source.connector.id), "connectorVersion": .int(source.connector.version)])
        let common: [String:CJ] = ["area": .id(area), "binding": .id(target.page.id), "version": .int(target.page.version),
            "workspaceID": .id(workspace), "hostCapabilities": HostCapability.advertisement, "presentationVersion": .int(4)]
        let text = "Only the selected text " + String(repeating: "\"", count: 65_536 - 23)
        #expect(text.utf8.count == 65_536)
        func request(_ key: UUID, input: CJ) -> CJ {
            .object(common.merging(["action": .string("invoke"), "requestID": .id(key), "selectionSource": proof,
                "operation": .string("create"), "source": .string("create"), "readOnly": .bool(false),
                "input": input]) { _, v in v })
        }
        func decide(_ key: UUID, _ fields: [String:CJ]) -> CJ {
            .object(common.merging(["action": .string("approve"), "approval": .id(key)]) { _, v in v }
                .merging(fields) { _, v in v })
        }
        let state = await service.store.snapshot()
        for input in [CJ.object(["text": .string(text + "x")]),
                      .object(["text": .string("hi"), "id": .string("a")]), .object(["text": .string(" ")])] {
            #expect(throws: (any Error).self) { try SelectionSourceGrant.seal(request(UUID(), input: input), in: state) }
        }
        let session = UUID()
        func receive(_ action: AppleBridgeCall.Action, _ job: AppleBridgeReply? = nil, _ result: AppleResult? = nil) async throws -> AppleBridgeReply {
            let profile = AppleServiceStatus(profile: "apple.notes", access: .authorized, operations: ["create"])
            let capabilities = AppleCapabilities(os: "test", version: "0.8.1", session: .interactive, services: [profile])
            return try await AppleBroker.shared.receive(AppleBridgeCall(action, workspace: workspace, session: session,
                capabilities: action == .register ? capabilities : nil, ticket: job?.ticket, lease: job?.lease, result: result),
                from: fixture.peer, in: service.store)
        }
        _ = try await receive(.register)
        let key = UUID(), input = CJ.object(["text": .string(text)])
        let prompt = try await service.invokePage(request(key, input: input), device: fixture.owner)
        #expect(prompt["status"] == .string("waiting"))
        #expect(prompt["review"]?["appleNotice"]?.text.contains("sync") == true)
        #expect(prompt["executionDevice"] == .id(fixture.peer))
        #expect(prompt["selectionGrant"] == nil)
        #expect(try await receive(.poll).ticket == nil)
        let decision = decide(key, ["allow": .bool(true)])
        let approved = Task { try await service.invokePage(decision, device: fixture.owner) }
        defer { approved.cancel() }
        var available: AppleBridgeReply?
        for _ in 0..<120 {
            let candidate = try await receive(.poll)
            if candidate.ticket != nil { available = candidate; break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let ticket = try #require(available)
        let claim = try await receive(.claim, ticket)
        #expect(claim.invocation?.input == input)
        #expect(claim.invocation?.target == fixture.peer)
        _ = try await receive(.check, claim)
        let result = CJ.object(["status": .string("verified"), "readBack": .bool(true)])
        _ = try await receive(.complete, claim, AppleResult(value: result))
        #expect(try await approved.value["data"] == result)
        await #expect(throws: (any Error).self) { try await service.invokePage(decision, device: fixture.owner) }
        let next = UUID()
        _ = try await service.invokePage(request(next, input: .object(["text": .string("Second excerpt")])), device: fixture.owner)
        let review = try await service.invokePage(decide(next, ["inspect": .bool(true)]), device: fixture.peer)
        let digest = try #require(review["reviewDigest"])
        try await service.store.update { state in
            var connector = source.connector
            connector.enabled = false
            try state.bind(connector)
        }
        await #expect(throws: (any Error).self) {
            try await service.invokePage(decide(next, ["allow": .bool(true), "reviewDigest": digest]), device: fixture.peer)
        }
        #expect(try await receive(.poll).ticket == nil)
        let stored = try await service.store.snapshot().workspaceSnapshot()
        #expect(!String(decoding: stored, as: UTF8.self).contains("Only the selected text"))
    }
}
#endif
