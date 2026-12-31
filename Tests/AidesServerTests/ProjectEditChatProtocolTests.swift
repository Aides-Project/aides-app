import AidesCore
import Foundation
import Testing
import Vapor
@testable import AidesServer

/// Exercise the authenticated route, not a task-local simulation of a turn.
/// Run in separate processes with and without AIDES_DISABLE_PRESENTATION=1.
struct ProjectEditChatProtocolTests {
    @Test(arguments: ["all", "no-base", "no-turn", "no-edit", "duplicate-turn", "future-base", "old-thread"])
    func reviewAndRecoveryMustBeNegotiatedBeforeAdmission(_ scenario: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await f.registerResourceHost()
        let peer = try await f.service.pair(code: f.service.host.createInvite(), name: "Reading")
        let workspace = f.service.host.directory
        let root = try ComponentFilePin.choose(f.folder, directory: true)
        let grant = try await f.service.store.update { state in
            state.checkFolders = nil
            try state.setProjectEditAccess(project: f.project.id, device: f.owner, target: f.owner,
                previous: nil, root: root, access: .init(mode: .direct, recursive: true), workspace: workspace)
            state.revise()
            return try Policy().editGrant(project: f.project.id, device: peer.deviceID, state: state, workspace: workspace)
        }
        let name = "daily.md"
        let file = f.folder.appending(path: name)
        let bytes = Data("Original title\r\nSecond line".utf8)
        let updated = "Updated title\r\nSecond line"
        try bytes.write(to: file)
        let modelRoute = try #require(ChatModelRoute(f.model, in: await f.service.store.snapshot().app))
        let input = NewMessage(text: "Edit daily.md to change the title.", modelID: f.model.id, approveCloud: false,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
            toolkitResourceID: nil, toolkitMailAccountID: nil, expectedRoute: modelRoute, requestID: UUID())
        let eligible = ChatProjection.available && scenario == "all"
        let app = try await Application.make(.testing)
        do {
            configureRoutes(app, service: f.service)
            var headers = HTTPHeaders()
            headers.bearerAuthorization = .init(token: peer.token)
            if scenario != "no-base" {
                headers.add(name: ChatPresentationProtocol.header, value: scenario == "future-base" ? "2" : "1")
            }
            if scenario != "no-turn" && scenario != "old-thread" {
                headers.add(name: ChatPresentationProtocol.turnHeader, value: "1")
            }
            if scenario == "duplicate-turn" { headers.add(name: ChatPresentationProtocol.turnHeader, value: "1") }
            if scenario != "no-edit" { headers.add(name: ProjectEditProtocol.header, value: "1") }
            let route = scenario == "old-thread" ? "threads" : "chats"
            let path = "/api/v1/\(route)/\(f.chat.id)/messages"
            let request = Request(application: app, method: .POST, url: URI(string: path), headers: headers,
                collectedBody: ByteBuffer(bytes: try AppJSON.encoder().encode(input)), on: app.eventLoopGroup.next())
            let response = try await app.responder.current.respond(to: request).get()
            try #require(response.status == .ok)
            #expect(response.headers[ProjectEditProtocol.header] == (eligible ? ["1"] : []))
        } catch {
            try? await app.asyncShutdown()
            throw error
        }
        try await app.asyncShutdown()
        let ordinary = await f.service.store.snapshot()
        let run = try #require(ordinary.runs.last)
        #expect(run.editSeal == nil && ordinary.context.requests[run.id]?.editIntent == nil)
        // Headers negotiate a UI, not a write grant. Exercise an *existing*
        // pre-upgrade record independently of the HTTP submission.
        if eligible { try await f.restoreSealedEdit(.files(.modify, [name])) }
        let claim = try #require(try await f.service.store.claimQueuedReply())
        let pin = try #require(await f.service.store.snapshot().context.requests[claim.run.id])
        #expect((pin.editIntent != nil) == eligible)
        #expect((claim.run.editSeal != nil) == eligible)
        // Attempt even a correctly versioned command on an ineligible claim.
        let command = ProjectToolEdit(input: .init(kind: .modify, name: name, text: updated),
            source: try ProjectEditTarget.read(grant: grant, path: name).target, destination: nil)
        let gateway = OperationGateway(registry: ComponentRegistry(workspace: workspace))
        let operation = try ProjectToolEdit.operation(run: claim.run.id)
        if eligible {
            try checkLegacyIntent(in: await f.service.store.snapshot(), claim: claim, workspace: workspace)
            let plan = try await gateway.runProjectEdits(claim: claim, model: f.model, store: f.service.store,
                                                         operation: operation, commands: [command])
            #expect(plan?.items.first?.status == .verified)
        } else {
            await #expect(throws: (any Error).self) {
                try await gateway.runProjectEdits(claim: claim, model: f.model, store: f.service.store,
                                                  operation: operation, commands: [command])
            }
        }
        #expect(try Data(contentsOf: file) == (eligible ? Data(updated.utf8) : bytes))
    }

    /// A pending request persisted before chat capability checks can still
    /// prove its old source. It cannot acquire new write authority on restart.
    private func checkLegacyIntent(in snapshot: ServerState, claim: ClaimedReply, workspace: URL) throws {
        var state = snapshot
        let index = try claim.index(in: state)
        var run = state.runs[index]
        var request = try #require(state.context.requests[run.id])
        let current = try #require(request.editIntent)
        let data = try AppJSON.encoder().encode(current)
        var fields = try AppJSON.decoder().decode([String: ComponentJSON].self, from: data)
        let version = fields.removeValue(forKey: "turnVersion")
        #expect(version == .string(ChatPresentationProtocol.turnVersion))
        let old = try AppJSON.encoder().encode(fields)
        let legacy = try AppJSON.decoder().decode(ProjectEditIntent.self, from: old)
        request.editIntent = legacy
        run.editSeal = try TaskBasis.fingerprint(fields)
        state.runs[index] = run
        state.context.requests[run.id] = request
        try run.checkAuthority(request)
        #expect(throws: (any Error).self) {
            try legacy.validate(request: request, run: run, state: state, workspace: workspace)
        }
    }
}
