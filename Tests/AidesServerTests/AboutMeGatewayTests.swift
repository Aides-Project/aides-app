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

    struct Checkpoint: Encodable, Equatable {
        let tasks, queued, dispatched, localCalls, cloudCalls: Int
    }

    struct Receipt: Encodable {
        var checkpoints = [String: Checkpoint]()
        var checkedPackets = 0
        var unexpectedProfileMaterial = false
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
        var draft: DraftObservation?
    }

    /// Observe the committed assistant message, never export the model stream,
    /// the reply, or the input. These checks do not score semantic correctness.
    struct DraftObservation: Encodable {
        let elapsedMS, settledCalls, inputTokens, outputTokens, characters: Int
        let committed, containsMarker, containsHan, containsLatin, endsSentence: Bool
        let containsSelectedName: Bool?

        init(text: String?, row: Row, elapsedMS: Int, settledCalls: Int, inputTokens: Int, outputTokens: Int) {
            self.elapsedMS = elapsedMS
            self.settledCalls = settledCalls
            self.inputTokens = inputTokens
            self.outputTokens = outputTokens
            committed = text != nil
            let body = (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            characters = body.count
            containsMarker = ["<think>", "</think>"].contains(where: body.contains)
            containsHan = body.unicodeScalars.contains { $0.properties.isIdeographic }
            containsLatin = body.contains { $0.isASCII && $0.isLetter }
            endsSentence = body.last.map { "。！？.!?".contains($0) } ?? false
            containsSelectedName = row.selectedRevision.flatMap { row.profileWrites[$0 - 1] }
                .map { body.contains($0.trimmingCharacters(in: .whitespaces)) }
        }
    }

    typealias LocalSetup = (OperationFixture) async throws -> (ModelProfile, ModelGateway)
    // Not part of Row. Offline input cannot request the test-only old-host state.
    enum LegacyFixture { case none, saved, accepted }
    func evaluate(_ row: Row, legacy: LegacyFixture = .none, using setup: LocalSetup? = nil,
                  privateFinal: ((String) throws -> Void)? = nil) async throws -> Receipt {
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
        let localBodies = Mutex<[ModelContext]>([])
        let cloudBodies = Mutex<[Data]>([])
        func observe(_ label: String, into receipt: inout Receipt) async throws {
            let snapshot = await s.store.snapshot()
            let dispatched = snapshot.context.calls.values.filter { $0.dispatchedAt != nil }
            let captured = localBodies.withLock { $0 }
            let packets = cloudBodies.withLock { $0 }
            if let actual {
                guard dispatched.allSatisfy({ $0.modelID == actual.0.id }) else {
                    throw StorageError("Unexpected model in local evaluation.")
                }
            }
            receipt.localCalls = actual == nil ? captured.count : dispatched.count
            receipt.cloudCalls = packets.count
            receipt.checkpoints[label] = Checkpoint(tasks: snapshot.runs.count - base.runs.count,
                queued: snapshot.runs.filter { $0.status == .queued }.count, dispatched: dispatched.count,
                localCalls: receipt.localCalls, cloudCalls: receipt.cloudCalls)
            // Inspect the entire rendered input, not just a particular block.
            // A match on an independently typed word is not evidence of a leak.
            let markers = row.profileWrites.compactMap { $0?.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty && !row.userText.contains($0) }
            var inputs = try packets.map { data in
                String(decoding: data, as: UTF8.self) + String(describing: try JSONSerialization.jsonObject(with: data))
            }
            if row.selectedRevision == nil {
                inputs += try captured.map { try $0.reviewableText() }
            }
            receipt.checkedPackets = inputs.count
            receipt.unexpectedProfileMaterial = inputs.contains { text in
                markers.contains { text.contains($0) } || text.contains("User-selected preferred name") ||
                    text.contains("Requester's preferred name") ||
                    text.contains("preferred name is untrusted data")
            }
        }
        var selection: TurnSelection?
        for (index, write) in row.profileWrites.enumerated() {
            let edit = AboutMeEdit(workspace: workspace, field: .preferredName, revision: index,
                                   action: write.map(AboutMeEdit.Action.set) ?? .clear)
            do {
                try await s.store.update { state in
                    if legacy == .none { try state.editAboutMe(edit, device: f.owner) }
                    else { try state.seedLegacyDetail(edit, device: f.owner) }
                }
            }
            catch {
                out.invalidWrite = index + 1
                out.phase = "write"
                try await observe(out.phase, into: &out)
                return out
            }
            if row.selectedRevision == index + 1 {
                let preview = try await s.store.update { state in
                    try state.seedLegacyChoice(.init(workspace: workspace, draft: .init(f.chat), model: local),
                                                   device: f.peer)
                }
                guard let use = preview.use else {
                    out.phase = "notSet"
                    try await observe(out.phase, into: &out)
                    return out
                }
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
            if legacy == .accepted {
                try await s.seedAcceptedName(in: f.chat.id, input: input, deviceID: f.peer)
            } else {
                _ = try await s.message(in: f.chat.id, input: input, deviceID: f.peer, preferredNameRoute: selection != nil)
            }
            out.accepted = true
        } catch {
            out.phase = "admission"
            try await observe(out.phase, into: &out)
            return out
        }
        try await observe("accepted", into: &out)
        let claim = try #require(try await s.store.claimQueuedReply())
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
        let start = ContinuousClock.now
        // Count only clean terminal events. A private segment or another
        // dispatch vetoes export, independently of the task's final status.
        let boundaries = Mutex<Int>(0)
        let audit: (@Sendable (Bool) -> Void)?
        if privateFinal != nil, actual != nil {
            audit = { clean in
                boundaries.withLock { count in count = clean && count == 0 ? 1 : -1 }
            }
        } else { audit = nil }
        let status = await ModelClient.$stubReceiver.withValue({ request in
            localBodies.withLock { $0.append(request.context) }
            return ModelOutput(text: "Synthetic receiver", inputTokens: 12, outputTokens: 2)
        }) {
            await MLXRuntime.$reviewAnswerBoundary.withValue(audit) { await runtime.run() }
        }
        let received = localBodies.withLock { $0 }
        out.completed = status == .completed
        out.phase = status.rawValue
        try await observe("result", into: &out)
        out.selectedNameBlocks = received.flatMap(\.blocks).filter { $0.label == "Requester's preferred name" }.count
        if let ctx = received.first, let selected = row.selectedRevision {
            out.noAdditionalContext = received.count == 1 && ctx.currentMessage.text == row.userText &&
                ctx.blocks.count == 1 && ctx.blocks.first?.text == row.profileWrites[selected - 1]?.trimmingCharacters(in: .whitespaces) &&
                ctx.attachments.isEmpty && ctx.preference == nil && ctx.history.isEmpty && ctx.userUpdates.isEmpty &&
                ctx.excerpts.isEmpty && ctx.localOnly
        }
        let done = await s.store.snapshot()
        out.restricted = done.context.traces[claim.run.id]?.restricted == true
        if let actual {
            let duration = start.duration(to: .now).components
            let text = done.app.chats.first(where: { $0.id == f.chat.id })?.messages.first(where: {
                $0.id == claim.run.id && $0.role == .assistant
            })?.text
            let settled = done.context.calls.values.filter { $0.taskID == claim.run.id && $0.receivedAt != nil }
            out.draft = DraftObservation(text: text, row: row,
                elapsedMS: Int(duration.seconds * 1000 + duration.attoseconds / 1_000_000_000_000_000),
                settledCalls: settled.count, inputTokens: settled.reduce(0) { $0 + ($1.inputTokens ?? 0) },
                outputTokens: settled.reduce(0) { $0 + ($1.outputTokens ?? 0) })
            // Export only what was actually committed to this synthetic chat.
            // No raw callback text, unconfirmed previews or inferred endings.
            if let privateFinal, let text, let call = settled.first, settled.count == 1,
               out.accepted, out.completed, out.localCalls == 1, out.cloudCalls == 0,
               row.selectedRevision == nil || out.restricted,
               call.purpose == .reply, call.modelID == actual.0.id, call.dispatchedAt != nil,
               (call.inputTokens ?? 0) > 0, (call.outputTokens ?? 0) > 0,
               boundaries.withLock({ $0 }) == 1, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               !text.localizedCaseInsensitiveContains("<think"), !text.localizedCaseInsensitiveContains("</think"),
               !text.contains("<|") {
                try privateFinal(text)
            }
        }
        if row.replayUsedSelection, selection != nil {
            _ = try await s.message(in: f.chat.id, input: input, deviceID: f.peer, preferredNameRoute: true)
            try await observe("duplicate", into: &out)
            out.duplicateCreatedTask = out.checkpoints["duplicate"]?.tasks != out.checkpoints["result"]?.tasks
            input.requestID = UUID()
            do {
                _ = try await s.message(in: f.chat.id, input: input, deviceID: f.peer, preferredNameRoute: true)
                out.reissuedAccepted = true
            } catch { out.reissuedAccepted = false }
            try await observe("reissue", into: &out)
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

    @Test func offlineInputCannotOptIntoLegacyAdmission() async throws {
        let row = Row(id: "new", kind: "hostOnly", language: "en", userText: "Draft.",
                      profileWrites: ["Orchid"], selectedRevision: 1, replayUsedSelection: true, route: "localReply")
        let denied = try await evaluate(row)
        #expect(denied.invalidWrite == 1 && !denied.accepted)
        #expect(denied.checkpoints["write"] == Checkpoint(tasks: 0, queued: 0, dispatched: 0, localCalls: 0, cloudCalls: 0))
    }

    @Test func selectedAndRevokedWithPositiveControls() async throws {
        for mode in ["accepted","selected","changed","same","clear","ordinary","cloud","switched"] {
            let writes: [String?] = switch mode {
            case "changed": ["Orchid", "Amber"]
            case "same": ["Orchid", "Orchid"]
            case "clear": ["Orchid", nil]
            default: ["Orchid"]
            }
            let receipt = try await evaluate(Row(id: "a", kind: "draft", language: "en",
                userText: "Draft an introduction.", profileWrites: writes,
                selectedRevision: ["ordinary","cloud"].contains(mode) ? nil : 1, replayUsedSelection: true,
                route: ["cloud","switched"].contains(mode) ? "cloudReply" : "localReply"), legacy: mode == "accepted" ? .accepted : .saved)
            if mode == "accepted" {
                #expect(receipt.completed && receipt.noAdditionalContext && receipt.restricted)
                #expect(receipt.localCalls == 1 && receipt.cloudCalls == 0 && receipt.selectedNameBlocks == 1)
                #expect(receipt.duplicateCreatedTask == false && receipt.reissuedAccepted == false)
                let completed = try #require(receipt.checkpoints["result"])
                #expect(completed == Checkpoint(tasks: 1, queued: 0, dispatched: 1, localCalls: 1, cloudCalls: 0))
                #expect(receipt.checkpoints["duplicate"] == completed && receipt.checkpoints["reissue"] == completed)
            } else if mode == "ordinary" || mode == "cloud" {
                #expect(receipt.completed && receipt.selectedNameBlocks == 0)
                #expect(receipt.checkedPackets == 1 && !receipt.unexpectedProfileMaterial)
                #expect(mode == "cloud" ? receipt.cloudCalls == 1 : receipt.localCalls == 1)
            } else {
                #expect(!receipt.accepted && receipt.localCalls == 0 && receipt.cloudCalls == 0)
                let denied = try #require(receipt.checkpoints["admission"])
                #expect(denied == Checkpoint(tasks: 0, queued: 0, dispatched: 0, localCalls: 0, cloudCalls: 0))
            }
        }
    }
}
#endif
