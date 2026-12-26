import AidesCore
import Foundation
import Testing
import Vapor
@testable import AidesServer

// Adapt the original single-actor test fixtures. The server itself always
// requires the acting device, including when revoking the caller's own pairing.
extension AidesService {
    func revoke(_ id: UUID) async throws -> AppState {
        try await revoke(id, deviceID: id)
    }

    func cancelTask(_ id: UUID) async throws -> AppState {
        let origin = try #require(await store.snapshot().context.requests[id]?.deviceID)
        return try await cancelTask(id, deviceID: origin)
    }

    func updateSettings(_ input: SettingsChange) async throws -> AppState {
        let device = try #require(await store.snapshot().app.devices.first?.id)
        return try await updateSettings(input, deviceID: device)
    }
}

struct WorkspaceDeviceAuthorizationTests {
    private func service(at root: URL) async throws -> AidesService {
        try await AidesService(host: Host(environment: ["AIDES_DATA_DIR": root.path]))
    }

    @Test func invitationsAreSingleUseBoundToIssuerAndWorkspace() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let server = try await service(at: root)
        let a = try await server.pair(code: server.host.createInvite(), name: "A")
        let code = try await server.createInvite(deviceID: a.deviceID).code
        let b = try await server.pair(code: code, name: "B")
        await #expect(throws: Abort.self) { try await server.pair(code: code, name: "Replay") }
        let foreign = try server.host.createInvite(issuer: .init(workspace: UUID(), device: a.deviceID))
        await #expect(throws: Abort.self) { try await server.pair(code: foreign, name: "Foreign") }

        // Before issuer binding, a network invitation and a local bootstrap
        // invitation had identical date-only records. Neither can be trusted.
        let old = try server.host.createInvite()
        let file = server.host.directory.appending(path: "invites/" + Host.digest(old))
        try AppJSON.encoder().encode(Date.now.addingTimeInterval(60)).write(to: file)
        await #expect(throws: Abort.self) { try await server.pair(code: old, name: "Old") }
        let expired = Host.Invitation(expiresAt: .distantPast, issuer: nil)
        try AppJSON.encoder().encode(expired).write(to: file)
        await #expect(throws: Abort.self) { try await server.pair(code: old, name: "Expired") }

        let bCode = try await server.createInvite(deviceID: b.deviceID).code
        let c = try await server.pair(code: bCode, name: "C")
        let pending = try await server.createInvite(deviceID: b.deviceID).code
        let independent = try await server.createInvite(deviceID: a.deviceID).code
        _ = try await server.revoke(b.deviceID, deviceID: c.deviceID)
        await #expect(throws: Abort.self) { try await server.createInvite(deviceID: b.deviceID) }
        await #expect(throws: Abort.self) { try await server.revoke(c.deviceID, deviceID: b.deviceID) }
        let reopened = try await service(at: root)
        let next = try await reopened.pair(code: independent, name: "B")
        #expect(next.deviceID != b.deviceID)
        await #expect(throws: Abort.self) { try await reopened.pair(code: pending, name: "Late") }
        let snapshot = await reopened.store.snapshot()
        #expect(snapshot.app.devices.map(\.id) == [a.deviceID, c.deviceID, next.deviceID])
        #expect(!snapshot.tokenOwners.values.contains(b.deviceID))
        let response = try await reopened.revoke(next.deviceID, deviceID: next.deviceID)
        #expect(response.devices.isEmpty && response.chats.isEmpty)
        #expect(await reopened.store.snapshot().app.devices.count == 2)
    }

    @Test func authenticatedRoutesRejectRevokedForeignAndOrphanedCredentials() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let server = try await service(at: root.appending(path: "first"))
        let other = try await service(at: root.appending(path: "second"))
        let a = try await server.pair(code: server.host.createInvite(), name: "A")
        let b = try await server.pair(code: server.host.createInvite(), name: "B")
        let foreign = try await other.pair(code: other.host.createInvite(), name: "A")
        let app = try await Application.make(.testing)
        do {
            configureRoutes(app, service: server)
            func call(_ path: String, as user: PairingResult, method: HTTPMethod = .POST,
                      payload: CJ = .object([:])) async throws -> Response {
                var headers = HTTPHeaders()
                headers.bearerAuthorization = .init(token: user.token)
                let request = Request(application: app, method: method, url: URI(string: "/api/v1/" + path),
                                      headers: headers, collectedBody: ByteBuffer(bytes: try JSONEncoder().encode(payload)),
                                      on: app.eventLoopGroup.next())
                return try await app.responder.current.respond(to: request).get()
            }
            #expect(try await call("pair/invites", as: foreign).status == .unauthorized)
            let invitation = try await call("pair/invites", as: b, payload: .object(["deviceID": .id(a.deviceID)]))
            #expect(invitation.status == .ok)
            let bytes = try #require(invitation.body.data)
            let fields = try AppJSON.decoder().decode([String: String].self, from: bytes)
            let pending = try #require(fields["code"])
            let reviewer = ModelProfile(name: "Fixture", kind: .mlx, endpoint: "",
                                        model: "fixture", downloadAvailable: true)
            try await server.store.update { $0.app.models.append(reviewer) }
            let requested = CJ.object(["reviewModelID": .id(reviewer.id), "preference": .string("Paired")])
            #expect(try await call("settings", as: b, payload: requested).status == .ok)
            #expect(await server.store.snapshot().app.settings.reviewModelID == reviewer.id)
            let stale = CJ.object(["clearReviewModel": .bool(true), "deviceID": .id(a.deviceID)])
            #expect(try await call("settings", as: foreign, payload: stale).status == .unauthorized)
            let endpoint = "devices/" + b.deviceID.uuidString
            #expect(try await call(endpoint, as: foreign, method: .DELETE).status == .unauthorized)
            #expect(try await call(endpoint, as: a, method: .DELETE).status == .ok)
            await #expect(throws: Abort.self) { try await server.pair(code: pending, name: "Late") }
            #expect(try await call("pair/invites", as: b).status == .unauthorized)
            #expect(try await call("settings", as: b, payload: stale).status == .unauthorized)
            #expect(await server.store.snapshot().app.settings.reviewModelID == reviewer.id)
            // Even a stale token index must not authenticate an absent device.
            try await server.store.update { $0.tokenOwners[Host.digest(b.token)] = b.deviceID }
            #expect(try await call("pair/invites", as: b).status == .unauthorized)
            #expect(try await call("pair/invites", as: a).status == .ok)
            try await app.asyncShutdown()
        } catch {
            try? await app.asyncShutdown()
            throw error
        }
    }
}

extension WorkspaceDeviceAuthorizationTests {
    @Test func revokedActorCannotCommitAnySettingsOrReplyMutation() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let server = try await service(at: root)
        let a = try await server.pair(code: server.host.createInvite(), name: "A").deviceID
        let b = try await server.pair(code: server.host.createInvite(), name: "B").deviceID
        let variant = try #require(LocalModelCatalog.artifacts.keys.first)
        let model = ModelProfile(name: "Fixture", kind: .mlx, endpoint: "", model: variant, downloadAvailable: true)
        let mock = ModelProfile(name: "Fixture", kind: .mock, endpoint: "", model: "fixture")
        let chat = Chat(title: "Active", role: .task)
        let archived = Chat(title: "Ready to archive", role: .task)
        try await server.store.update { state in
            state.app.models = [model, mock]
            state.app.chats = [chat, archived]
            state.revise()
        }
        let settings = SettingsChange(defaultModelID: model.id, reviewModelID: model.id,
                                      clearReviewModel: false, preference: "Approved")
        let saved = try await server.updateSettings(settings, deviceID: b)
        #expect(saved.settings.defaultModelID == model.id && saved.settings.reviewModelID == model.id)
        let profile = LocalModelProfileChange(id: model.id, contextLength: nil, useDefaultContext: false)
        _ = try await server.configureLocalModel(profile, deviceID: b)
        let message = NewMessage(text: "Fixture", modelID: mock.id, approveCloud: nil,
                                 cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
                                 toolkitResourceID: nil, toolkitMailAccountID: nil)
        let submitted = try await server.message(in: chat.id, input: message, deviceID: a)
        let task = try #require(submitted.tasks.first?.id)
        _ = try await server.revoke(b, deviceID: a)
        let before = await server.store.snapshot()

        // Model the scheduling gap after token lookup by passing the previously
        // authenticated ID straight to each operation after the revoke commits.
        let stale = SettingsChange(defaultModelID: mock.id, reviewModelID: nil,
                                   clearReviewModel: true, preference: "Not authorized")
        await #expect(throws: Abort.self) { try await server.updateSettings(stale, deviceID: b) }
        await #expect(throws: Abort.self) { try await server.configureLocalModel(profile, deviceID: b) }
        await #expect(throws: Abort.self) { try await server.cancelTask(task, deviceID: b) }
        await #expect(throws: Abort.self) { try await server.archive(id: archived.id, report: nil, deviceID: b) }
        let draft = NewModel(name: "Fixture", kind: .mock, endpoint: "", model: "new", apiKey: nil)
        await #expect(throws: Abort.self) { try await server.addModel(draft, deviceID: b) }
        do {
            _ = try await server.rebindTaskModel(task, to: model.id, deviceID: b)
            Issue.record("An unpaired client changed the task model.")
        } catch let error as Abort { #expect(error.status == .unauthorized) }

        let after = await server.store.snapshot()
        #expect(before.app.revision == after.app.revision && after.app.models.count == 2)
        #expect(after.app.settings.preference == "Approved" && after.app.settings.reviewModelID == model.id)
        #expect(after.runs.first?.status == .queued && after.app.chats.last?.archivedAt == nil)
        let c = try await server.pair(code: server.host.createInvite(), name: "C").deviceID
        let result = try await server.cancelTask(task, deviceID: c)
        #expect(result.tasks.first?.status == .cancelled)
        let completed = try await server.archive(id: archived.id, report: nil, deviceID: c)
        #expect(completed.chats.last?.archivedAt != nil)
    }
}

extension WorkspaceDeviceAuthorizationTests {
    @Test func revocationRetiresOnlyPendingAuthorityAndPreservesCompletedHostAccounts() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let server = try await service(at: root)
        let a = try await server.pair(code: server.host.createInvite(), name: "A").deviceID
        let b = try await server.pair(code: server.host.createInvite(), name: "B").deviceID
        let c = try await server.pair(code: server.host.createInvite(), name: "C").deviceID
        let connection = UUID(), request = UUID(), inFlight = UUID(), independent = UUID()
        let model = ModelProfile(name: "Fixture", kind: .mock, endpoint: "", model: "fixture")
        let chat = Chat(title: "Active", role: .task)
        try await server.store.update { state in
            state.app.models = [model]
            state.app.chats = [chat]
            state.components.connections[connection] = .object(["owner": .id(a), "authorizedBy": .id(b)])
            state.components.receipts[request] = .object(["device": .id(b), "status": .string("waiting"),
                                                          "payload": .object([:])])
            state.components.receipts[inFlight] = .object(["device": .id(a), "approver": .id(b),
                                                           "status": .string("dispatching")])
            state.components.receipts[independent] = .object(["device": .id(c), "status": .string("waiting")])
            state.revise()
        }
        let message = NewMessage(text: "Fixture", modelID: model.id, approveCloud: nil,
                                 cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
                                 toolkitResourceID: nil, toolkitMailAccountID: nil)
        _ = try await server.message(in: chat.id, input: message, deviceID: b)
        _ = try await server.revoke(b, deviceID: c)
        let snapshot = await server.store.snapshot()
        #expect(snapshot.components.connections[connection]?["owner"] == .id(a))
        #expect(snapshot.components.receipts[request]?["status"] == .string("denied"))
        #expect(snapshot.components.receipts[request]?["payload"] == nil)
        #expect(snapshot.components.receipts[inFlight]?["status"] == .string("unknown"))
        #expect(snapshot.components.receipts[independent]?["status"] == .string("waiting"))
        #expect(snapshot.runs.first?.status == .cancelled)
        #expect(snapshot.context.replyRevision == snapshot.app.revision)
    }
}

extension WorkspaceDeviceAuthorizationTests {
    @Test func revocationEndsPendingResourceSelectionsAndServiceQuestions() async throws {
        let fixture = try await OperationFixture()
        defer { fixture.cleanup() }
        try await fixture.registerResourceHost()
        let request = try await fixture.projectChoice()
        let ticket = try await fixture.chooseResource(request).identifier("id")
        let service = fixture.service
        let approvals = ServiceApprovals.shared
        let address = ServiceApprovals.Address(service.store, task: UUID(), device: fixture.peer)
        let prompt = ServiceApprovalPrompt(id: UUID(), operationID: UUID(), provider: "Fixture", account: "Synthetic",
            tool: "read", message: "Preview", question: "Proceed?",
            choices: [.init(id: "allow", label: "Once", persistent: false, denies: false)],
            expiresAt: .now.addingTimeInterval(30))
        let waiting = Task { try await approvals.ask(prompt, at: address, check: {}) }
        let timeout = Task {
            try await Task.sleep(for: .seconds(5))
            waiting.cancel()
        }
        defer { waiting.cancel(); timeout.cancel() }
        for _ in 0..<100 {
            if await approvals.prompt(at: address) != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await approvals.prompt(at: address) == prompt)
        #expect(await service.store.snapshot().context.resourceChoices[ticket] != nil)
        _ = try await service.revoke(fixture.peer, deviceID: fixture.owner)
        #expect(try await waiting.value == nil)
        #expect(!waiting.isCancelled)
        #expect(await service.store.snapshot().context.resourceChoices[ticket] == nil)
    }
}

extension WorkspaceDeviceAuthorizationTests {
    @Test(arguments: ["componentApproval", "componentUnknown"])
    func generalRetryCannotBypassReviewFromAnotherDevice(_ reason: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let message = NewMessage(text: "Fixture", modelID: f.model.id, approveCloud: nil,
                                 cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
                                 toolkitResourceID: nil, toolkitMailAccountID: nil)
        let submitted = try await f.service.message(in: f.chat.id, input: message, deviceID: f.owner)
        let task = try #require(submitted.tasks.first?.id)
        try await f.service.store.update { state in
            state.transitionRun(at: 0, to: .waiting)
            state.runs[0].error = reason
            state.context.replyRevision = state.app.revision + 1
            state.revise()
        }
        do {
            _ = try await f.service.resumeTask(task, deviceID: f.peer)
            Issue.record("Retry bypassed the component review.")
        } catch let error as Abort {
            #expect(error.status == .conflict)
            #expect(error.reason == "Review this component action and its status in task details.")
        }
        #expect(await f.service.store.snapshot().runs.first?.status == .waiting)
    }
}

extension WorkspaceDeviceAuthorizationTests {
    @Test func revocationBlocksOldSharingRequestsAndLeavesHistoricalDataAlone() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let server = try await service(at: root)
        let a = try await server.pair(code: server.host.createInvite(), name: "A").deviceID
        let b = try await server.pair(code: server.host.createInvite(), name: "B").deviceID
        let c = try await server.pair(code: server.host.createInvite(), name: "C").deviceID
        let area = Area(name: "History", icon: .folder, sortOrder: 0)
        let gateway = OperationGateway(registry: ComponentRegistry(workspace: server.host.directory))
        let listing = CJ.object(["action": .string("shares"), "area": .id(area.id)])
        let before = try await server.store.update { state in
            state.app.areas.append(area)
            state.legacy.fields["components.shares"] = .array([
                .string(UUID().uuidString), .object(["grantor": .string(b.uuidString)])
            ])
            return state.contextRevision ?? 0
        }
        let empty = try await gateway.manage(listing, device: b, service: server)
        #expect(empty["outgoing"] == .array([]))
        _ = try await server.revoke(b, deviceID: c)
        let state = await server.store.snapshot()
        #expect(state.components.shares == nil)
        #expect((state.contextRevision ?? 0) == before)
        #expect(state.legacy.fields["components.shares"]?.hasContent == true)
        do {
            _ = try await gateway.manage(listing, device: b, service: server)
            Issue.record("A revoked device opened the retired index.")
        } catch let error as Abort { #expect(error.status == .unauthorized) }
        #expect(try await gateway.manage(listing, device: a, service: server) == empty)
    }
}
