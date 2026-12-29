#if DEBUG
import AidesCore
@testable import AidesServer
import Foundation
import Testing
import Vapor

/// Exercise the authenticated /chats and /threads routes in process.
@Suite(.enabled(if: SubagentGrant.available))
struct ComparisonDeliveryRouteTests {
    private func submission(_ state: ServerState, model: ModelProfile, id: UUID, price: Int = 3) throws -> NewMessage {
        var draft = ComparisonDraft(question: "Compare the totals.",
                                    originals: ["Offer A: 5 items at 2.", "Offer B: 4 items at \(price)."], mode: .inline)
        draft.shareAll()
        let delivery = try #require(draft.delivery)
        let route = try #require(ChatModelRoute(model, in: state.app))
        var selection = TurnSelection(revision: try #require(state.contextRevision))
        selection.modelID = model.id
        selection.preferenceRevision = state.app.settings.preferenceRevision
        selection.subagents = true
        selection.lookup = true
        selection.delivery = delivery
        return NewMessage(text: delivery.question(for: .answer), modelID: model.id, approveCloud: false,
                          cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
                          toolkitResourceID: nil, toolkitMailAccountID: nil, selection: selection,
                          expectedRoute: route, requestID: id)
    }

    @Test func dedicatedPathIsExclusiveBeforeAndAfterAnAcknowledgement() async throws {
        try await WorkspaceSessionTests.isolated { app, service in
            let sender = try await service.pair(code: service.host.createInvite(), name: "Sender")
            let model = ModelProfile(name: "Fixture", kind: .mock, endpoint: "", model: "context-fixture")
            let chat = Chat(title: "Synthetic", role: .task)
            try await service.store.update { state in
                state.app.models = [model]
                state.app.chats = [chat]
                state.revise()
            }
            let state = await service.store.snapshot()
            let id = UUID()
            let message = try submission(state, model: model, id: id)
            let payload = try AppJSON.encoder().encode(message)
            let dedicated = "comparison-v2"
            func post(_ group: String, _ action: String, _ body: Data) async throws -> HTTPStatus {
                let path = "/api/v1/\(group)/\(chat.id)/\(action)"
                return try await WorkspaceSessionTests.send(app, .POST, path, token: sender.token, body: body).status
            }
            func changed(_ edit: (inout NewMessage) -> Void) throws -> Data {
                var copy = message
                edit(&copy)
                return try AppJSON.encoder().encode(copy)
            }

            let legacy = ["shared-checks", "messages", "attachment-messages", "selected-messages", "preferred-name", "message-only"]
            let plain = try changed { $0.selection = nil }
            var json = try #require(JSONSerialization.jsonObject(with: payload) as? [String: Any])
            var fields = try #require(json["selection"] as? [String: Any])
            let mixed = try changed { $0.selection?.sharedSubagentInput = SharedSubagentInput(message.text) }
            fields["sharedSubagentInput"] = NSNull()
            json["selection"] = fields
            let nullShared = try JSONSerialization.data(withJSONObject: json)
            fields["sharedSubagentInput"] = nil
            fields["delivery"] = NSNull()
            json["selection"] = fields
            let explicitNull = try JSONSerialization.data(withJSONObject: json)
            json["selection"] = nil
            json["delivery"] = [:] as [String: String]
            let misplaced = try JSONSerialization.data(withJSONObject: json)
            for group in ["chats", "threads"] {
                for action in legacy {
                    #expect(try await post(group, action, payload) == .badRequest)
                }
                for data in [explicitNull, misplaced, mixed, nullShared] {
                    #expect(try await post(group, "shared-checks", data) == .badRequest)
                    #expect(try await post(group, "messages", data) == .badRequest)
                    #expect(try await post(group, dedicated, data) == .badRequest)
                }
                #expect(try await post(group, dedicated, plain) == .badRequest)
            }
            var unapproved = try #require(JSONSerialization.jsonObject(with: payload) as? [String: Any])
            unapproved["cloudPreferenceRevision"] = 1
            let conflicts = try [
                changed { $0.selection?.delivery = nil },
                changed { $0.selection?.subagents = nil },
                changed { $0.selection?.subagents = false },
                changed { $0.selection?.lookup = false },
                changed { $0.selection?.messageOnly = true },
                changed { $0.selection?.selectedOnly = true },
                changed { $0.selection?.approvePreference = true },
                changed { $0.selection?.approved = [UUID()] },
                changed { $0.selection?.documents = [UUID()] },
                changed { $0.selection?.reference = UUID() },
                changed { $0.selection?.skill = UUID() },
                changed { $0.selection?.record = UUID() },
                changed { $0.selection?.handoffChatID = UUID() },
                changed { $0.selection?.analysisDocuments = [UUID()] },
                changed { $0.selection?.workspaceSources = [] },
                changed { $0.requestID = nil },
                changed { $0.expectedRoute = nil },
                changed { $0.expectedApproval = UUID() },
                changed { $0.targetDevice = sender.deviceID },
                JSONSerialization.data(withJSONObject: unapproved)
            ]
            for data in conflicts { #expect(try await post("chats", dedicated, data) == .badRequest) }
            let rejected = await service.store.snapshot()
            #expect(rejected.runs.isEmpty && rejected.context.requests.isEmpty)
            #expect(rejected.app.chats.first?.messages.isEmpty == true)

            try #require(try await post("chats", dedicated, payload) == .ok)
            #expect(try await post("threads", dedicated, payload) == .ok)
            #expect(try await post("threads", "messages", payload) == .badRequest)
            #expect(try await post("chats", "messages", plain) == .conflict)
            let edited = try submission(state, model: model, id: id, price: 9)
            #expect(try await post("chats", dedicated, AppJSON.encoder().encode(edited)) == .conflict)
            let current = await service.store.snapshot()
            try #require(current.runs.count == 1 && current.app.chats.first?.messages.count == 1)
            let run = current.runs[0]
            #expect(run.submissionID == id)
            let digest = try TaskBasis.fingerprint(message)
            #expect(run.submissionDigest == digest)
            #expect(current.context.requests[run.id]?.selection?.delivery != nil)
            #expect(current.context.calls.isEmpty)
        }
    }

    /// A real selected library copy and a read-only operation should enter
    /// ordinary selection validation, then stay pinned to the same request.
    private static func installSources(_ registry: ComponentRegistry, area: UUID,
                                       in state: inout ServerState) throws -> (UUID, UUID) {
        try registry.install(LocalImport(at: ComponentTests.library), state: &state)
        let library = try #require(state.installed?.values.first { $0.manifest.id == "library" })
        let files = ComponentBinding(area: area, component: library.storageKey, kind: .connector, entry: "documents")
        try state.bind(files)
        let bytes = Data("Schedule review is on Friday.".utf8)
        let doc = LibraryDocument(binding: files.id, name: "Review.md", digest: LocalImport.digest(bytes), version: 1)
        let file = registry.file(doc.id)
        try LocalImport.makeDirectory(file.deletingLastPathComponent())
        try bytes.write(to: file)
        state.documents = [doc]

        let manifest = """
        {"id":"calendarindex","name":"Calendar Index","schemaVersion":1,"minAidesVersion":"0.7.0","version":"1.0.0",
         "connectors":[{"id":"desk","name":"Milestones","entry":"connector/desk.json"}]}
        """
        let definition = """
        {"datasets":[{"id":"schedule","version":1,"collections":[{"id":"cards","schema":{"type":"object",
         "properties":{"title":{"type":"string"}}}}]}],
         "operations":[{"id":"browse","name":"Browse","description":"List milestones",
         "input":{"type":"object","properties":{"limit":{"type":"integer"}},"required":["limit"]},
         "output":{"type":"object"},"availability":["agent"],"effects":["read"],
         "execution":{"adapter":"storage","collection":"cards","action":"list"}}]}
        """
        try registry.install(LocalImport(source: "fixture", files: [
            "component.json": Data(manifest.utf8), "connector/desk.json": Data(definition.utf8)
        ]), state: &state)
        let pack = try #require(state.installed?.values.first { $0.manifest.id == "calendarindex" })
        let desk = ComponentBinding(area: area, component: pack.storageKey, kind: .connector, entry: "desk")
        let config = try #require(pack.definition(desk))
        let schema = try #require(config["datasets"]?.list.first)
        let dataset = ComponentDataset(area: area, name: "Schedule", definition: schema, manager: pack.installation)
        state.components.areaMembers = [area: [library.storageKey, pack.storageKey]]
        state.components.datasets[dataset.id] = dataset
        try state.bind(desk)
        state.components.settings[desk.id] = .object(["dataset": .id(dataset.id), "operations": .array([.string("browse")])])
        return (doc.id, desk.id)
    }

    @Test(arguments: [false, true])
    func fullMessageApprovalStaysOnItsRoute(_ selected: Bool) async throws {
        try await WorkspaceSessionTests.isolated { app, service in
            let sender = try await service.pair(code: service.host.createInvite(), name: "Sender")
            let model = ModelProfile(name: "Fixture", kind: .mock, endpoint: "", model: "context-fixture")
            let area = Area(name: "Schedule", icon: .book, sortOrder: 0)
            let chat = Chat(title: "Synthetic", role: .task, areaID: area.id)
            let registry = ComponentRegistry(workspace: service.host.directory)
            let sources = try await service.store.update { state -> (UUID, UUID)? in
                state.app.models = [model]
                state.app.areas = [area]
                state.app.chats = [chat]
                let sources = selected ? try Self.installSources(registry, area: area.id, in: &state) : nil
                state.revise()
                return sources
            }
            let state = await service.store.snapshot()
            let route = try #require(ChatModelRoute(model, in: state.app))
            let question = "Review the schedule and identify missing milestones."
            var choice = TurnSelection(revision: try #require(state.contextRevision))
            choice.modelID = model.id
            choice.preferenceRevision = state.app.settings.preferenceRevision
            choice.lookup = true
            choice.subagents = true
            choice.sharedSubagentInput = SharedSubagentInput(question)
            if let (document, connector) = sources {
                choice.documents = [document]
                choice.approved = [document, connector]
            }
            let id = UUID()
            let message = NewMessage(text: question, modelID: model.id, approveCloud: false,
                                     cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
                                     toolkitResourceID: nil, toolkitMailAccountID: nil, selection: choice,
                                     expectedRoute: route, requestID: id)
            let payload = try AppJSON.encoder().encode(message)
            let dedicated = "shared-checks"
            func post(_ group: String, _ action: String, _ body: Data) async throws -> HTTPStatus {
                let path = "/api/v1/\(group)/\(chat.id)/\(action)"
                return try await WorkspaceSessionTests.send(app, .POST, path, token: sender.token, body: body).status
            }
            func changed(_ edit: (inout NewMessage) -> Void) throws -> Data {
                var copy = message
                edit(&copy)
                return try AppJSON.encoder().encode(copy)
            }
            func wire(_ edit: (inout [String: Any], inout [String: Any]) -> Void) throws -> Data {
                var root = try #require(JSONSerialization.jsonObject(with: payload) as? [String: Any])
                var fields = try #require(root["selection"] as? [String: Any])
                edit(&root, &fields)
                root["selection"] = fields
                return try JSONSerialization.data(withJSONObject: root)
            }

            let explicitNull = try wire { _, fields in fields["sharedSubagentInput"] = NSNull() }
            let misplaced = try wire { root, fields in
                root["sharedSubagentInput"] = fields.removeValue(forKey: "sharedSubagentInput")
            }
            let other = ["messages", "attachment-messages", "selected-messages", "preferred-name",
                         "message-only", "comparison-v2"]
            for group in ["threads", "chats"] {
                for action in other {
                    #expect(try await post(group, action, payload) == .badRequest)
                    #expect(try await post(group, action, explicitNull) == .badRequest)
                    #expect(try await post(group, action, misplaced) == .badRequest)
                }
            }
            let file = ChatFileAttachment(name: "Extra.txt", text: "Outside this grant")
            let files = try JSONSerialization.jsonObject(with: AppJSON.encoder().encode([file]))
            let rejected = try [
                explicitNull, misplaced,
                wire { _, fields in fields["delivery"] = NSNull() },
                wire { root, _ in root["modelID"] = UUID().uuidString },
                wire { root, _ in root["text"] = question + " Changed." },
                wire { root, _ in root["attachments"] = files },
                changed { $0.selection = nil },
                changed { $0.selection?.sharedSubagentInput = nil },
                changed { $0.selection?.lookup = false },
                changed { $0.selection?.subagents = false },
                changed { $0.selection?.subagents = nil },
                changed { $0.selection?.modelID = UUID() },
                changed { $0.selection?.connectionID = UUID() },
                changed { $0.selection?.credentialRevision = 7 },
                changed { $0.selection?.messageOnly = true },
                changed { $0.selection?.selectedOnly = true },
                changed { $0.selection?.reference = UUID() },
                changed { $0.selection?.analysisDocuments = [UUID()] },
                changed { $0.selection?.workspaceSources = [] },
                changed { $0.expectedRoute = nil },
                changed { $0.requestID = nil },
                changed { $0.targetDevice = sender.deviceID }
            ]
            for body in rejected { #expect(try await post("threads", dedicated, body) == .badRequest) }
            let stale = try changed { $0.selection?.revision += 1 }
            #expect(try await post("chats", dedicated, stale) == .conflict)
            let empty = await service.store.snapshot()
            #expect(empty.runs.isEmpty && empty.context.requests.isEmpty)
            #expect(empty.app.chats.first?.messages.isEmpty == true)

            try #require(try await post("threads", dedicated, payload) == .ok)
            #expect(try await post("chats", dedicated, payload) == .ok)
            #expect(try await post("chats", "messages", payload) == .badRequest)
            #expect(try await post("threads", "comparison-v2", payload) == .badRequest)
            let changedBody = try changed { $0.componentLocale = "en-US" }
            #expect(try await post("chats", dedicated, changedBody) == .conflict)
            let current = await service.store.snapshot()
            try #require(current.runs.count == 1 && current.app.chats.first?.messages.count == 1)
            let run = current.runs[0]
            let digest = try TaskBasis.fingerprint(message)
            #expect(run.submissionID == id && run.submissionDigest == digest)
            let pin = try #require(current.context.requests[run.id])
            #expect(pin.selection?.sharedSubagentInput?.matches(question) == true)
            #expect(pin.selection?.delivery == nil)
            #expect(pin.selection?.documents == choice.documents)
            #expect(pin.selection?.approved == choice.approved)
            if let (document, connector) = sources {
                #expect(pin.basis?.documents[document.uuidString] != nil)
                #expect(pin.basis?.selectedConnectors == [connector])
                #expect(pin.basis?.operationGrants?[connector.uuidString] != nil)
            }
        }
    }
}
#endif
