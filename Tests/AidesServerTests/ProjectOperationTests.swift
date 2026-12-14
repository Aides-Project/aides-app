import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct OperationFixture {
    let root: URL
    let service: AidesService
    let owner: UUID
    let peer: UUID
    let project: Project
    let chat: Chat
    let model: ModelProfile
    let folder: URL

    init(platform: ProjectPlatform = .trustedMac, reports: Bool = true) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let host = try Host(environment: ["AIDES_DATA_DIR": root.appending(path: "data").path,
                                          "AIDES_MODEL_CACHE_DIR": root.appending(path: "weights").path])
        let service = try await AidesService(host: host)
        let owner = try await service.pair(code: host.createInvite(), name: "Host").deviceID
        let peer = try await service.pair(code: host.createInvite(), name: "Peer").deviceID
        let area = Area(name: "Coding", icon: .hammer, sortOrder: 0)
        let project = Project(name: "Synthetic", areaID: area.id)
        let chat = Chat(title: "Check", role: .task, projectID: project.id, areaID: area.id)
        let model = ModelProfile(name: "Local", kind: .mock, endpoint: "", model: "context-fixture")
        try await service.store.update { state in
            state.app.models = [model]
            state.app.areas = [area]
            state.app.projects = [project]
            state.app.chats = [chat]
            state.revise()
        }
        let folder = root.appending(path: "Project")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try Data("test 4 -eq $((2+2))\nprintf 'verified\\n'\n".utf8).write(to: folder.appending(path: "check.sh"))
        let choice = ProjectFolderChoice(project: project.id, area: area.id, device: owner, folder: folder,
                                         platform: platform, canReport: reports, previous: nil)
        let ticket = try choice.stage(in: host.directory)
        _ = try await service.setFolder(project.id, change: .init(ticket: ticket), device: owner)
        self.root = root
        self.service = service
        self.owner = owner
        self.peer = peer
        self.project = project
        self.chat = chat
        self.model = model
        self.folder = folder
    }

    func cleanup() { try? FileManager.default.removeItem(at: root) }
}

struct ProjectOperationTests {
    @Test func hostFolderAndExplicitFullAccessAreVersionedAndPrivate() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let state = await f.service.store.snapshot()
        let binding = try #require(state.chatState.projects.first?.checkBinding)
        #expect(state.app.projects.first?.checkBinding == nil)
        #expect(!String(decoding: try AppJSON.encoder().encode(state.chatState), as: UTF8.self).contains(f.folder.path))
        await #expect(throws: (any Error).self) {
            try await f.service.setApproval(f.chat.id, change: .init(mode: .full, previous: nil, confirmed: false), device: f.owner)
        }
        let edit = ChangeApproval(mode: .full, previous: nil, confirmed: true)
        _ = try await f.service.setApproval(f.chat.id, change: edit, device: f.owner)
        await #expect(throws: (any Error).self) {
            try await f.service.setApproval(f.chat.id, change: edit, device: f.peer)
        }
        let reopened = try await AidesService(host: f.service.host)
        #expect(await reopened.store.snapshot().app.chats.first?.approval?.mode == .full)
        let result = try await reopened.setFolder(f.project.id, change: .init(remove: binding.id), device: f.owner)
        #expect(result.projects.first?.checkBinding == nil)
        #expect(FileManager.default.fileExists(atPath: f.folder.appending(path: "check.sh").path))
    }

    @Test func remoteRequestsCannotSupplyPathsOrStealAStagedBinding() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let bad = #"{"binding":"00000000-0000-0000-0000-000000000001","runCheck":true,"argv":["-c"]}"#
        #expect(throws: (any Error).self) { try JSONDecoder().decode(ProjectIntent.self, from: Data(bad.utf8)) }
        let choice = ProjectFolderChoice(project: f.project.id, area: try #require(f.project.areaID), device: f.owner,
                                         folder: f.folder, platform: .trustedMac, canReport: false, previous: nil)
        let ticket = try choice.stage(in: f.service.host.directory)
        await #expect(throws: (any Error).self) {
            try await f.service.setFolder(f.project.id, change: .init(ticket: ticket), device: f.peer)
        }
    }
}

extension ProjectOperationTests {
    @Test(arguments: ProjectPlatform.allCases)
    func aFullGrantCannotChangeIsolationOrCrossIntoAnotherArea(_ platform: ProjectPlatform) async throws {
        let f = try await OperationFixture(platform: platform)
        defer { f.cleanup() }
        let app = try await f.service.setApproval(f.chat.id, change: .init(mode: .full, previous: nil, confirmed: true),
                                                  device: f.owner)
        let state = await f.service.store.snapshot()
        let binding = try #require(app.projects.first?.checkBinding)
        let chat = try #require(app.chats.first)
        let intent = ProjectIntent(binding: binding.id, policy: chat.approval?.version, runCheck: true, report: "audit.md")
        let policy = Policy()
        let plan = try policy.freeze(intent, chat: chat, model: f.model, in: state, reviewer: nil)
        let verdict = policy.rule(plan.operations[1], plan: plan, binding: binding)
        switch platform {
        case .trustedMac: #expect(verdict == .routine)
        case .untrustedMac: #expect(verdict == .blocked)
        case .linux: #expect(verdict == .human)
        }
        let other = Chat(title: "Other", role: .task, areaID: UUID())
        #expect(throws: (any Error).self) { try policy.freeze(intent, chat: other, model: f.model, in: state, reviewer: nil) }
        for path in ["../out.md", "/private/tmp/out.md", "test.md\n", "a/b.md", ".env", "check.sh"] {
            let unsafe = ProjectIntent(binding: binding.id, policy: chat.approval?.version, runCheck: true, report: path)
            #expect(throws: (any Error).self) { try policy.freeze(unsafe, chat: chat, model: f.model, in: state, reviewer: nil) }
        }
    }
}
