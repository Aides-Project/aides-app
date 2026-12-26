import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor struct ContextArtworkTests {
    private let area = UUID()
    private let project = UUID()
    private let workspace = UUID()
    private let device = UUID()

    @Test func projectEntryAndHistoryKeepArtworkWithTheRefreshedDirectory() async throws {
        let seed = try #require(await CenterSeed.load(locale: ccText("en", "zh")))
        let row = try #require(seed.index.items("entries").first)
        let entry = row.updating("repository", .string("Aides-Project/comp-" + row.fieldID))
        let host = ComponentUpdateHost(workspace: workspace, device: device, address: "localhost", reset: 1)
        let installation = UUID().uuidString

        // Same host, revision and installation ID. A different generation
        // makes any accidental reuse of the other directory observable.
        func reader(_ scope: UUID?) -> ComponentClient {
            let generation = UUID().uuidString
            let item = entry.updating("id", .string(installation)).updating("manifest", row)
                .updating("generation", .string(generation)).updating("source", .string("github"))
                .updating("official", .bool(true))
            let selection = ComponentJSON.object(["status": .string("installed"),
                "installation": .string(installation), "generation": .string(generation)])
            let snapshot = ComponentJSON.object([
                "workspaceID": .string(workspace.uuidString), "deviceID": .string(device.uuidString),
                "revision": .number(7), "catalogRevision": .number(1), "centerVersion": .number(1),
                "entries": .array([entry]), "installations": .array([item]),
                "selections": .object([row.fieldID: selection])
            ])
            return ComponentClient(area: area, project: scope) { payload in
                switch payload["action"]?.stringValue {
                case "catalog":
                    #expect(payload["area"] == .string(area.uuidString))
                    #expect(payload["project"] == scope.map { .string($0.uuidString) })
                case "revision", "index": break
                case "center": throw ServerError.invalidResponse // Offline after index verification.
                default: Issue.record("Unexpected request in project settings")
                }
                return snapshot
            }
        }

        let parent = reader(nil)
        let child = reader(project)
        let media = CenterMedia(pipeline: ImagePipeline(store: ImageStore(directory: nil)))
        defer { media.reset() }
        var history = ManagementHistory(entry: ContextPage.entry(project: project, initialComponents: false, installation: nil))
        for expected in [child, parent, child, parent] {
            let active = try #require(history.page.directory(area: area, project: project, client: parent, projectClient: child))
            #expect(active === expected)
            await active.refresh()
            let request = try #require(ComponentArtworkRequest(client: active, host: host))
            await request.load(client: active, media: media, scale: 2) { host }
            let item = try #require(active.installations.first)
            #expect(media.hasArt(for: media.entry(for: item), kind: "color"))
            if parent.revision == nil {
                #expect(active === child)
                let opened = history.leave(.page(.components), available: { _ in true })
                #expect(opened)
            } else {
                let other = active === parent ? child : parent
                let unrelated = try #require(other.installations.first)
                #expect(media.entry(for: unrelated) == nil)
                let target = try #require(history.target(active === parent ? .back : .forward, available: { _ in true }))
                let moved = history.leave(target, available: { _ in true })
                #expect(moved)
            }
        }
    }

    @Test func absentOrMismatchedProjectNeverUsesParentArtwork() {
        let parent = ComponentClient(area: area) { _ in throw ServerError.invalidResponse }
        let child = ComponentClient(area: area, project: project) { _ in throw ServerError.invalidResponse }
        let page = ContextPage.projectComponents
        #expect(page.directory(area: area, project: project, client: parent, projectClient: nil) == nil)
        #expect(page.directory(area: area, project: nil, client: parent, projectClient: child) == nil)
        #expect(page.directory(area: UUID(), project: project, client: parent, projectClient: child) == nil)
        #expect(page.directory(area: area, project: UUID(), client: parent, projectClient: child) == nil)
        #expect(ContextPage.components.directory(area: area, project: project, client: child, projectClient: child) == nil)
        for other in [ContextPage.projectMemory, .checks] {
            #expect(other.directory(area: area, project: project, client: parent, projectClient: child) == nil)
        }
    }
}
