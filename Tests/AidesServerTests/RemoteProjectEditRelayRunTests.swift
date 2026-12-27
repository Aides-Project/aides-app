import AidesCore
import Foundation
import Testing
@testable import AidesServer

/// In-process paired relay, separate synthetic host and resource trees. A
/// separate helper process owns the actual writes, journal and readback.
struct RemoteProjectEditRelayRunTests {
    typealias Session = RemoteProjectEditRunTests.Session
    struct Device: Sendable {
        let store: StateStore<ServerState>
        let caller: WorkspaceSession
        let grant: ProjectEditGrant
        let selection: UUID
        let root: ComponentFilePin
        let storage: URL

        init(_ f: OperationFixture, _ session: Session, folder: URL) async throws {
            store = f.service.store
            grant = session.grant
            selection = try #require(grant.remoteSelection)
            let state = await store.snapshot()
            let digest = try #require(state.tokenOwners.first { $0.value == f.peer }?.key)
            caller = WorkspaceSession(workspace: grant.workspace, device: f.peer, credential: digest)
            root = try .choose(folder, directory: true)
            storage = f.root.appending(path: "vault/\(grant.workspace.uuidString)/\(f.peer.uuidString)")
            try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            _ = try await store.deviceEditCall(.inventory(grant.workspace, [selection], [selection]), caller: caller)
        }

        func listen() async throws -> Int {
            var permits = 0
            while !Task.isCancelled {
                guard case .job(let job) = try await store.nextDeviceEdit(caller) else {
                    do { try await Task.sleep(for: .milliseconds(10)) } catch { break }
                    continue
                }
                do {
                    let request = RemoteEditDiskRequest(job: job, directory: storage, workspace: grant.workspace,
                        area: grant.area, project: grant.project, target: caller.device, selection: selection,
                        root: root, access: grant.binding.access)
                    let command = try AppJSON.decoder().decode(RemoteDiskCommand.self, from: job.payload)
                    let bytes: Data
                    switch command {
                    case .apply, .history:
                        bytes = try await RemoteEditDiskProcess.exchange(request) { id, item, fingerprint in
                            guard id == job.id,
                                  let permit = try await store.deviceEditCall(.permit(id, item, fingerprint), caller: caller)
                            else { throw ProjectIO.changed }
                            permits += 1
                            return permit
                        }
                    default:
                        // The same read-only helper entry must never issue a permit.
                        bytes = try RemoteEditDisk(request).perform()
                    }
                    if case .history(let history) = command {
                        let data = String(decoding: bytes, as: UTF8.self).replacingOccurrences(of: "\\/", with: "/")
                        #expect(!data.contains(root.root.path))
                        #expect(!data.contains(caller.credential))
                        if case .page = history.action {
                            // A separate, authorized detail request can display text.
                        } else {
                            #expect(!data.contains("Unrelated change"))
                            #expect(!data.contains("Untouched"))
                        }
                    }
                    let delivered = try await store.deviceEditCall(.deliver(job.id, bytes), caller: caller)
                    #expect(delivered == .accepted(job.id))
                } catch {
                    _ = try? await store.deviceEditCall(.deliver(job.id, nil), caller: caller)
                    throw error
                }
            }
            return permits
        }
    }

    @Test(arguments: [ProjectEditMode.direct, .ask])
    func remoteWritesOnceAndResumesFromDurableEvidence(_ mode: ProjectEditMode) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let session = try await Session(f, mode: mode)
        let store = f.service.store, gateway = session.gateway, run = session.claim.run.id
        let operation = try ProjectToolEdit.operation(run: run)
        let folder = f.root.appending(path: "other/Project")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let host = f.folder.appending(path: "daily.md"), remote = folder.appending(path: "daily.md")
        let original = Data("Day 1\r\nUntouched\n".utf8)
        try original.write(to: host)
        try original.write(to: remote)
        let device = try await Device(f, session, folder: folder)
        let listener = Task { try await device.listen() }
        do {
            let previous = try await gateway.runProjectEdits(claim: session.claim, model: f.model, store: store,
                                                              operation: operation, commands: nil)
            #expect(previous == nil)
            let offer = try await gateway.projectToolOffer(claim: session.claim, model: f.model, store: store)
            let edit = #"{"offer":"\#(offer.nonce)","edits":[{"op":"modify","ref":"F1","old":"1","new":"2"}]}"#
            let commands = try offer.commands(from: edit, run: run, intent: session.intent,
                                              grant: session.grant, limitedTo: nil)
            #expect(commands.first?.source.local == nil)
            let current: ClaimedReply
            if mode == .ask {
                await #expect(throws: ApprovalWait.self) {
                    try await gateway.runProjectEdits(claim: session.claim, model: f.model, store: store,
                                                      operation: operation, commands: commands)
                }
                #expect(try Data(contentsOf: remote) == original)
                let result = try await store.routedEditResult(run, device: f.peer).summary
                let review = try #require(result.reviews.first)
                let approve = ProjectEditReviewRequest(revision: result.revision, id: review.id,
                    fingerprint: review.fingerprint, sequence: review.sequence, selected: review.selected)
                let saved = try await store.routedEditResult(run, device: f.peer, command: .decide(approve)).summary
                #expect(saved.files.map(\.status) == [.verified])
                current = try #require(try await store.claimQueuedReply())
                #expect(current.owner.attemptID != session.claim.owner.attemptID)
            } else {
                let saved = try await gateway.runProjectEdits(claim: session.claim, model: f.model, store: store,
                                                              operation: operation, commands: commands)
                #expect(saved?.items.map(\.status) == [.verified])
                current = session.claim
            }
            let latest = try await gateway.runProjectEdits(claim: current, model: f.model, store: store,
                                                           operation: operation, commands: nil)
            #expect(latest?.items.map(\.status) == [.verified])
            #expect(try Data(contentsOf: host) == original)
            #expect(try Data(contentsOf: remote) == Data("Day 2\r\nUntouched\n".utf8))
            listener.cancel()
            #expect(try await listener.value == 1)
        } catch {
            listener.cancel()
            _ = try await listener.value
            throw error
        }
    }
}
