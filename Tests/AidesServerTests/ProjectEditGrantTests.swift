import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct ProjectEditGrantTests {
    private let direct = ProjectEditAccess(mode: .direct, recursive: true)

    @Test func independentGrantSurvivesSerializationAndNeverGrantsScriptAccess() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await f.registerResourceHost()
        let workspace = f.service.host.directory
        let folder = f.root.appending(path: "没有脚本")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let pin = try ComponentFilePin.choose(folder, directory: true)
        var state = await f.service.store.snapshot()
        #expect(state.checkFolders?[f.project.id]?.binding.canReport == true)
        #expect(throws: (any Error).self) {
            try Policy().editGrant(project: f.project.id, device: f.peer, state: state, workspace: workspace)
        }
        state.checkFolders = nil
        let saved = try state.setProjectEditAccess(project: f.project.id, device: f.peer, target: f.owner,
                                                   previous: nil, root: pin, access: direct, workspace: workspace)
        let binding = try #require(saved)
        #expect(binding.folder == "没有脚本")
        #expect(binding.target == f.owner)
        let wire = String(decoding: try AppJSON.encoder().encode(binding), as: UTF8.self)
        #expect(!wire.contains(f.root.lastPathComponent))
        #expect(!wire.contains(pin.identity))
        #expect(state.chatState.projects.first?.checkBinding == nil)
        let restarted = try AppJSON.decoder().decode(ServerState.self, from: AppJSON.encoder().encode(state))
        for actor in [f.owner, f.peer] {
            let restored = try Policy().editGrant(project: f.project.id, device: actor, state: restarted,
                                                  workspace: workspace, revision: binding.revision)
            #expect(restored.requester == f.peer)
            #expect(restored.grantor == f.owner)
            #expect(restored.root == pin)
        }
        #expect(throws: (any Error).self) {
            try Policy().editGrant(project: f.project.id, device: UUID(), state: restarted, workspace: workspace)
        }
        #expect(throws: (any Error).self) {
            try state.setProjectEditAccess(project: f.project.id, device: f.peer, target: f.peer,
                                           previous: binding.revision, root: nil, access: direct, workspace: workspace)
        }
        var moved = state
        moved.devices?.host = f.peer
        moved.devices?.host = f.owner
        #expect(moved.editFolders?[f.project.id] == nil)
        #expect(moved.editRevisions?[f.project.id] != binding.revision)
    }

    @Test func staleReadOnlyAndRevokedGrantsCannotUseLegacyProposals() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await f.registerResourceHost()
        let workspace = f.service.host.directory
        let (gateway, initial, run) = try await f.editContext()
        var state = initial
        let pin = try ComponentFilePin.choose(f.folder, directory: true)
        let items = [ProjectEditInput(kind: .create, name: "report.txt", text: "test")]
        let legacy = try f.editPlan(items, gateway: gateway, state: state, run: run)
        let first = try state.setProjectEditAccess(project: f.project.id, device: f.peer, target: f.owner,
                                                   previous: nil, root: pin, access: direct, workspace: workspace)
        let enabled = try #require(first)
        #expect(throws: (any Error).self) { try gateway.reviewEdits(legacy, device: f.peer, state: state) }
        let pending = try f.editPlan(items, gateway: gateway, state: state, run: run)
        #expect(pending.decision == nil)
        let restricted = try state.setProjectEditAccess(project: f.project.id, device: f.owner, target: f.owner,
            previous: enabled.revision, root: nil, access: .init(mode: .readOnly, recursive: true), workspace: workspace)
        #expect(throws: (any Error).self) { try f.editPlan(items, gateway: gateway, state: state, run: run) }
        #expect(throws: (any Error).self) {
            try state.setProjectEditAccess(project: f.project.id, device: f.peer, target: f.owner,
                                           previous: enabled.revision, root: nil, access: direct, workspace: workspace)
        }
        let again = try state.setProjectEditAccess(project: f.project.id, device: f.peer, target: f.owner,
            previous: restricted?.revision, root: nil, access: direct, workspace: workspace)
        #expect(again?.revision != enabled.revision)
        #expect(throws: (any Error).self) { try gateway.reviewEdits(pending, device: f.peer, state: state) }
        #expect(throws: (any Error).self) {
            try Policy().editGrant(project: f.project.id, device: f.owner, state: state,
                                   workspace: workspace, revision: enabled.revision)
        }
        let deny = ProjectEditAccess(mode: .ask, recursive: true, exclusions: ["REPORT.txt"])
        let blocked = try state.setProjectEditAccess(project: f.project.id, device: f.owner, target: f.owner,
            previous: again?.revision, root: nil, access: deny, workspace: workspace)
        #expect(throws: (any Error).self) { try f.editPlan(items, gateway: gateway, state: state, run: run) }
        try state.setProjectEditAccess(project: f.project.id, device: f.peer, target: f.owner,
                                       previous: blocked?.revision, root: nil, access: nil, workspace: workspace)
        #expect(throws: (any Error).self) { try f.editPlan(items, gateway: gateway, state: state, run: run) }
        #expect(!FileManager.default.fileExists(atPath: f.folder.appending(path: "report.txt").path))
    }

    @Test func protectedAndReplacedRootsAreUnavailableButCanBeRevoked() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await f.registerResourceHost()
        let workspace = f.service.host.directory
        var state = await f.service.store.snapshot()
        for url in [workspace, f.root] {
            let forbidden = try ComponentFilePin.choose(url, directory: true)
            #expect(throws: (any Error).self) {
                try state.setProjectEditAccess(project: f.project.id, device: f.peer, target: f.owner,
                                               previous: nil, root: forbidden, access: direct, workspace: workspace)
            }
        }
        let saved = try state.setProjectEditAccess(project: f.project.id, device: f.peer, target: f.owner,
            previous: nil, root: .choose(f.folder, directory: true), access: direct, workspace: workspace)
        try FileManager.default.moveItem(at: f.folder, to: f.root.appending(path: "original"))
        try FileManager.default.createDirectory(at: f.folder, withIntermediateDirectories: false)
        #expect(throws: (any Error).self) {
            try Policy().editGrant(project: f.project.id, device: f.owner, state: state, workspace: workspace)
        }
        try state.setProjectEditAccess(project: f.project.id, device: f.peer, target: f.owner,
                                       previous: saved?.revision, root: nil, access: nil, workspace: workspace)
        #expect(state.editFolders?[f.project.id] == nil)
    }

    @Test func onlyExplicitAskingTightensAnOrdinaryDirectGrant() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await f.registerResourceHost()
        let workspace = f.service.host.directory
        var state = await f.service.store.snapshot()
        let saved = try state.setProjectEditAccess(project: f.project.id, device: f.peer, target: f.owner,
            previous: nil, root: .choose(f.folder, directory: true), access: direct, workspace: workspace)
        let policy = Policy()
        let grant = try policy.editGrant(project: f.project.id, device: f.owner, state: state, workspace: workspace)
        func rule(_ authority: ProjectEditGrant, _ setting: ApprovalSetting? = nil, risk: ProjectEditRisk = .ordinary,
                  kind: ProjectEditKind = .create) throws -> OperationRule {
            let item = ProjectEditItem(id: UUID(), kind: kind, name: "lib/text.txt", destination: nil,
                                       before: nil, after: "A", beforeDigest: nil, afterDigest: "test",
                                       beforeBytes: 0, afterBytes: 1, status: .pending)
            return try policy.editRule(grant: authority, setting: setting, items: [item], risk: risk)
        }
        #expect(try rule(grant) == .routine)
        #expect(try rule(grant, .init(.ask)) == .human)
        #expect(try rule(grant, .init(.full), risk: .review) == .human)
        #expect(try rule(grant, .init(.delegate), risk: .blocked) == .blocked)
        #expect(try rule(grant, .init(.full), kind: .delete) == .human)
        var revision = saved?.revision
        for mode in [ProjectEditMode.ask, .readOnly] {
            let changed = try state.setProjectEditAccess(project: f.project.id, device: f.owner, target: f.owner,
                previous: revision, root: nil, access: .init(mode: mode, recursive: true), workspace: workspace)
            revision = changed?.revision
            let live = try policy.editGrant(project: f.project.id, device: f.peer, state: state, workspace: workspace)
            #expect(try rule(live, .init(.full)) == (mode == .ask ? .human : .blocked))
        }
    }
}
