import AidesCore
import Foundation
import Testing
import Vapor
@testable import AidesServer

struct AboutMeRouteTests {
    @Test func oldClientsCanReadAndClearButCannotSelectReplaceOrSubmitNames() async throws {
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
            #expect(try await send(.POST, "about-me/edit", a.token, body).status == .gone)
            let peer = b.deviceID
            try await service.store.update { try $0.seedLegacyDetail(edit, device: peer) }
            let replace = AboutMeEdit(workspace: id, field: .preferredName, revision: 1, action: .set("Ivy"))
            #expect(try await send(.POST, "about-me/edit", b.token, AppJSON.encoder().encode(replace)).status == .gone)
            #expect(try await send(.POST, "about-me/edit", b.token, body).status == .conflict)
            #expect(try await send(.GET, read, Host.token()).status == .unauthorized)
            #expect(try await send(.GET, "about-me/" + UUID().uuidString, a.token).status == .conflict)
            let preferences = try await send(.GET, read, b.token)
            #expect(preferences.headers.first(name: .cacheControl) == "no-store")
            let profile = try AppJSON.decoder().decode(AboutMe.self, from: #require(preferences.body.data))
            #expect(profile.preferredName.value == "Clover")
            let summary = read + "/preferences"
            #expect(try await send(.GET, summary, Host.token()).status == .unauthorized)
            let visible = try await send(.GET, summary, b.token)
            let metadata = try AppJSON.decoder().decode(WorkspacePreferences.self, from: #require(visible.body.data))
            #expect(metadata.hasSavedName && metadata.preferredNameRevision == 1 && metadata.workspace == id)
            for path in [summary, read + "/schedule-zone", "state"] {
                let response = try await send(.GET, path, b.token)
                #expect(response.status == .ok)
                #expect(!String(decoding: try #require(response.body.data), as: UTF8.self).contains("Clover"))
            }
            let state = await service.store.snapshot()
            let route = try #require(ChatModelRoute(model, in: state.app))
            let request = PreferredNameRequest(workspace: id, draft: .init(chat), model: route)
            let preview = try await send(.POST, "about-me/preferred-name", b.token, AppJSON.encoder().encode(request))
            #expect(preview.status == .gone)
            #expect(await service.store.snapshot().context.nameChoices.isEmpty)
            let options = try await send(.POST, "context/options", b.token, AppJSON.encoder().encode(OptionsRequest(chat)))
            let capabilities = try AppJSON.decoder().decode(ContextOptions.self, from: #require(options.body.data))
            #expect(capabilities.supportsPreferredName != true && capabilities.supportsMessageOnly == true)
            let value = try await service.store.update { try $0.seedLegacyChoice(request, device: peer) }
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
            #expect(try await send(.POST, routePrefix + "preferred-name", b.token, data).status == .gone)
            #expect(try await send(.POST, routePrefix + "message-only", b.token, data).status != .ok)
            #expect(await service.store.snapshot().runs.isEmpty)

            try await service.seedAcceptedName(in: chat.id, input: input, deviceID: peer)
            let erase = AboutMeEdit(workspace: id, field: .preferredName, revision: 1, action: .clear)
            let clear = try AppJSON.encoder().encode(erase)
            #expect(try await send(.POST, "about-me/edit", a.token, clear).status == .ok)
            #expect(try await send(.POST, "about-me/edit", b.token, clear).status == .conflict)
            #expect(try await send(.POST, "about-me/edit", b.token, body).status == .conflict)
            let after = try await send(.GET, summary, b.token)
            let latest = try AppJSON.decoder().decode(WorkspacePreferences.self, from: #require(after.body.data))
            #expect(!latest.hasSavedName && latest.preferredNameRevision == 2)
            let cleared = try await send(.GET, read + "/preferred-name", b.token)
            #expect(try AppJSON.decoder().decode(AboutMeValue.self, from: #require(cleared.body.data)) == AboutMeValue(nil, revision: 2))
            #expect(try await send(.POST, routePrefix + "preferred-name", b.token, data).status == .ok)
            #expect(try await send(.POST, routePrefix + "preferred-name", a.token, data).status == .gone)
            var replay = input
            replay.componentTimeZone = "UTC"
            #expect(try await send(.POST, routePrefix + "preferred-name", b.token, AppJSON.encoder().encode(replay)).status == .conflict)
            replay.requestID = UUID()
            #expect(try await send(.POST, routePrefix + "preferred-name", b.token, AppJSON.encoder().encode(replay)).status == .gone)
            let result = await service.store.snapshot()
            #expect(result.runs.count == 1 && result.context.calls.isEmpty && result.context.nameChoices.isEmpty)
        }
    }
}
