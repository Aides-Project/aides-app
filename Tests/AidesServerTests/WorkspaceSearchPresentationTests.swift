import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct WorkspaceSearchPresentationTests {
    @Test func externalMetadataSeparatesOnlyHostFields() throws {
        let source = WorkspaceSource(workspace: UUID(), area: UUID(), kind: .external,
                                     id: UUID(), version: 7, fingerprint: "synthetic")
        let candidate = WorkspaceCandidate(source: source, title: "Notes · 计划",
            fields: .init(["Ada · Lin", "2026-12-27"]))
        #expect(candidate.excerpt == "Ada · Lin · 2026-12-27")
        #expect(candidate.pageExcerpt == "Ada · Lin\n2026-12-27")
        #expect(try candidate.preview(forPage: true) == "Notes · 计划\nAda · Lin\n2026-12-27")
        #expect(try candidate.preview(forPage: false) == "Notes · 计划\nAda · Lin · 2026-12-27")
        let original = WorkspaceCandidate(source: source, title: candidate.title, excerpt: "A · B\ny · z")
        #expect(original.pageExcerpt == original.excerpt)
    }

    @Test func runPresentationPreservesLegacyFingerprintAndRedaction() async throws {
        var state = ServerState()
        let workspace = UUID()
        state.workspaceID = workspace
        let peer = PairedDevice(name: "Peer")
        state.app.devices = [peer]
        var chat = Chat(title: "Not a public title", role: .task)
        let message = Message("Not a public message", role: .user)
        chat.messages = [message]
        state.app.chats = [chat]
        var run = Run(chatID: chat.id, input: message, modelID: nil)
        run.status = .failed
        run.error = "Untrusted provider text"
        state.runs = [run]
        let draft = OptionsRequest(chat)
        let caller = WorkspaceCaller.page(device: peer.id, draft: draft)
        let gateway = OperationGateway(registry: ComponentRegistry(workspace:
            FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)))
        let search = WorkspaceSearchRequest(workspace: workspace, draft: draft, query: "failed", kind: .run)
        let page = try await gateway.searchWorkspace(search, caller: caller, in: state)
        let hit = try #require(page.hits.first)
        let summary = run.summary()
        let error = try #require(summary.error)
        let legacy = try TaskBasis.fingerprint([summary.title, "failed · " + error, run.id.uuidString,
            chat.id.uuidString, "", "", TaskBasis.fingerprint(summary.updatedAt)])
        #expect(hit.source.fingerprint == legacy)
        #expect(hit.source.localOnly)
        #expect(hit.excerpt == "failed\n" + error)
        #expect(!hit.excerpt.contains("Untrusted"))
        let preview = try await gateway.readWorkspace(hit.source, caller: caller, in: state)
        #expect(preview == "Reply\n" + hit.excerpt)
    }

    @Test func pairedRuleSearchSeparatesStatusAndBudgetWithoutRewritingTitle() async throws {
        let fixture = try await AutomationAuthorizationTests.Fixture()
        defer { fixture.dispose() }
        var state = await fixture.service.store.snapshot()
        var create = fixture.request
        create["name"] = .string("Review · 复核")
        try state.editAutomation(.object(create), device: fixture.creator.id)
        let rule = try state.automation(try #require(state.components.rules.values.first))
        let gateway = OperationGateway(registry: ComponentRegistry(workspace: fixture.service.host.directory))
        let draft = OptionsRequest(Chat(title: "Home", role: .task))
        let search = WorkspaceSearchRequest(workspace: fixture.workspace, draft: draft, query: "Review", kind: .rule)
        for device in [fixture.creator.id, fixture.manager.id] {
            let caller = WorkspaceCaller.page(device: device, draft: draft)
            let page = try await gateway.searchWorkspace(search, caller: caller, in: state)
            let hit = try #require(page.hits.first)
            #expect(hit.title == "Review · 复核")
            #expect(hit.excerpt == "ready\n\(rule.spent)/\(rule.budget)")
            let preview = try await gateway.readWorkspace(hit.source, caller: caller, in: state)
            #expect(preview == rule.name + "\n" + hit.excerpt)
        }
    }

    #if DEBUG
    @Test func listingPermissionShowsSizeWithoutRepeatingNameOrReadingBody() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try await FileSaveFixture.make(root, grants: ["list"])
        let service = fixture.service
        let gateway = OperationGateway(registry: ComponentRegistry(workspace: service.host.directory))
        let state = await service.store.snapshot()
        let draft = OptionsRequest(Chat(title: "Home", role: .task))
        let caller = WorkspaceCaller.page(device: fixture.second, draft: draft)
        let query = WorkspaceSearchRequest(workspace: try #require(state.workspaceID), draft: draft,
                                           query: "a.txt", kind: .file)
        let page = try await gateway.searchWorkspace(query, caller: caller, in: state,
                                                     host: service.host, store: service.store)
        let hit = try #require(page.hits.first)
        #expect(hit.title == "a.txt" && hit.excerpt == "3 B")
        let preview = try await gateway.readWorkspace(hit.source, caller: caller, in: state,
                                                       host: service.host, store: service.store)
        #expect(preview == "a.txt\n3 B")
    }
    #endif
}
