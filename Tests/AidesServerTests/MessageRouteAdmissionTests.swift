#if DEBUG
import AidesCore
@testable import AidesServer
import Foundation
import Testing
import Vapor

/// In-process HTTP admission only. No runner, credentials or external transport.
struct MessageRouteAdmissionTests {
    private static func post(_ input: NewMessage, to endpoint: String, chat: UUID,
                             token: String, app: Application, group: String = "chats") async throws -> HTTPStatus {
        var headers = HTTPHeaders()
        headers.bearerAuthorization = .init(token: token)
        headers.add(name: ChatPresentationProtocol.header, value: ChatPresentationProtocol.version)
        let payload = try AppJSON.encoder().encode(["explicitInput": input])
        let path = "/api/v1/\(group)/\(chat)/\(endpoint)"
        let request = Request(application: app, method: .POST, url: URI(string: path), headers: headers,
                              collectedBody: ByteBuffer(bytes: payload), on: app.eventLoopGroup.next())
        return try await app.responder.current.respond(to: request).get().status
    }

    enum Dedicated: CaseIterable, Sendable {
        case single, legacySingle, local, comparison, shared, continuing

        var endpoint: String {
            switch self {
            case .single, .legacySingle: "message-only"
            case .local: "local-reply"
            case .comparison: "comparison-v2"
            case .shared, .continuing: "shared-checks"
            }
        }

        static var available: [Self] { SubagentGrant.available ? allCases : [.single, .legacySingle, .local] }

        func input(_ state: ServerState, route: ChatModelRoute) throws -> NewMessage {
            var choice = TurnSelection(revision: try #require(state.contextRevision))
            choice.modelID = route.modelID
            choice.preferenceRevision = state.app.settings.preferenceRevision
            var text = "Review the schedule and identify missing milestones."
            switch self {
            case .single, .legacySingle: choice.messageOnly = true
            case .local: break
            case .comparison:
                var draft = ComparisonDraft(question: "Compare the totals.",
                    originals: ["Offer A: 5 items at 2.", "Offer B: 4 items at 3."], mode: .inline)
                draft.shareAll()
                let delivery = try #require(draft.delivery)
                choice.lookup = true
                choice.subagents = true
                choice.delivery = delivery
                text = delivery.question(for: .answer)
            case .shared, .continuing:
                choice.lookup = true
                choice.subagents = true
                choice.sharedSubagentInput = SharedSubagentInput(text, continuing: self == .continuing)
            }
            return NewMessage(inputPolicyVersion: self == .legacySingle ? nil : AppState.currentInputPolicy,
                text: text, modelID: route.modelID, approveCloud: false, cloudPreferenceRevision: nil,
                computerObservation: nil, attachments: nil, toolkitResourceID: nil, toolkitMailAccountID: nil,
                selection: self == .local ? nil : choice, expectedRoute: route, requestID: UUID())
        }
    }

    private struct ModelChange: Encodable {
        let modelID: UUID
        let expectedRoute: ChatModelRoute
        let previousModelID: UUID
    }

    @Test(arguments: Dedicated.available)
    func modelChangeBlocksLateAdmissionButPreservesAnAcceptedReceipt(_ mode: Dedicated) async throws {
        try await WorkspaceSessionTests.isolated { app, service in
            let author = try await service.pair(code: service.host.createInvite(), name: "Sender")
            let editor = try await service.pair(code: service.host.createInvite(), name: "Editor")
            let a = ModelProfile(name: "Synthetic", kind: .mock, endpoint: "", model: "context-fixture")
            let b = ModelProfile(name: "Synthetic", kind: .mock, endpoint: "", model: "context-fixture")
            let chat = Chat(title: "Forecast", role: .task)
            try await service.store.update { state in
                state.app.models = [a, b]
                state.app.chats = [chat]
                state.app.chats[0].modelID = a.id
                state.revise()
            }
            let source = await service.store.snapshot()
            let first = try #require(ChatModelRoute(a, in: source.app))
            let other = try #require(ChatModelRoute(b, in: source.app))
            let reviewed = try mode.input(source, route: first)
            func change(_ prior: ChatModelRoute, to next: ChatModelRoute) async throws {
                let request = ModelChange(modelID: next.modelID, expectedRoute: next, previousModelID: prior.modelID)
                let response = try await WorkspaceSessionTests.send(app, .POST, "/api/v1/threads/\(chat.id)/model",
                    token: editor.token, body: AppJSON.encoder().encode(request))
                try #require(response.status == .ok)
            }
            func send(_ input: NewMessage, group: String = "chats") async throws -> HTTPStatus {
                if mode == .legacySingle {
                    return try await WorkspaceSessionTests.send(app, .POST,
                        "/api/v1/\(group)/\(chat.id)/message-only", token: author.token,
                        body: AppJSON.encoder().encode(input)).status
                }
                return try await Self.post(input, to: mode.endpoint, chat: chat.id, token: author.token,
                                           app: app, group: group)
            }
            // Only the saved picker changed. The original source, model
            // registration, device and any reviewed grant remain current.
            try await change(first, to: other)
            let switched = await service.store.snapshot()
            try #require(first.available(in: switched.app) && source.contextRevision == switched.contextRevision)
            #expect(try await send(reviewed) == .conflict)
            let denied = await service.store.snapshot()
            #expect(denied.app.revision == switched.app.revision && denied.app.chats.first?.modelID == b.id)
            try #require(denied.runs.isEmpty && denied.context.requests.isEmpty)
            try await change(other, to: first)
            try #require(try await send(reviewed) == .ok)
            let accepted = await service.store.snapshot()
            let task = try #require(accepted.runs.first)
            let pin = try #require(accepted.context.requests[task.id])
            #expect(pin.deviceID == author.deviceID && pin.modelID == a.id && task.submissionID == reviewed.requestID)
            #expect(pin.continuingTeam == (mode == .continuing))

            try await change(first, to: other)
            let beforeRetry = await service.store.snapshot()
            #expect(try await send(reviewed, group: "threads") == .ok)
            var another = reviewed
            another.requestID = UUID()
            #expect(try await send(another) == .conflict)
            let after = await service.store.snapshot()
            #expect(after.app.revision == beforeRetry.app.revision && after.app.chats.first?.modelID == b.id)
            #expect(after.runs.map(\.id) == [task.id] && after.app.chats.first?.messages.count == 1)
            #expect(after.context.calls.isEmpty)
        }
    }

    @Test(arguments: ["messages", "attachment-messages", "selected-messages"])
    func selectedTargetAndReceiptAreIndependentOfDefaults(_ endpoint: String) async throws {
        try await WorkspaceSessionTests.isolated { app, service in
            let a = try await service.pair(code: service.host.createInvite(), name: "Same name")
            let b = try await service.pair(code: service.host.createInvite(), name: "Same name")
            let first = ModelProfile(name: "Synthetic", kind: .mock, endpoint: "", model: "context-fixture")
            let other = ModelProfile(name: "Synthetic", kind: .mock, endpoint: "", model: "context-fixture")
            let chat = Chat(title: "Testing", role: .task)
            try await service.store.update { state in
                state.app.chats = [chat]
                state.app.models = [first, other]
                state.app.settings.defaultModelID = other.id
                state.revise()
            }
            let initial = await service.store.snapshot()
            let route = try #require(ChatModelRoute(first, in: initial.app))
            let alternative = try #require(ChatModelRoute(other, in: initial.app))
            var file = ChatFileAttachment(name: "fixture.txt", text: "Synthetic sample")
            file.keepSnapshot = ChatProjection.available
            var selection = TurnSelection(revision: initial.contextRevision ?? 0)
            selection.modelID = first.id
            selection.selectedOnly = true
            func message(_ model: UUID?, _ target: ChatModelRoute?) -> NewMessage {
                NewMessage(text: "Translate this: 只在本机", modelID: model, approveCloud: false,
                           cloudPreferenceRevision: nil, computerObservation: nil,
                           attachments: endpoint == "messages" ? nil : [file],
                           toolkitResourceID: nil, toolkitMailAccountID: nil,
                           selection: endpoint == "selected-messages" ? selection : nil,
                           expectedRoute: target, requestID: UUID())
            }
            func send(_ input: NewMessage, via client: PairingResult) async throws -> HTTPStatus {
                try await Self.post(input, to: endpoint, chat: chat.id, token: client.token, app: app,
                                    group: client.deviceID == a.deviceID ? "threads" : "chats")
            }

            let artifacts = service.host.directory.appending(path: ArtifactFiles.folderName)
            let existing = try? FileManager.default.subpathsOfDirectory(atPath: artifacts.path)
            for input in [message(nil, nil), message(nil, route), message(first.id, nil), message(first.id, alternative)] {
                for sender in [a, b] {
                    let status = try await send(input, via: sender)
                    #expect(status == .badRequest || status == .conflict)
                }
            }
            if endpoint == "selected-messages" {
                var wrongSelection = message(first.id, route)
                wrongSelection.selection?.modelID = other.id
                #expect(try await send(wrongSelection, via: b) == .conflict)
            }
            let rejected = await service.store.snapshot()
            #expect(rejected.app.revision == initial.app.revision && rejected.runs.isEmpty)
            #expect(rejected.app.chats.first?.modelID == nil && rejected.app.chats.first?.messages.isEmpty == true)
            #expect(rejected.artifacts.isEmpty && rejected.pendingChatAttachments?.isEmpty != false)
            #expect((try? FileManager.default.subpathsOfDirectory(atPath: artifacts.path)) == existing)

            let input = message(first.id, route)
            try #require(try await send(input, via: b) == .ok)
            let admitted = await service.store.snapshot()
            let task = try #require(admitted.runs.first)
            #expect(task.modelID == first.id && admitted.context.requests[task.id]?.deviceID == b.deviceID)
            if endpoint != "messages" {
                #expect(admitted.artifacts.count == (ChatProjection.available ? 1 : 0))
                #expect(try await send(message(first.id, route), via: b) == .conflict)
                #expect(try await send(input, via: a) == .conflict)
            }
            _ = try await service.selectChatModel(other.id, in: chat.id, deviceID: a.deviceID,
                                                  expecting: alternative, previous: first.id)
            let changed = await service.store.snapshot()
            #expect(try await send(input, via: b) == .ok)
            #expect(try await send(message(first.id, route), via: b) == .conflict)
            var swapped = message(other.id, alternative)
            swapped.requestID = input.requestID
            #expect(try await send(swapped, via: b) == .conflict)
            let final = await service.store.snapshot()
            #expect(final.app.revision == changed.app.revision && final.runs.map(\.id) == [task.id])
            #expect(final.app.chats.first?.modelID == other.id && final.context.calls.isEmpty)
        }
    }

    @Test(arguments: [CloudConnectionMethod.openAIKey, .chatGPTSubscription])
    func confirmationBindsConnectionAndCredential(_ method: CloudConnectionMethod) async throws {
        try await WorkspaceSessionTests.isolated { app, service in
            let sender = try await service.pair(code: service.host.createInvite(), name: "Synthetic")
            let connection = CloudConnection(method: method, isEnabled: true, credentialRevision: 4)
            let profile = ModelProfile(name: "Test", kind: method.kind, endpoint: method.endpoint, model: "fixture",
                                       hasCredential: true, connectionID: connection.id)
            let chat = Chat(title: "Translate", role: .task)
            try await service.store.update { state in
                state.app.chats = [chat]
                state.app.models = [profile]
                state.app.cloudConnections = [connection]
                state.revise()
            }
            let original = await service.store.snapshot()
            let route = try #require(ChatModelRoute(profile, in: original.app))
            let input = NewMessage(text: "Translate: 只在本机", modelID: profile.id, approveCloud: true,
                                   cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
                                   toolkitResourceID: nil, toolkitMailAccountID: nil, expectedRoute: route, requestID: UUID())
            func send(_ message: NewMessage) async throws -> HTTPStatus {
                try await Self.post(message, to: "messages", chat: chat.id, token: sender.token, app: app)
            }
            var unconfirmed = input
            unconfirmed.expectedRoute = nil
            #expect(try await send(unconfirmed) == .conflict)
            try #require(try await send(input) == .ok)
            let next = CloudConnection(method: method, isEnabled: true, credentialRevision: 4)
            for replacement in [CloudConnection(id: connection.id, method: method, isEnabled: true, credentialRevision: 5), next] {
                try await service.store.update { state in
                    state.app.models = [ModelProfile(id: profile.id, name: profile.name, kind: method.kind,
                        endpoint: method.endpoint, model: profile.model, hasCredential: true, connectionID: replacement.id)]
                    state.app.cloudConnections = [replacement]
                    state.revise()
                }
                let changed = await service.store.snapshot()
                var fresh = input
                fresh.requestID = UUID()
                #expect(try await send(fresh) == .conflict)
                #expect(try await send(input) == .ok)
                let after = await service.store.snapshot()
                #expect(after.app.revision == changed.app.revision && after.runs.count == 1)
                let pin = try #require(after.context.requests.values.first)
                #expect(pin.modelID == profile.id && pin.connectionID == connection.id && pin.credentialRevision == 4)
                #expect(after.context.calls.isEmpty && after.app.chats.first?.messages.map(\.text) == [input.text])
            }
        }
    }

    @Test func legacyMessageOnlyCannotCarryAnExecutionBudget() async throws {
        try await WorkspaceSessionTests.isolated { app, service in
            let sender = try await service.pair(code: service.host.createInvite(), name: "Fixture")
            let chat = Chat(title: "Single message", role: .task)
            let model = ModelProfile(name: "Local", kind: .mock, endpoint: "", model: "context-fixture")
            try await service.store.update { state in
                state.app.chats = [chat]
                state.app.models = [model]
                state.revise()
            }
            let before = await service.store.snapshot()
            let route = try #require(ChatModelRoute(model, in: before.app))
            var selection = TurnSelection(revision: try #require(before.contextRevision))
            selection.messageOnly = true
            selection.modelID = model.id
            selection.preferenceRevision = before.app.settings.preferenceRevision
            let old = NewMessage(inputPolicyVersion: nil, text: "Translate this sentence.", modelID: model.id,
                approveCloud: false, cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
                toolkitResourceID: nil, toolkitMailAccountID: nil, selection: selection,
                expectedRoute: route, requestID: UUID())
            // The message-only path also accepts the legacy unwrapped body.
            func send(_ input: NewMessage, _ group: String = "chats") async throws -> HTTPStatus {
                let path = "/api/v1/\(group)/\(chat.id)/message-only"
                return try await WorkspaceSessionTests.send(app, .POST, path, token: sender.token,
                    body: AppJSON.encoder().encode(input)).status
            }
            var budgeted = old
            budgeted.selection?.executionTokenLimit = 32_768
            #expect(try await send(budgeted) == .conflict)
            var current = budgeted
            current.inputPolicyVersion = AppState.currentInputPolicy
            #expect(try await send(current) == .badRequest)
            let rejected = await service.store.snapshot()
            #expect(rejected.app.revision == before.app.revision && rejected.runs.isEmpty)
            try #require(try await send(old) == .ok)
            let admitted = await service.store.snapshot()
            #expect(try await send(budgeted) == .conflict)
            #expect(try await send(old, "threads") == .ok)
            let final = await service.store.snapshot()
            let task = try #require(final.runs.first)
            let pin = try #require(final.context.requests[task.id])
            #expect(final.app.revision == admitted.app.revision && final.runs.count == 1)
            #expect(task.submissionID == old.requestID && pin.selection?.messageOnly == true)
            #expect(pin.selection?.executionTokenLimit == nil && final.context.calls.isEmpty)
        }
    }

    @Test(arguments: ["messages", "attachment-messages"])
    func preUpgradeReceiptCannotCreateOrChangeARequest(_ endpoint: String) async throws {
        try await WorkspaceSessionTests.isolated { app, service in
            let a = try await service.pair(code: service.host.createInvite(), name: "A")
            let b = try await service.pair(code: service.host.createInvite(), name: "B")
            let chat = Chat(title: "Synthetic", role: .task)
            let model = ModelProfile(name: "Local", kind: .mock, endpoint: "", model: "context-fixture")
            try await service.store.update { state in
                state.app.chats = [chat]
                state.app.models = [model]
                state.revise()
            }
            let files = endpoint == "messages" ? nil : [ChatFileAttachment(name: "fixture.txt", text: "Sample")]
            let key = UUID()
            let old = NewMessage(inputPolicyVersion: 3, text: "Previous submission", modelID: nil,
                approveCloud: nil, cloudPreferenceRevision: nil, computerObservation: nil, attachments: files,
                toolkitResourceID: nil, toolkitMailAccountID: nil, requestID: key)
            func send(_ input: NewMessage, _ sender: PairingResult) async throws -> HTTPStatus {
                try await Self.post(input, to: endpoint, chat: chat.id, token: sender.token, app: app)
            }
            #expect(try await send(old, a) == .conflict)
            // Recreate only the previous writer's stored target, policy and
            // digest for a request whose implicit local model was accepted.
            let seed = NewMessage(text: old.text, modelID: model.id, approveCloud: nil,
                cloudPreferenceRevision: nil, computerObservation: nil, attachments: files,
                toolkitResourceID: nil, toolkitMailAccountID: nil, requestID: key)
            _ = try await service.message(in: chat.id, input: seed, deviceID: a.deviceID)
            try await service.store.update { state in
                let task = try #require(state.runs.first?.id)
                state.runs[0].submissionDigest = try TaskBasis.fingerprint(old)
                state.context.requests[task]?.basis?.selectionPolicy = 3
                state.revise()
            }
            let before = await service.store.snapshot()
            #expect(try await send(old, a) == .ok)
            #expect(try await send(old, b) == .conflict)
            var changed = old
            changed.componentLocale = "en-GB"
            #expect(try await send(changed, a) == .conflict)
            var upgraded = old
            upgraded.inputPolicyVersion = AppState.currentInputPolicy
            #expect(try await send(upgraded, a) == .conflict)
            let after = await service.store.snapshot()
            #expect(after.app.revision == before.app.revision && after.runs.count == 1)
            #expect(after.app.chats.first?.messages.count == 1 && after.context.calls.isEmpty)
            #expect(after.context.requests.values.first?.basis?.selectionPolicy == 3)
        }
    }
}
#endif
