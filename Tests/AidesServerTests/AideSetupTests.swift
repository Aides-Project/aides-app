#if DEBUG
import AidesCore
import Foundation
import Testing
import Vapor
@testable import AidesServer

struct AideSetupTests {
    private final class Products {}

    @Test func greetingTemplatesMatchTheInstalledHelperLayout() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: UUID().uuidString)
        let contents = root.appending(path: "Aides.app/Contents")
        try fm.createDirectory(at: contents.appending(path: "Helpers"), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: contents.appending(path: "Resources"), withIntermediateDirectories: false)
        let resources = "Aides_AidesDesktop.bundle"
        let product = Bundle(for: Products.self).bundleURL.deletingLastPathComponent().appending(path: resources)
        let installed = contents.appending(path: "Resources").appending(path: resources)
        try fm.copyItem(at: product, to: installed)
        let source = try #require(InterfaceLanguageCatalog.resources(in: product))
        let destination = try #require(BrowserCallbackCopy.resources(for: contents.appending(path: "Helpers/AidesServer")))
        let swiftPM = AidesService.greetingTemplates(resources: source)
        let packaged = AidesService.greetingTemplates(resources: destination)
        #expect(packaged == swiftPM)
        #expect(Set(["ar", "en", "fr", "es", "ja", "zh-Hans", "zh-Hant"]).isSubset(of: packaged.keys))
        #expect(packaged["zh-Hans"] == "你好，我是[[1]]，你的私人助理！")
    }

    private struct Setup {
        let first: PairingResult
        let second: PairingResult
        let route: ChatModelRoute
        let workspace: UUID
        let ordinary: UUID

        init(_ service: AidesService) async throws {
            first = try await service.pair(code: service.host.createInvite(), name: "Desk")
            second = try await service.pair(code: service.host.createInvite(), name: "Desk")
            let model = ModelProfile(name: "Example", kind: .mock, endpoint: "", model: "context-fixture")
            var sameName = Chat(title: "Aide", role: .task)
            sameName.messages = [Message("Other chat", role: .user)]
            ordinary = sameName.id
            let baseline = sameName
            try await service.store.update { state in
                state.app.chats = [baseline]
                state.app.models = [model]
                state.revise()
            }
            let state = await service.store.snapshot()
            workspace = try #require(state.workspaceID)
            route = try #require(ChatModelRoute(model, in: state.app))
        }

        func body(_ language: String, _ name: String, id: UUID? = nil, pin: ChatModelRoute? = nil) throws -> Data {
            try AppJSON.encoder().encode(AideSetup(workspaceID: id ?? workspace,
                expectedRoute: pin ?? route, name: name, language: language))
        }
    }

    private static func read(_ response: Response) throws -> AppState {
        try #require(response.status == .ok)
        return try AppJSON.decoder().decode(AppState.self, from: #require(response.body.data))
    }

    @Test(arguments: [
        ("zh-Hans", "你好，我是Day，你的私人助理！"), ("zh-Hant", "你好，我是Day，你的私人助理！"),
        ("en", "Hi, I’m Day, your personal agent!"), ("es", "¡Hola! Soy Day, tu agente personal."),
        ("fr", "Bonjour, je suis Day, votre agent personnel !"), ("ar", "مرحبًا، أنا Day، وكيلك الشخصي!"),
        ("ja", "こんにちは、あなたのパーソナルエージェントのDayです！"),
        ("zz", "Hi, I’m Day, your personal agent!")
    ])
    func finalInterfaceLanguageIsSavedOnce(_ language: String, _ expected: String) async throws {
        try await WorkspaceSessionTests.isolated { app, service in
            let s = try await Setup(service)
            let before = await service.store.snapshot()
            let result = try await Self.read(WorkspaceSessionTests.send(app, .POST, "/api/v1/aide",
                token: s.first.token, body: s.body(language, "  Day ")))
            let aide = try #require(result.aideChat)
            #expect(result.supportsAide && result.chats.count == 2)
            #expect(aide.title == "Day" && aide.modelID == s.route.modelID)
            #expect(aide.areaID == nil && aide.projectID == nil && aide.role == .task)
            #expect(aide.messages.map(\.text) == [expected])
            #expect(aide.messages.first?.role == .assistant && aide.messages.first?.id == aide.aideGreetingID)
            #expect(result.chats.first { $0.id == s.ordinary }?.messages.first?.text == "Other chat")
            let other = try await Self.read(WorkspaceSessionTests.send(app, .POST, "/api/v1/aide",
                token: s.second.token, body: s.body(language == "en" ? "fr" : "en", "Override")))
            #expect(other.revision == result.revision && other.aideChat?.id == aide.id)
            for path in ["chats", "threads"] {
                let archive = try await WorkspaceSessionTests.send(app, .POST,
                    "/api/v1/\(path)/\(aide.id)/archive", token: s.second.token, body: Data("{}".utf8))
                #expect(archive.status == .conflict)
            }
            let peer = try await Self.read(WorkspaceSessionTests.send(app, .GET, "/api/v1/state", token: s.second.token))
            #expect(peer.aideChat?.messages.first?.id == aide.aideGreetingID)
            let reopened = try await AidesService(host: service.host)
            let state = await reopened.store.snapshot()
            #expect(state.app.aideChat?.title == "Day" && state.app.aideChat?.archivedAt == nil)
            #expect(state.app.aideChat?.messages.map(\.text) == [expected])
            #expect(state.app.aideChat?.aideGreetingID == aide.aideGreetingID)
            #expect(state.runs.count == before.runs.count && state.app.metrics.requests == before.app.metrics.requests)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_DISABLE_SYNC"] != "1"))
    func peerReceivesPinnedChatAndClearingHomeRecordsLeavesItAlone() async throws {
        try await WorkspaceSessionTests.isolated { app, service in
            let s = try await Setup(service)
            func fetch<T: Decodable>(_ path: String, as type: T.Type) async throws -> T {
                let response = try await WorkspaceSessionTests.send(app, .GET, "/api/v1/sync/" + path,
                    token: s.second.token)
                try #require(response.status == .ok)
                return try AppJSON.decoder().decode(T.self, from: #require(response.body.data))
            }
            let before = try await fetch("bootstrap", as: SyncBootstrap.self)
            #expect(before.state.supportsAide && before.state.aideChat == nil)
            let created = try await Self.read(WorkspaceSessionTests.send(app, .POST, "/api/v1/aide",
                token: s.first.token, body: s.body("zh-Hans", "Aide")))
            let id = try #require(created.aideChat?.id)
            let changes = try await fetch("changes?after=" + before.cursor.token, as: SyncPage.self)
            #expect(changes.reset || changes.commits.contains(where: \.invalidate))
            let peer = try await fetch("bootstrap", as: SyncBootstrap.self)
            #expect(peer.state.aideChat?.id == id && peer.state.chats.count == 2)
            #expect(peer.state.chats.map(\.title) == ["Aide", "Aide"])
            #expect(peer.state.aideChat?.messages.map(\.text) == ["你好，我是Aide，你的私人助理！"])
            let clear = HomeAgentAction(workspaceID: s.workspace, action: .clear)
            _ = try await service.homeAction(clear, device: s.second.deviceID)
            let after = try await fetch("bootstrap", as: SyncBootstrap.self)
            #expect(after.state.aideChat?.id == id && after.state.aideChat?.aideGreetingID == created.aideChat?.aideGreetingID)
            #expect(after.state.chats.map(\.id) == peer.state.chats.map(\.id))
            #expect(after.state.tasks.isEmpty)
        }
    }

    @Test func simultaneousSetupConvergesWithoutParsingTheName() async throws {
        try await WorkspaceSessionTests.isolated { app, service in
            let s = try await Setup(service)
            let first = try s.body("zh-Hans", "**One** [[1]]")
            let second = try s.body("en", "Aide")
            let prior = await service.store.snapshot()
            async let a = WorkspaceSessionTests.send(app, .POST, "/api/v1/aide", token: s.first.token, body: first)
            async let b = WorkspaceSessionTests.send(app, .POST, "/api/v1/aide", token: s.second.token, body: second)
            let (left, right) = try await (a, b)
            let x = try Self.read(left)
            let y = try Self.read(right)
            let chat = try #require(x.aideChat)
            #expect(x.chats.filter(\.isAide).count == 1 && y.chats.filter(\.isAide).count == 1)
            #expect(y.aideChat?.id == chat.id && y.aideChat?.aideGreetingID == chat.aideGreetingID)
            #expect(x.revision == prior.app.revision + 1 && y.revision == x.revision)
            let choices = ["**One** [[1]]": "你好，我是**One** [[1]]，你的私人助理！",
                           "Aide": "Hi, I’m Aide, your personal agent!"]
            #expect(chat.messages.count == 1 && chat.messages.first?.text == choices[chat.title])
        }
    }

    @Test func invalidOrChangedReceiverDoesNotCreateAnAssistant() async throws {
        try await WorkspaceSessionTests.isolated { app, service in
            let s = try await Setup(service)
            let initial = await service.store.snapshot()
            for name in ["  ", "\u{2060}", " \u{200d} ", "A\nB", "A\u{202e}B", String(repeating: "a", count: AideSetup.maximumNameLength + 1)] {
                let response = try await WorkspaceSessionTests.send(app, .POST, "/api/v1/aide",
                    token: s.first.token, body: s.body("en", name))
                #expect(response.status == .badRequest)
            }
            let moved = try await WorkspaceSessionTests.send(app, .POST, "/api/v1/aide",
                token: s.second.token, body: s.body("en", "Wrong workspace", id: UUID()))
            #expect(moved.status == .badRequest)
            let rejected = await service.store.snapshot()
            #expect(rejected.app.revision == initial.app.revision && rejected.app.aideChat == nil)

            let connection = CloudConnection(method: .openAIKey, isEnabled: true, credentialRevision: 4)
            let cloud = ModelProfile(id: s.route.modelID, name: "Example", kind: .openAI,
                endpoint: "", model: "synthetic", hasCredential: true, connectionID: connection.id)
            try await service.store.update { state in
                state.app.models = [cloud]
                state.app.cloudConnections = [connection]
                state.revise()
            }
            let old = await service.store.snapshot()
            let oldRoute = try #require(ChatModelRoute(cloud, in: old.app))
            try await service.store.update { state in
                state.app.cloudConnections?[0].credentialRevision = 5
                state.revise()
            }
            let latest = await service.store.snapshot()
            for stale in [s.route, oldRoute] {
                let response = try await WorkspaceSessionTests.send(app, .POST, "/api/v1/aide",
                    token: s.first.token, body: s.body("en", "Stale", pin: stale))
                #expect(response.status == .conflict)
            }
            let check = await service.store.snapshot()
            #expect(check.app.revision == latest.app.revision && check.app.aideChat == nil)
            let final = try #require(ChatModelRoute(cloud, in: check.app))
            _ = try await service.revoke(s.first.deviceID, deviceID: s.second.deviceID)
            let body = try s.body("en", "👩‍💻", pin: final)
            let denied = try await WorkspaceSessionTests.send(app, .POST, "/api/v1/aide",
                token: s.first.token, body: body)
            #expect(denied.status == .unauthorized)
            let saved = try await Self.read(WorkspaceSessionTests.send(app, .POST, "/api/v1/aide",
                token: s.second.token, body: body))
            #expect(saved.aideChat?.modelID == cloud.id && saved.aideChat?.title == "👩‍💻")
            #expect(saved.tasks.isEmpty && saved.metrics.requests == initial.app.metrics.requests)
        }
    }
}
#endif
