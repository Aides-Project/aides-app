#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

private actor ProofGate {
    private var paused = false
    private(set) var count = 0

    func pause() { paused = true }
    func resume() { paused = false }

    func verify(_ proof: OAuthProof) async throws -> String {
        count += 1
        for _ in 0..<300 where paused && !Task.isCancelled { try? await Task.sleep(for:.milliseconds(10)) }
        guard !paused || Task.isCancelled else { throw ComponentAdapterError.unavailable }
        return try proof.response.field("principal")
    }
}

private actor RegistrationGate {
    private(set) var listener: URL?
    private var waiting = true

    func register(_ redirect: String) async throws -> String {
        listener = URL(string:redirect)
        for _ in 0..<500 where waiting { try await Task.sleep(for:.milliseconds(10)) }
        guard !waiting else { throw ComponentAdapterError.unavailable }
        return "sample"
    }

    func resume() { waiting = false }
}

private struct PairedAttempt {
    let flow: CJ
    let target: String
    let challenge: String
    let redirect: String
}

private struct PairedWorkspace {
    let root: URL
    let accounts: AccountFixture
    let gateway: OperationGateway
    let workspace: UUID
    let gate: ProofGate
    let other = PairedDevice(name:"Other")

    init(_ root: URL, gate: ProofGate) async throws {
        self.root = root
        self.gate = gate
        accounts = try await AccountFixture(root.appending(path:"host"))
        gateway = OperationGateway(registry:ComponentRegistry(workspace:accounts.service.host.directory))
        workspace = try #require(await accounts.service.store.snapshot().workspaceID)
        try await accounts.service.store.update { [other] state in
            state.app.devices.append(other)
            for device in state.app.devices { state.tokenOwners[Host.digest(Host.token())] = device.id }
        }
    }

    var client: UUID { accounts.remote.id }
    var host: UUID { accounts.owner.id }
    var store: StateStore<ServerState> { accounts.service.store }

    func request(_ action: String, _ fields: [String:CJ] = [:], device: UUID? = nil,
                 service: AidesService? = nil) async throws -> CJ {
        var payload = fields
        payload["action"] = .string(action)
        if payload["workspaceID"] == nil { payload["workspaceID"] = .id(workspace) }
        return try await gateway.manage(.object(payload),device:device ?? client,service:service ?? accounts.service)
    }

    func begin(_ extra: [String:CJ] = [:], device: UUID? = nil) async throws -> PairedAttempt {
        var fields = accounts.registration
        fields["method"] = .string("oauth")
        fields["revision"] = .int(await store.snapshot().contextRevision ?? 0)
        fields["port"] = .int(50123)
        fields.merge(extra) { _,new in new }
        let result = try await request("oauthBegin",fields,device:device)
        let url = try #require(URLComponents(string:result.field("authorization")))
        let query = Dictionary(uniqueKeysWithValues:(url.queryItems ?? []).map { ($0.name,$0.value ?? "") })
        #expect(query["code_challenge_method"] == "S256")
        #expect(query["code_verifier"] == nil && query["client_secret"] == nil)
        #expect(result["authorizationURL"] == .string("https://origin.test/authorize"))
        #expect(result["issuer"] == .string("https://origin.test") && result["callbackPath"] == .string("/oauth/demo"))
        let state = try #require(query["state"])
        let redirect = try #require(query["redirect_uri"])
        let challenge = try #require(query["code_challenge"])
        #expect(redirect == "http://127.0.0.1:50123/oauth/demo")
        let target = "/oauth/demo?state=" + state + "&iss=https://origin.test&code=code%2B%3D%26"
        return PairedAttempt(flow:try #require(result["flow"]),target:target,challenge:challenge,redirect:redirect)
    }

    func submit(_ attempt: PairedAttempt, device: UUID? = nil) async throws -> CJ {
        try (attempt.challenge + "\n" + attempt.redirect).write(
            to:root.appending(path:"challenge"),atomically:true,encoding:.utf8)
        return try await request("oauthPoll",["flow":attempt.flow,"response":.string(attempt.target)],device:device)
    }
}

struct OAuthPairedFlowTests {
    private func fixture(_ body: (PairedWorkspace) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:false)
        defer { try? FileManager.default.removeItem(at:root) }
        try "default".write(to:root.appending(path:"scenario"),atomically:true,encoding:.utf8)
        let server = Process(), pipe = Pipe()
        let script = URL(filePath:#filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path:"Fixtures/Transport/loopback.py")
        server.executableURL = URL(filePath:"/usr/bin/python3")
        server.arguments = ["-I",script.path,"oauth"]
        server.currentDirectoryURL = root
        server.standardOutput = pipe
        server.standardError = FileHandle.nullDevice
        try server.run()
        defer { stopLoopbackServer(server) }
        let line = String(decoding:pipe.fileHandleForReading.availableData,as:UTF8.self)
        let port = try #require(Int(line.trimmingCharacters(in:.whitespacesAndNewlines)))
        let anchor = try Data(contentsOf:root.appending(path:"ca.der"))
        let gate = ProofGate()
        let provider = try OAuthProvider(id:"demo",origin:"https://example.org",declaration:"main",
            authorize:"https://origin.test/authorize",token:"https://origin.test/token",
            revoke:"https://origin.test/revoke",issuer:"https://origin.test",client:.registered("sample"),
            scopes:["list","details"]) { proof in try await gate.verify(proof) }
        let coordinator = OAuthCoordinator(providers:[provider],transport:ServiceTransport(loopbackTestAnchor:anchor,port:port))
        try await OAuthCoordinator.$current.withValue(coordinator) {
            try await body(PairedWorkspace(root,gate:gate))
        }
    }

    @Test func independentAttemptsAndReceipts() async throws {
        try await fixture { x in
            let profiles = try await x.request("oauthProfiles")
            #expect(profiles["clientCallback"] == .bool(true))
            #expect(profiles["profiles"]?.list.first?["authorizationURL"] == .string("https://origin.test/authorize"))
            #expect(profiles["profiles"]?.list.first?["callbackPath"] == .string("/oauth/demo"))
            let a = try await x.begin()
            let b = try await x.begin(["name":.string("Another")],device:x.other.id)
            #expect(a.flow != b.flow && a.target != b.target && a.challenge != b.challenge)
            for device in [x.host,x.other.id,UUID()] {
                await #expect(throws:(any Error).self) { try await x.submit(a,device:device) }
                await #expect(throws:(any Error).self) { try await x.request("oauthCancel",["flow":a.flow],device:device) }
            }
            await #expect(throws:(any Error).self) {
                try await x.request("oauthPoll",["flow":a.flow,"response":.string(b.target)])
            }
            try await x.store.update { try $0.editContext($0.contextRevision ?? 0,device:x.host) }
            let result = try await x.submit(a)
            let id = try result.identifier("connection")
            #expect(result.objectValue?.keys.sorted() == ["connection"])
            #expect(try await x.request("oauthPoll",["flow":a.flow]) == result)
            await #expect(throws:(any Error).self) { try await x.submit(a) }
            await #expect(throws:(any Error).self) { try await x.request("oauthPoll",["flow":a.flow],device:x.other.id) }
            let row = try #require(await x.store.snapshot().components.connections[id])
            let account = try HostAccount.decode(row)
            #expect(account.owner == x.host && row["authorizedBy"]?.uuid == x.client)
            #expect(try x.accounts.vault.read(account).refresh != nil)
            let second = try await x.submit(b,device:x.other.id)
            #expect(try second.identifier("connection") != id)
            #expect(await x.gate.count == 2)
            try await x.store.update { state in
                state.app.devices.removeAll { $0.id == x.client }
                state.tokenOwners = state.tokenOwners.filter { $0.value != x.client }
            }
            await OAuthCoordinator.current.invalidate(store:x.store,device:x.client)
            await #expect(throws:(any Error).self) { try await x.request("oauthPoll",["flow":a.flow]) }
            #expect(try x.accounts.vault.read(account).refresh != nil)
            _ = try await x.accounts.manage("disconnect",["connection":.id(id)],as:x.other.id)
            #expect(await x.store.snapshot().components.connections.count == 1)
            #expect(throws:(any Error).self) { try x.accounts.vault.read(account) }
        }
    }

    @Test func bindingAndRestart() async throws {
        try await fixture { x in
            for invalid: [String:CJ] in [["port":.int(0)],["port":.string("50123")],["port":.null],
                ["redirect_uri":.string("https://invalid.test")],["workspaceID":.id(UUID())],
                ["owner":.id(x.host)],["revision":.int(-1)]] {
                await #expect(throws:(any Error).self) { try await x.begin(invalid) }
            }
            let a = try await x.begin()
            let newService = try await AidesService(host:x.accounts.service.host)
            await #expect(throws:(any Error).self) {
                try await x.request("oauthPoll",["flow":a.flow],service:newService)
            }
            await OAuthCoordinator.$current.withValue(OAuthCoordinator(providers:[])) {
                await #expect(throws:(any Error).self) { try await x.request("oauthPoll",["flow":a.flow]) }
            }
            await #expect(throws:(any Error).self) {
                try await x.request("oauthPoll",["flow":a.flow,"workspaceID":.id(UUID())])
            }
            _ = try await x.request("oauthCancel",["flow":a.flow])
            await #expect(throws:(any Error).self) { try await x.submit(a) }
            let b = try await x.begin()
            try await x.store.update { state in
                state.tokenOwners = state.tokenOwners.filter { $0.value != x.client }
                state.tokenOwners[Host.digest(Host.token())] = x.client
            }
            await #expect(throws:(any Error).self) { try await x.submit(b) }
            let c = try await x.begin()
            try await x.store.update { $0.installed?[x.accounts.installation.uuidString]?.generation = UUID() }
            await #expect(throws:(any Error).self) { try await x.submit(c) }
            #expect(await x.gate.count == 0)
            #expect(await x.store.snapshot().components.connections.isEmpty)
        }
    }

    @Test func revocationClosesLegacyListenerDuringDynamicRegistration() async throws {
        try await fixture { x in
            let gate = RegistrationGate()
            let provider = try OAuthProvider(id:"demo",origin:"https://example.org",declaration:"main",
                authorize:"https://origin.test/authorize",token:"https://origin.test/token",
                client:.dynamic(offlineAccess:false) { redirect,_,_ in try await gate.register(redirect) },
                scopes:["list","details"]) { _ in "unused" }
            let coordinator = OAuthCoordinator(providers:[provider])
            try await OAuthCoordinator.$current.withValue(coordinator) {
                let task = Task {
                    var fields = x.accounts.registration
                    fields["method"] = .string("oauth")
                    fields["revision"] = .int(await x.store.snapshot().contextRevision ?? 0)
                    return try await x.request("oauthBegin",fields,device:x.host)
                }
                for _ in 0..<200 where await gate.listener == nil { try await Task.sleep(for:.milliseconds(10)) }
                let listener = try #require(await gate.listener)
                func status() async -> Int? {
                    let session = URLSession(configuration:.ephemeral)
                    defer { session.invalidateAndCancel() }
                    let request = URLRequest(url:listener,timeoutInterval:0.5)
                    let result = try? await session.data(for:request)
                    return (result?.1 as? HTTPURLResponse)?.statusCode
                }
                #expect(await status() == 400)
                await coordinator.invalidate(store:x.store,device:x.host)
                for _ in 0..<30 where await status() != nil { try await Task.sleep(for:.milliseconds(10)) }
                #expect(await status() == nil)
                await gate.resume()
                await #expect(throws:(any Error).self) { try await task.value }
                #expect(await x.store.snapshot().components.connections.isEmpty)
            }
        }
    }

    @Test(arguments:["cancel","cancelRequest","revoke","replace","vault"])
    func exchangeRace(_ reason: String) async throws {
        try await fixture { x in
            let a = try await x.begin()
            await x.gate.pause()
            let task = Task { try await x.submit(a) }
            for _ in 0..<200 where await x.gate.count == 0 { try await Task.sleep(for:.milliseconds(10)) }
            try #require(await x.gate.count == 1)
            #expect(try await x.request("oauthPoll",["flow":a.flow])["pending"] == .bool(true))
            await #expect(throws:(any Error).self) { try await x.submit(a) }
            switch reason {
            case "cancel":
                _ = try await x.request("oauthCancel",["flow":a.flow])
            case "cancelRequest":
                task.cancel()
            case "revoke":
                try await x.store.update { state in
                    state.app.devices.removeAll { $0.id == x.client }
                    state.tokenOwners = state.tokenOwners.filter { $0.value != x.client }
                }
                await OAuthCoordinator.current.invalidate(store:x.store,device:x.client)
            case "vault":
                // Refuse publication into an improperly protected temporary vault.
                let vault = x.accounts.service.host.directory.appending(path:"credentials/host-accounts")
                try FileManager.default.createDirectory(at:vault,withIntermediateDirectories:true)
                try FileManager.default.setAttributes([.posixPermissions:0o755],ofItemAtPath:vault.path)
            default:
                try await x.store.update { $0.installed?[x.accounts.installation.uuidString]?.generation = UUID() }
            }
            await x.gate.resume()
            await #expect(throws:(any Error).self) { try await task.value }
            #expect(await x.gate.count == 1)
            #expect(await x.store.snapshot().components.connections.isEmpty)
            #expect(try String(contentsOf:x.root.appending(path:"revoke"),encoding:.utf8) == "old")
            if reason == "vault" {
                let vault = x.accounts.service.host.directory.appending(path:"credentials/host-accounts")
                #expect(try FileManager.default.contentsOfDirectory(atPath:vault.path).isEmpty)
            }
        }
    }
}
#endif
