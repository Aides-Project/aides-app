import AidesCore
import Foundation
import Testing
import Vapor
@testable import AidesServer

struct AboutMeRouteTests {
    @Test func onlyTheActivePeerCanSubmitItsChoiceOnTheDedicatedRoute() async throws {
        try await WorkspaceSessionTests.isolated { app, service in
            let a = try await service.pair(code: service.host.createInvite(), name: "Writer")
            let b = try await service.pair(code: service.host.createInvite(), name: "Reader")
            let id = try #require(await service.store.snapshot().workspaceID)
            let model = ModelProfile(name: "Synthetic", kind: .mock, endpoint: "", model: "context-fixture")
            let chat = Chat(title: "Workshop", role: .task)
            try await service.store.update { state in
                state.app.models = [model]
                state.app.chats = [chat]
                state.revise()
            }
            func send(_ method: HTTPMethod, _ path: String, _ token: String, _ body: Data = Data()) async throws -> Response {
                try await WorkspaceSessionTests.send(app, method, "/api/v1/" + path, token: token, body: body)
            }
            let read = "about-me/" + id.uuidString
            let edit = AboutMeEdit(workspace: id, field: .preferredName, revision: 0, action: .set("Clover"))
            let body = try AppJSON.encoder().encode(edit)
            #expect(try await send(.POST, "about-me/edit", Host.token(), body).status == .unauthorized)
            #expect(try await send(.POST, "about-me/edit", a.token, body).status == .ok)
            #expect(try await send(.POST, "about-me/edit", b.token, body).status == .conflict)
            #expect(try await send(.GET, read, Host.token()).status == .unauthorized)
            #expect(try await send(.GET, "about-me/" + UUID().uuidString, a.token).status == .conflict)
            let preferences = try await send(.GET, read, b.token)
            #expect(preferences.headers.first(name: .cacheControl) == "no-store")
            let profile = try AppJSON.decoder().decode(AboutMe.self, from: #require(preferences.body.data))
            #expect(profile.preferredName.value == "Clover")
            for path in [read + "/schedule-zone", "state"] {
                let response = try await send(.GET, path, b.token)
                #expect(response.status == .ok)
                #expect(!String(decoding: try #require(response.body.data), as: UTF8.self).contains("Clover"))
            }
            let state = await service.store.snapshot()
            let route = try #require(ChatModelRoute(model, in: state.app))
            let request = PreferredNameRequest(workspace: id, draft: .init(chat), model: route)
            let preview = try await send(.POST, "about-me/preferred-name", b.token, AppJSON.encoder().encode(request))
            let value = try AppJSON.decoder().decode(PreferredNamePreview.self, from: #require(preview.body.data))
            var selection = TurnSelection(revision: state.contextRevision ?? 0)
            selection.preferenceRevision = state.app.settings.preferenceRevision
            selection.modelID = model.id
            selection.preferredName = value.use
            let input = NewMessage(text: "Hello", modelID: model.id, approveCloud: false, cloudPreferenceRevision: nil,
                computerObservation: nil, attachments: nil, toolkitResourceID: nil, toolkitMailAccountID: nil,
                selection: selection, expectedRoute: route, requestID: UUID())
            let data = try AppJSON.encoder().encode(input)
            #expect(!String(decoding: data, as: UTF8.self).contains("Clover"))
            let routePrefix = "chats/" + chat.id.uuidString + "/"
            #expect(try await send(.POST, routePrefix + "messages", b.token, data).status != .ok)
            #expect(try await send(.POST, routePrefix + "preferred-name", a.token, data).status != .ok)
            #expect(try await send(.POST, routePrefix + "preferred-name", b.token, data).status == .ok)
            let result = await service.store.snapshot()
            #expect(result.runs.count == 1)
        }
    }
}
