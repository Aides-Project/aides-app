import Foundation
import Testing
import AidesCore
@testable import AidesServer

private final class ComponentRunnerBundle {}

private actor MockRepositories {
    private(set) var gets: [String] = []
    private(set) var writes = 0
    private(set) var preflights = 0
    private(set) var verified = 0
    private var changed = false
    func setChanged(_ value:Bool) { changed = value }
    let sha = String(repeating: "1", count: 40)

    func reply(_ request: URLRequest) throws -> (Data, HTTPURLResponse) {
        let url = try #require(request.url)
        let account = url.path == "/user" ? "work" : try #require(url.pathComponents.dropFirst(2).first)
        #expect(url.host == "api.github.com")
        #expect(["work", "personal"].contains(account))
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-" + account)
        #expect(!url.absoluteString.contains("fixture-"))
        func answer(_ json: CJ, status: Int = 200) throws -> (Data, HTTPURLResponse) {
            (try JSONEncoder().encode(json), try #require(HTTPURLResponse(url: url, statusCode: status,
                httpVersion: "HTTP/1.1", headerFields: ["Content-Type":"application/json"])))
        }
        if url.path == "/user" {
            preflights += 1
            return try answer(.object(["id":.int(17),"login":.string("tester")]))
        }
        if url.path == "/repos/work/demo/pulls/1" {
            let repo = CJ.object(["id":.int(45),"owner":.object(["id":.int(24)]),"full_name":.string("work/demo")])
            return try answer(.object(["id":.int(41),"number":.int(1),"state":.string("open"),"base":.object(["repo":repo]),
                "head":.object(["sha":.string(changed ? String(repeating:"2",count:40) : sha)])]))
        }
        if request.httpMethod == "POST" {
            writes += 1
            #expect(url.path == "/repos/work/demo/issues/1/comments")
            #expect(request.value(forHTTPHeaderField: "Idempotency-Key") != nil)
            let input = try JSONDecoder().decode(CJ.self, from: try #require(request.httpBody))
            #expect(input.objectValue?.count == 1)
            if input["body"]?.text == "lose" { throw URLError(.networkConnectionLost) }
            return try answer(.object(["id": .int(27), "body": .string("confirmed"),
                "user":.object(["id":.int(17)]), "issue_url":.string("https://api.github.com/repos/work/demo/issues/1"),
                "html_url": .string("https://github.com/work/demo/pull/1#issuecomment-27")]), status: 201)
        }
        if writes > 0, url.lastPathComponent == "comments" {
            verified += 1
            return try answer(.array([.object(["id":.int(28),"body":.string("lose"),"user":.object(["id":.int(17)]),
                "issue_url":.string("https://api.github.com/repos/work/demo/issues/1"),
                "html_url":.string("https://github.com/work/demo/pull/1#issuecomment-28")])]))
        }
        gets.append(url.absoluteString)
        switch url.lastPathComponent {
        case "pulls":
            let query = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
            #expect(Set(query.map(\.name)) == ["state","page","per_page"])
            let start = query.contains(URLQueryItem(name: "page", value: "1")) ? 1 : 11
            var rows = [CJ]()
            for i in start..<(start + 10) {
                rows.append(.object(["number": .int(i), "title": .string(account + "-row-" + String(i)),
                    "head": .object(["sha": .string(sha)]), "state": .string("open")]))
            }
            return try answer(.array(rows))
        case "check-runs":
            #expect(url.path.hasSuffix("/commits/" + sha + "/check-runs"))
            return try answer(.object(["total_count": .int(1), "check_runs": .array([
                .object(["name": .string("Smoke"), "conclusion": .string("failure")])])]))
        case "comments":
            return try answer(.array([.object(["body": .string("No action")])]))
        default: throw ComponentAdapterError.denied
        }
    }
}

struct ComponentDeliveryTests {
    @Test func verificationRequiresTheDeclaredStatusIdentifierAndMatchingFields() throws {
        let rule = CJ.object(["status": .int(201), "id": .string("data.id"), "equals": .object(["data.body": .string("body")])])
        let output = CJ.object(["status": .int(201), "data": .object(["body": .string("one"), "id": .int(2)])])
        try ComponentDelivery.verify(rule, output: output, input: .object(["body": .string("one")]))
        #expect(throws: ComponentAdapterError.unknown) {
            try ComponentDelivery.verify(rule, output: output, input: .object(["body": .string("two")]))
        }
        #expect(throws: ComponentAdapterError.invalid) {
            try ComponentDelivery.checkDescriptor(.object(["status": .int(404)]))
        }
    }

    #if DEBUG
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_GITHUB_ZIP"] != nil))
    func githubArchiveUsesTwoAccountsWithOneShotApprovalAndNoUnknownReplay() async throws {
        let file = try #require(ProcessInfo.processInfo.environment["AIDES_GITHUB_ZIP"])
        let archive = try ComponentArchive.unpack(Data(contentsOf: URL(fileURLWithPath: file)))
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = try AidesServer.Host(environment: ["AIDES_DATA_DIR":root.appending(path: "workspace").path,
                                                      "AIDES_MODEL_CACHE_DIR":root.appending(path: "cache").path])
        let service = try await AidesService(host: host)
        let registry = ComponentRegistry(workspace: host.directory)
        let user = PairedDevice(name: "Demo"), other = PairedDevice(name: "Other")
        let area = Area(name: "Example", icon: .book, sortOrder: 0)
        let server = MockRepositories()
        let runner = Bundle(for: ComponentRunnerBundle.self).bundleURL.deletingLastPathComponent().appending(path: "AidesComponentRunner")
        let io = ComponentDelivery(transport: { try await server.reply($0) }, testRunnerURL: runner)
        let pages = try await service.store.update { state in
            state.app.areas.append(area)
            state.app.devices += [user, other]
            try registry.install(archive, state: &state)
            let installation = try #require(state.installed?.keys.first)
            var pages = [ComponentBinding]()
            for name in ["work", "personal"] {
                let account = UUID()
                try host.saveAPIKey("fixture-" + name, for: account)
                state.components.connections[account] = .object(["id": .id(account), "name": .string(name),
                    "installation": .string(installation), "entry": .string("repository"), "origin": .string("https://api.github.com")])
                let operations = ["open-pulls","pull-page","inspect","checks","comments","post"]
                try state.saveBinding(.object(["installation": .string(installation), "area": .id(area.id), "kind": .string("connector"),
                    "entry": .string("repository"), "connection": .id(account), "resources": .array([.string(name + "/demo")]),
                    "operations": .array(operations.map(CJ.string))]), registry: registry)
                let connector = try #require(state.bindings?.last)
                try state.saveBinding(.object(["installation": .string(installation), "area": .id(area.id), "kind": .string("view"),
                    "entry": .string("pulls"), "configuration": .object(["resource": .string(name + "/demo")]),
                    "connector": .id(connector.id)]), registry: registry)
                pages.append(try #require(state.bindings?.last))
            }
            return pages
        }
        let installed = await service.store.snapshot()
        let version = installed.installed?[pages[0].component]?.definition(pages[0])?["presentationVersion"] ?? .int(2)
        func invoke(_ index: Int, _ operation: String, _ input: CJ, readOnly: Bool = false) async throws -> CJ {
            let page = pages[index]
            return try await service.invokePage(.object(["presentationVersion": version, "action": .string("invoke"), "operation": .string(operation),
                "hostCapabilities": HostCapability.advertisement,
                "area": .id(area.id), "binding": .id(page.id), "version": .int(page.version), "requestID": .id(UUID()),
                "source":.string("pulls"), "readOnly": .bool(readOnly), "input": input]), device: user.id, delivery: io)
        }
        let work = pages[0]
        func approve(_ key: UUID, _ device: UUID) async throws -> CJ {
            try await service.invokePage(.object(["presentationVersion": version, "action": .string("approve"), "approval": .id(key),
                "hostCapabilities": HostCapability.advertisement,
                "area": .id(area.id), "binding": .id(work.id), "version": .int(work.version), "allow": .bool(true)]),
                device: device, delivery: io)
        }
        let modern = installed.installed?[work.component]?.definition(work)?["presentationVersion"] != nil
        if modern {
            let gateway = OperationGateway(registry: registry)
            let read: [String: CJ] = ["area": .id(area.id), "binding": .id(work.id), "version": .int(work.version)]
            for action in ["page","invoke"] {
                var payload = read
                payload["action"] = .string(action)
                payload["operation"] = .string("open-pulls")
                payload["requestID"] = .id(UUID())
                payload["readOnly"] = .bool(true)
                payload["input"] = .object(["resource":.string("work/demo"),"state":.string("open"),"limit":.int(15)])
                let old = CJ.object(payload)
                await #expect(throws: StorageError.self) {
                    try await gateway.manage(old, device: user.id, service: service)
                }
                // A matching renderer alone cannot negotiate the chat summary contract.
                if installed.installed?[work.component]?.definition(work)?["chat"] != nil {
                    payload["presentationVersion"] = version
                    let missingCapabilities = CJ.object(payload)
                    await #expect(throws: StorageError.self) {
                        try await gateway.manage(missingCapabilities, device: user.id, service: service)
                    }
                }
            }
            #expect(await server.gets.isEmpty)
        }
        for (i, account) in ["work","personal"].enumerated() {
            let response = try await invoke(i, "open-pulls", .object(["resource": .string(account + "/demo"),
                "state": .string("open"), "limit": .int(15)]), readOnly: true)
            #expect(response["data"]?["items"]?.list.count == 15)
            #expect(response["data"]?["items"]?.list.first?["title"]?.text == account + "-row-1")
            #expect(response["data"]?["pages"]?.intValue == 2)
            if version == .int(4) {
                let offer = try #require(response["recordOffers"]?.list.first)
                let record = try offer.identifier("token")
                let before = await service.store.snapshot()
                var selection = TurnSelection(revision:before.contextRevision ?? 0)
                selection.record = record
                let scope = ResolvedScope(workspaceID:try #require(before.workspaceID),areaID:area.id,
                    projectID:nil,chatID:UUID(),revision:0)
                let pin = ContextRequest(scope:scope,deviceID:user.id,taskID:UUID(),origin:UUID(),modelID:UUID(),
                    connectionID:nil,credentialRevision:nil,preferenceRevision:0,cutoff:0,selection:selection)
                let entry = try #require(try RecordEvidence.shared.read(pin,state:before,local:true,claim:true))
                #expect(entry.text.contains(account+"-row-1") && !entry.text.contains(account+"-row-2"))
                #expect(entry.rowID == account+"/demo#1" && entry.label.contains("T"))
                var revoked = before
                revoked.components.connections = [:]
                #expect(throws:(any Error).self) { try RecordEvidence.shared.read(pin,state:revoked,local:true) }
            }
            #expect(!String(decoding: try JSONEncoder().encode(response), as: UTF8.self).contains("fixture-"))
        }
        #expect(await server.gets.count == 4)
        let request = try await invoke(0, "inspect", .object(["resource": .string("work/demo"),
            "number": .int(1), "sha": .string(String(repeating: "1", count: 40))]))
        let inspection = try await approve(try #require(request["approval"]?.uuid), user.id)
        #expect(inspection["data"]?["items"]?.list.map { $0["detail"]?.text } == ["failure","No action"])
        #expect(await server.gets.count == 6)
        let installedPackage = try #require(installed.installed?[work.component])
        let body = try installedPackage.fixtureConnector("repository")
        let requiresHead = body["operations"]?.list.first(where:{ $0["id"] == .string("post") })?["input"]?["required"]?.strings.contains("sha") == true
        func post(_ text:String) async throws -> CJ {
            var fields:[String:CJ] = ["resource": .string("work/demo"),"number":.int(1),"body":.string(text)]
            if requiresHead { fields["sha"] = .string(String(repeating:"1",count:40)) }
            return try await invoke(0,"post",.object(fields))
        }
        let stale = try await post("changed")
        #expect(stale["review"]?["account"] == .string("@tester · 17"))
        #expect(stale["review"]?["target"]?.text.contains("work/demo/pull/1") == true)
        await server.setChanged(true)
        let staleKey = try #require(stale["approval"]?.uuid)
        await #expect(throws:(any Error).self) { try await approve(staleKey,user.id) }
        #expect(await server.writes == 0)
        await server.setChanged(false)
        for body in ["confirmed", "lose", "mismatch"] {
            let response = try await post(body)
            let key = try #require(response["approval"]?.uuid)
            if modern {
                await #expect(throws: StorageError.self) {
                    try await service.invokePage(.object(["action":.string("approve"),"approval":.id(key),
                        "area":.id(area.id),"binding":.id(work.id),"version":.int(work.version),"allow":.bool(true)]),
                        device:user.id, delivery:io)
                }
            }
            await #expect(throws: (any Error).self) { try await approve(key, other.id) }
            if body == "confirmed" {
                let common: [String:CJ] = ["presentationVersion":version, "action":.string("approve"),"approval":.id(key),
                    "hostCapabilities":HostCapability.advertisement,
                    "area":.id(area.id),"binding":.id(work.id),"version":.int(work.version)]
                let peer = try await service.store.snapshot().componentPending(area:area.id,device:other.id)
                #expect(peer["items"]?.list.first?["status"] == .string("waiting"))
                #expect(peer["items"]?.list.first?["summary"] == nil)
                let review = try await service.invokePage(.object(common.merging(["inspect":.bool(true)]) { _,v in v }),
                                                           device:other.id, delivery:io)
                let digest = try #require(review["reviewDigest"])
                let accept = common.merging(["allow":.bool(true),"reviewDigest":digest]) { _,v in v }
                let receipt = try await service.invokePage(.object(accept),device:other.id,delivery:io)
                #expect(receipt["status"]?.text == "ok" && receipt["data"] == nil)
                #expect(await service.store.snapshot().components.receipts[key]?["approver"]?.uuid == other.id)
            } else {
                await #expect(throws: (any Error).self) { try await approve(key, user.id) }
                let state = await service.store.snapshot()
                #expect(state.components.receipts[key]?["status"]?.text == "unknown")
                #expect((state.components.receipts[key]?["githubMatch"] == .bool(true)) == (body == "lose"))
                await #expect(throws:(any Error).self) { try await post(body) }
            }
            await #expect(throws: (any Error).self) { try await approve(key, user.id) }
        }
        // Open the same committed state again. Unknown external writes must
        // remain visible without exposing content, and never resubmit.
        let recovered = try await AidesService(host:host)
        let restored = await recovered.store.snapshot()
        let warning = try restored.componentPending(area:area.id,device:user.id)
        #expect(warning["items"] == .array([.object(["binding":.id(work.id), "area":.id(area.id),
            "version":.int(work.version), "status":.string("unknown"), "modelRunning":.bool(false)])]))
        #expect(try restored.componentPending(area:area.id,device:other.id) == warning)
        #expect(throws:(any Error).self) { try restored.componentPending(area:area.id,device:UUID()) }
        let unknown = restored.components.receipts.filter {
            $0.value["page"] == .id(work.id) && $0.value["status"] == .string("unknown")
        }
        #expect(unknown.count == 2)
        for key in unknown.keys {
            await #expect(throws:(any Error).self) {
                try await recovered.invokePage(.object(["presentationVersion": version, "action":.string("approve"),"approval":.id(key),
                    "hostCapabilities":HostCapability.advertisement,
                    "area":.id(area.id),"binding":.id(work.id),"version":.int(work.version),"allow":.bool(true)]),
                    device:user.id,delivery:io)
            }
        }
        #expect(await server.writes == 3)
        #expect(await server.preflights == 10)
        #expect(await server.verified == 2)
        try await service.store.update { state in
            let connector = try state.pageConnector(work)
            let id = try #require(state.components.settings[connector.id]?["connection"]?.uuid)
            state.components.connections[id] = nil
        }
        await #expect(throws: (any Error).self) {
            try await invoke(0, "open-pulls", .object(["resource": .string("work/demo"),
                "state": .string("open"), "limit": .int(15)]), readOnly: true)
        }
        #expect(await server.gets.count == 6)
        _ = try await service.store.update { state in
            try OperationGateway(registry: registry).apply(.init(state.contextRevision ?? 0,
                .uninstall(work.component, [area.id])), device: user.id, state: &state)
        }
        #expect(await service.store.snapshot().installed?.isEmpty == true)
    }
    #endif
}
