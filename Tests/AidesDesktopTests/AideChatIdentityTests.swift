import AidesCore
import Foundation
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct AideChatIdentityTests {
    @Test func searchAndArchiveDistinguishAnOrdinaryChatWithTheSameTitle() throws {
        let aide = Chat.aide(name: "Atlas", modelID: UUID(), greeting: "Hello")
        let ordinary = Chat(title: aide.title, role: .task)
        let workspace = Workspace(preview: true)
        workspace.state.chats = [aide, ordinary]

        let hits = matchingChats(workspace.state.chats, query: " atlas ")
        #expect(hits.map(\.id) == [ordinary.id, aide.id])
        let context = ChatSearchContext(chats: hits, projects: [])
        #expect(context[aide] != context[ordinary])
        #expect(WorkspaceLocation.searchDestination(chat: aide.id, in: workspace.state) == .home)
        #expect(ChatSettingRequest(.archive(chat: aide.id, area: nil, project: nil), in: workspace) == nil)
        let archive = try #require(ChatSettingRequest(.archive(chat: ordinary.id, area: nil, project: nil), in: workspace))
        #expect(archive.current(in: workspace))
        #expect(ChatSettingRequest(.preference, in: workspace) != nil)
        #expect(ChatMenuTarget(aide, in: workspace).current(in: workspace))
    }

    @Test func changedIdentityInvalidatesAnAlreadyOpenMenuAndArchiveSheet() throws {
        let aide = Chat.aide(name: "Aide", modelID: UUID(), greeting: "Hello")
        var prior = Chat(title: aide.title, role: .task, id: aide.id)
        prior.modelID = aide.modelID
        let workspace = Workspace(preview: true)
        workspace.state.chats = [prior]
        let menu = ChatMenuTarget(prior, in: workspace)
        let archive = try #require(ChatSettingRequest(.archive(chat: prior.id, area: nil, project: nil), in: workspace))
        #expect(menu.current(in: workspace))
        #expect(archive.current(in: workspace))

        workspace.state.chats = [aide]
        #expect(!menu.current(in: workspace))
        #expect(!archive.current(in: workspace))
    }

    @Test func anOrdinaryDraftCannotResolveToAideByIDOrByLegacyTitleFallback() async throws {
        let aide = Chat.aide(name: "New Chat", modelID: UUID(), greeting: "Hello")
        let sameID = ChatRequest(id: aide.id, title: aide.title, projectID: nil, areaID: nil)
        let workspace = Workspace(preview: true)
        workspace.state.chats = [aide]
        #expect(await workspace.createChat(sameID) == nil)
        await #expect(throws: ServerError.self) {
            try await ChatRoutes.chats.create(sameID, known: []) { _ in [aide] }
        }

        let new = ChatRequest(id: UUID(), title: aide.title, projectID: nil, areaID: nil)
        await #expect(throws: ServerError.self) {
            try await ChatRoutes.threads.create(new, known: []) { _ in [aide] }
        }
        let ordinary = Chat(title: aide.title, role: .task)
        let id = try await ChatRoutes.threads.create(new, known: []) { _ in [aide, ordinary] }
        #expect(id == ordinary.id)
    }
}

@MainActor
struct AidesMarkTests {
    @Test func everySizeUsesTheOriginalAsymmetricMark() {
        for size: CGFloat in [18, 22, 36, 48] {
            let mark = AidesMark().path(in: CGRect(x: 0, y: 0, width: size, height: size))
            let scale = size / 72
            func ink(_ x: CGFloat, _ y: CGFloat) -> Bool {
                mark.contains(CGPoint(x: (x - 12) * scale, y: (y - 12) * scale))
            }
            // AppIcon.svg foreground after its vertical translation.
            #expect(ink(32, 33) && ink(64, 23))
            #expect(!ink(32, 23) && !ink(64, 33))
            #expect(ink(48, 76) && !ink(48, 44))
            #expect(ink(32, 47) && ink(64, 37))
            #expect(!ink(12, 12) && !ink(83, 83))
        }
    }
}
