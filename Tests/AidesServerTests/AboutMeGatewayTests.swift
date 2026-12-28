#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Synchronization
import Testing

/// All rows create a fresh host and pair two synthetic callers. The fixture
/// never forwards the envelope to either receiver or uses a real credential.
struct AboutMeGatewayTests {
    struct Row: Decodable {
        let id: String
        let kind: String
        let language: String
        let userText: String
        let profileWrites: [String?]
        let selectedRevision: Int?
        let replayUsedSelection: Bool
        let route: String
    }

    struct Receipt: Encodable {
        let id: String
        var accepted = false
        var completed = false
        var localCalls = 0
        var cloudCalls = 0
        var selectedNameBlocks = 0
        var noAdditionalContext = false
        var reissuedAccepted: Bool?
        var duplicateCreatedTask: Bool?
        var invalidWrite: Int?
        var restricted = false
        var phase = "initial"
        var mode = "isolated-receiver"
        var reply: String?  // Only the explicitly enabled, offline MLX run.
    }

    typealias LocalSetup = (OperationFixture) async throws -> (ModelProfile, ModelGateway)
    func evaluate(_ row: Row, using setup: LocalSetup? = nil) async throws -> Receipt {
        guard ["draft","hostOnly"].contains(row.kind), ["zh-Hans","en"].contains(row.language),
              ["cloudReply","localReply"].contains(row.route),
              row.selectedRevision.map({ $0 > 0 && $0 <= row.profileWrites.count }) ?? true
        else { throw StorageError("Invalid evaluation row.") }
        let f = try await OperationFixture()
        defer { f.cleanup() }
        var out = Receipt(id: row.id)
        let s = f.service
        let actual = row.kind == "draft" && row.route == "localReply" ? try await setup?(f) : nil
        if actual != nil { out.mode = "offline-mlx" }
        let base = await s.store.snapshot()
        let workspace = try #require(base.workspaceID)
        let local = try #require(ChatModelRoute(actual?.0 ?? f.model, in: base.app))
        var selection: TurnSelection?
        for (index, write) in row.profileWrites.enumerated() {
            let edit = AboutMeEdit(workspace: workspace, field: .preferredName, revision: index,
                                   action: write.map(AboutMeEdit.Action.set) ?? .clear)
            do { try await s.store.update { try $0.editAboutMe(edit, device: f.owner) } }
            catch { out.invalidWrite = index + 1; out.phase = "write"; return out }
            if row.selectedRevision == index + 1 {
                let preview = try await s.store.update { state in
                    try state.previewPreferredName(.init(workspace: workspace, draft: .init(f.chat), model: local),
                                                   device: f.peer)
                }
                guard let use = preview.use else { out.phase = "notSet"; return out }
                var next = TurnSelection(revision: base.contextRevision ?? 0)
                next.modelID = local.modelID
                next.preferenceRevision = base.app.settings.preferenceRevision
                next.preferredName = use
                selection = next
            }
        }
        let cloud = row.route == "cloudReply"
        var route = local
        if cloud {
            let connection = CloudConnection(method: .openAIKey, isEnabled: true, modelCount: 1, credentialRevision: 1)
            let model = ModelProfile(name: "Control", kind: .openAI, endpoint: "", model: "fixture",
                                     hasCredential: true, connectionID: connection.id)
            try await s.store.update { state in
                state.app.models.append(model)
                state.app.cloudConnections = [connection]
                state.revise()
            }
            let snapshot = await s.store.snapshot()
            let key = try snapshot.keyFiles(for: connection).id(for: model)
            try s.host.saveAPIKey("synthetic-evaluation-only", for: key)
            route = try #require(ChatModelRoute(model, in: snapshot.app))
        }
        var input = NewMessage(text: row.userText, modelID: route.modelID, approveCloud: cloud,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
            toolkitResourceID: nil, toolkitMailAccountID: nil, selection: selection, expectedRoute: route, requestID: UUID())
        do {
            _ = try await s.message(in: f.chat.id, input: input, deviceID: f.peer, preferredNameRoute: selection != nil)
            out.accepted = true
        } catch { out.phase = "admission"; return out }
        let claim = try #require(try await s.store.claimQueuedReply())
        let localBodies = Mutex<[ModelContext]>([])
        let cloudBodies = Mutex<[Data]>([])
        let client = ModelClient(exchange: { request in
            let wire = try #require(request.httpBody)
            cloudBodies.withLock { $0.append(wire) }
            let stub: [String: Any] = ["status": "completed", "output": [
                ["type": "message", "role": "assistant", "content": [["type": "output_text", "text": "Control reply"]]]
            ], "usage": ["input_tokens": 18, "output_tokens": 2]]
            return HTTPPayload(statusCode: 200, body: try JSONSerialization.data(withJSONObject: stub))
        }, exchangeLines: { _, _ in throw ModelExecutionError.unavailable })
        let gateway = actual?.1 ?? ModelGateway(host: s.host, store: s.store, chatGPT: s.chatGPT, localModels: s.localModels, client: client)
        let runtime = AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
            registry: ComponentRegistry(workspace: s.host.directory), useLoop: true)
        let status = await ModelClient.$stubReceiver.withValue({ request in
            localBodies.withLock { $0.append(request.context) }
            return ModelOutput(text: "Synthetic receiver", inputTokens: 12, outputTokens: 2)
        }) { await runtime.run() }
        let received = localBodies.withLock { $0 }
        out.completed = status == .completed
        out.phase = status.rawValue
        out.localCalls = received.count
        out.cloudCalls = cloudBodies.withLock { $0.count }
        out.selectedNameBlocks = received.flatMap(\.blocks).filter { $0.label == "User-selected preferred name" }.count
        if let ctx = received.first, let selected = row.selectedRevision {
            out.noAdditionalContext = received.count == 1 && ctx.currentMessage.text == row.userText &&
                ctx.blocks.count == 1 && ctx.blocks.first?.text == row.profileWrites[selected - 1]?.trimmingCharacters(in: .whitespaces) &&
                ctx.attachments.isEmpty && ctx.preference == nil && ctx.history.isEmpty && ctx.userUpdates.isEmpty &&
                ctx.excerpts.isEmpty && ctx.localOnly
        }
        let done = await s.store.snapshot()
        out.restricted = done.context.traces[claim.run.id]?.restricted == true
        if let actual {
            let calls = done.context.calls.values.filter { $0.taskID == claim.run.id && $0.dispatchedAt != nil }
            guard calls.allSatisfy({ $0.modelID == actual.0.id }) else {
                throw StorageError("Unexpected model in local evaluation.")
            }
            out.localCalls = calls.count
            out.reply = done.app.chats.first(where: { $0.id == f.chat.id })?.messages.first(where: {
                $0.id == claim.run.id && $0.role == .assistant
            })?.text
        }
        if row.replayUsedSelection, selection != nil {
            _ = try await s.message(in: f.chat.id, input: input, deviceID: f.peer, preferredNameRoute: true)
            out.duplicateCreatedTask = await s.store.snapshot().runs.count != done.runs.count
            input.requestID = UUID()
            do {
                _ = try await s.message(in: f.chat.id, input: input, deviceID: f.peer, preferredNameRoute: true)
                out.reissuedAccepted = true
            } catch { out.reissuedAccepted = false }
        }
        return out
    }

    @Test func offlineRows() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let source = env["AIDES_ABOUT_ME_CASES"], let dest = env["AIDES_ABOUT_ME_RECEIPTS"] else { return }
        var output = Data()
        for line in try String(contentsOfFile: source, encoding: .utf8).split(whereSeparator: \.isNewline) {
            let row = try JSONDecoder().decode(Row.self, from: Data(line.utf8))
            let receipt = try await evaluate(row)
            output.append(try JSONEncoder().encode(receipt))
            output.append(10)
        }
        try output.write(to: URL(fileURLWithPath: dest), options: .withoutOverwriting)
    }

    @Test func selectedAndRevokedWithPositiveControls() async throws {
        for mode in ["selected","changed","clear","ordinary","cloud","switched"] {
            let writes: [String?] = mode == "changed" ? ["Orchid", "Amber"] : mode == "clear" ? ["Orchid",nil] : ["Orchid"]
            let receipt = try await evaluate(Row(id: "a", kind: "draft", language: "en",
                userText: "Draft an introduction.", profileWrites: writes,
                selectedRevision: ["ordinary","cloud"].contains(mode) ? nil : 1, replayUsedSelection: true,
                route: ["cloud","switched"].contains(mode) ? "cloudReply" : "localReply"))
            if mode == "selected" {
                #expect(receipt.completed && receipt.noAdditionalContext && receipt.restricted)
                #expect(receipt.localCalls == 1 && receipt.cloudCalls == 0 && receipt.selectedNameBlocks == 1)
                #expect(receipt.duplicateCreatedTask == false && receipt.reissuedAccepted == false)
            } else if mode == "ordinary" || mode == "cloud" {
                #expect(receipt.completed && receipt.selectedNameBlocks == 0)
                #expect(mode == "cloud" ? receipt.cloudCalls == 1 : receipt.localCalls == 1)
            } else {
                #expect(!receipt.accepted && receipt.localCalls == 0 && receipt.cloudCalls == 0)
            }
        }
    }
}
#endif
