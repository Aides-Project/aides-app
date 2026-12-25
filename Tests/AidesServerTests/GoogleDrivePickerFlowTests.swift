#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

private struct PickerWorkspace {
    let root: URL
    let client: GoogleDriveLoginTests.Client
    let connection: UUID
    let agent: UUID
    let fields: [String:CJ]
    var f: AccountFixture { client.f }

    init(root: URL) async throws {
        self.root = root
        client = try await GoogleDriveLoginTests.Client(root)
        try await client.f.service.store.update { [client] state in
            state.components.areaMembers?[client.f.area.id,default:[]].append(client.installation.uuidString)
            for device in state.app.devices { state.tokenOwners[Host.digest(Host.token())] = device.id }
        }
        connection = try await client.connect(.view).identifier("connection")
        agent = try await client.connect(.agent).identifier("connection")
        let state = await client.f.service.store.snapshot()
        fields = ["workspaceID":.id(client.workspace),"area":.id(client.f.area.id),
                  "installation":.id(client.installation),"connection":.id(connection),
                  "hostCapabilities":HostCapability.advertisement,"revision":.int(state.contextRevision ?? 0)]
        try scenario("normal")
    }

    func scenario(_ mode: String) throws {
        try mode.write(to:root.appending(path:"scenario"),atomically:true,encoding:.utf8)
    }

    var calls: [String] {
        let file = root.appending(path:"calls")
        return (try? String(contentsOf:file,encoding:.utf8))?.split(separator:"\n").map(String.init) ?? []
    }

    func request(_ verb: String, _ extra: [String:CJ], device: UUID? = nil,
                 flows: GoogleDrivePickerFlows? = nil) async throws -> CJ {
        var values = fields.merging(extra) { _,new in new }
        values["action"] = .string("googleDrivePicker" + verb)
        if let flows {
            return try await flows.manage(.object(values),gateway:client.gateway,device:device ?? f.remote.id,service:f.service)
        }
        return try await client.gateway.manage(.object(values),device:device ?? f.remote.id,service:f.service)
    }

    func start(_ flows: GoogleDrivePickerFlows? = nil) async throws -> [String:CJ] {
        let result = try await request("Start",["port":.int(49152)],flows:flows)
        #expect(result.objectValue?.keys.sorted() == ["authorization","flow"])
        let url = try #require(URLComponents(string:result.field("authorization")))
        let items = try #require(url.queryItems)
        let state = try #require(items.first { $0.name == "state" }?.value)
        let challenge = try #require(items.first { $0.name == "code_challenge" }?.value)
        let target = GoogleDrivePicker.path + "?state=" + state + "&code=synthetic%2B%2F%3D" + challenge
            + "&scope=" + GoogleDrivePicker.scope + "&picked_file_ids=Pick_Me-1"
        return ["flow":try #require(result["flow"]),"response":.string(target)]
    }
}

struct GoogleDrivePickerFlowTests {
    private func fixture(_ run: (PickerWorkspace) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:false)
        defer { try? FileManager.default.removeItem(at:root) }
        let server = Process(), pipe = Pipe()
        let script = URL(filePath:#filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path:"Fixtures/Transport/drive_picker.py")
        server.executableURL = URL(filePath:"/usr/bin/python3")
        server.arguments = ["-I",script.path]
        server.currentDirectoryURL = root
        server.standardOutput = pipe
        try server.run()
        defer { stopLoopbackServer(server) }
        let line = String(decoding:pipe.fileHandleForReading.availableData,as:UTF8.self)
        let port = try #require(Int(line.trimmingCharacters(in:.whitespacesAndNewlines)))
        let anchor = try Data(contentsOf:root.appending(path:"ca.der"))
        try await GoogleDriveOAuth.$reviewed.withValue(GoogleDrivePickerTests.review) {
            try await GoogleDriveAgentReview.$installed.withValue(GoogleDriveOAuthTests.agent()) {
                let view = try GoogleDriveOAuth.profile(GoogleDriveOAuth.reviewed)
                let agent = try GoogleDriveAgentOAuth.profile(GoogleDriveAgentReview.installed)
                let coordinator = OAuthCoordinator(providers:[view,agent],transport:.init(loopbackTestAnchor:anchor,port:port))
                try await OAuthCoordinator.$current.withValue(coordinator) { try await run(PickerWorkspace(root:root)) }
            }
        }
    }

    @Test func pairedSelectionUsesNewTokenThenRechecksExistingAccess() async throws {
        try await fixture { x in
            let profiles = try await x.client.discover(.view)
            let profile = try #require(profiles["profiles"]?.list.first { $0["id"] == .string("googledrive") })
            #expect(profile["pickerEnabled"] == .bool(true))
            #expect(profile["pickerClientID"] == .string(GoogleDrivePickerTests.review.clientID))
            let state = await x.f.service.store.snapshot()
            let account = try HostAccount.decode(#require(state.components.connections[x.connection]))
            let old = try x.f.vault.read(account)
            let start = try await x.start()
            let cancel = start.filter { $0.key == "flow" }
            await #expect(throws:(any Error).self) { try await x.request("Finish",start,device:x.f.owner.id) }
            await #expect(throws:(any Error).self) { try await x.request("Cancel",cancel,device:x.f.owner.id) }
            for field in ["workspaceID","area","connection","installation"] {
                var invalid = start
                invalid[field] = .id(UUID())
                await #expect(throws:(any Error).self) { try await x.request("Finish",invalid) }
                invalid["response"] = nil
                await #expect(throws:(any Error).self) { try await x.request("Cancel",invalid) }
            }
            #expect(x.calls.isEmpty)
            let selected = try await x.request("Finish",start)
            #expect(selected == .object(["selectedID":.string("Pick_Me-1")]))
            await #expect(throws:(any Error).self) { try await x.request("Finish",start) }
            #expect(x.calls == ["exchange","about-original","about-new","picked"])
            let after = await x.f.service.store.snapshot()
            #expect(state.components.connections == after.components.connections)
            #expect(state.contextRevision == after.contextRevision && after.context.driveChoices.isEmpty)
            #expect(try x.f.vault.read(account).version == old.version)
            var lookup = x.fields
            lookup["offset"] = .int(0)
            lookup["selectedID"] = selected["selectedID"]
            let choices = try await x.client.call("googleDriveChoices",lookup)
            #expect(choices["status"] == .string("ok") && choices["items"]?.list.first?["id"] == selected["selectedID"])
            #expect(x.calls.last == "rechecked")
            let before = await x.f.service.store.snapshot()
            let key = try GoogleDriveChoiceLease.key(in:before,account:account,device:x.f.remote.id,
                                                      area:x.f.area.id,id:"Pick_Me-1")
            #expect(before.context.driveChoices.count == 1 && before.context.driveChoices[key] != nil)
            try await x.f.service.store.update { $0.tokenOwners[Host.digest(Host.token())] = x.f.remote.id }
            let renewed = await x.f.service.store.snapshot()
            let newKey = try GoogleDriveChoiceLease.key(in:renewed,account:account,device:x.f.remote.id,
                                                         area:x.f.area.id,id:"Pick_Me-1")
            #expect(key != newKey && renewed.context.driveChoices[newKey] == nil)
        }
    }

    @Test func verifiesAccountFileScopeAndPurposeWithoutRevokingExistingGrant() async throws {
        try await fixture { x in
            for field in ["scope","client_id","caller","drivePurpose","response","redirect_uri"] {
                await #expect(throws:(any Error).self) {
                    try await x.request("Start",["port":.int(49152),field:.string("agent")])
                }
            }
            await #expect(throws:(any Error).self) {
                try await x.request("Start",["port":.int(49152),"connection":.id(x.agent)])
            }
            await GoogleDriveOAuth.$reviewed.withValue(GoogleDriveOAuthTests.human) {
                await #expect(throws:ComponentAdapterError.unavailable) { try await x.start() }
            }
            let state = await x.f.service.store.snapshot()
            let account = try HostAccount.decode(#require(state.components.connections[x.connection]))
            let version = try x.f.vault.read(account).version
            for mode in ["denied","wide","offline","wrong","different","shortcut","trashed","forbidden","unauthorized"] {
                try x.scenario(mode)
                let start = try await x.start()
                let before = x.calls.count
                if mode == "wrong" {
                    #expect(try await x.request("Finish",start) == .object(["accountMismatch":.bool(true)]))
                    #expect(await x.f.service.store.snapshot().context.driveChoices.isEmpty)
                } else {
                    await #expect(throws:(any Error).self) { try await x.request("Finish",start) }
                }
                await #expect(throws:(any Error).self) { try await x.request("Finish",start) }
                let expected = switch mode {
                case "denied","wide","offline": ["exchange"]
                case "wrong": ["exchange","about-original","about-new"]
                default: ["exchange","about-original","about-new","picked"]
                }
                #expect(Array(x.calls.dropFirst(before)) == expected)
            }
            #expect(try x.f.vault.read(account).version == version)
            #expect(!x.calls.contains("revoke"))
        }
    }

    @Test func cancelledExpiredRepairedAndSuspendedAttemptsCannotFinish() async throws {
        try await fixture { x in
            var denied = try await x.start()
            let target = try #require(denied["response"]?.stringValue)
            denied["response"] = .string(String(target.prefix { $0 != "&" }) + "&error=access_denied")
            #expect(try await x.request("Finish",denied) == .object(["denied":.bool(true)]))
            let start = try await x.start()
            let cancel = start.filter { $0.key == "flow" }
            for _ in 0..<2 { #expect(try await x.request("Cancel",cancel) == .object([:])) }
            await #expect(throws:(any Error).self) { try await x.request("Finish",start) }
            let fast = GoogleDrivePickerFlows(lifetime:.milliseconds(10))
            let expired = try await x.start(fast)
            try await Task.sleep(for:.milliseconds(50))
            await #expect(throws:(any Error).self) { try await x.request("Finish",expired,flows:fast) }
            let stale = try await x.start()
            try await x.f.service.store.update { $0.tokenOwners[Host.digest(Host.token())] = x.f.remote.id }
            await #expect(throws:(any Error).self) { try await x.request("Finish",stale) }
            let revoked = try await x.start()
            await OAuthCoordinator.current.invalidate(store:x.f.service.store,device:x.f.remote.id)
            await #expect(throws:(any Error).self) { try await x.request("Finish",revoked) }
            let old = try await x.start(), other = try await x.start()
            let account = try #require(await x.f.service.store.snapshot().accounts.links[x.connection]?.account)
            _ = try await x.f.manage("pauseAccount",["workspaceID":.id(x.client.workspace),"account":.id(account),
                                                      "connection":.id(x.connection),"paused":.bool(true)])
            await #expect(throws:(any Error).self) { try await x.request("Finish",old) }
            #expect(try await x.request("Cancel",other.filter { $0.key == "flow" }) == .object([:]))
            #expect(x.calls.isEmpty)
        }
    }

    @Test func concurrentReplayAndCancellationDuringExchange() async throws {
        try await fixture { x in
            try x.scenario("wait")
            let first = try await x.start()
            let task = Task { try await x.request("Finish",first) }
            let waiting = x.root.appending(path:"waiting")
            for _ in 0..<500 where !FileManager.default.fileExists(atPath:waiting.path) {
                try await Task.sleep(for:.milliseconds(10))
            }
            try #require(FileManager.default.fileExists(atPath:waiting.path))
            await #expect(throws:(any Error).self) { try await x.request("Finish",first) }
            _ = try await x.request("Cancel",first.filter { $0.key == "flow" })
            try Data().write(to:x.root.appending(path:"release"))
            await #expect(throws:(any Error).self) { try await task.value }
            #expect(x.calls == ["exchange","about-original","about-new","picked"])
        }
    }
}
#endif
