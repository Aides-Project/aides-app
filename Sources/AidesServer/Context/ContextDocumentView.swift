import AidesCore
import AidesExecution
import CryptoKit
import Foundation

/// A receipt of what survived the final transport fit. It holds no prompt,
/// attachment data, paths, labels, tool output, or application instructions.
struct DocumentFrame: Codable, Sendable {
    let ordinal: Int
    let entries: [Entry]

    struct Entry: Codable, Sendable {
        let kind: ContextKind
        var id: UUID?
        var role: MessageRole?
        var digest: String?
        var preferenceRevision: Int?
        var noteVersion: Int?
        var update: Bool?
    }

    static func digest(_ text: String) -> String { LocalImport.digest(Data(text.utf8)) }
}

struct ContextDocumentView: Sendable {
    let taskID: UUID
    let callID: UUID
    let revision: UUID
    let sections: [Section]

    struct Section: Sendable, Encodable {
        let id: String
        let kind: ContextKind
        let role: MessageRole?
        let sources: [SourceLocation]
        let text: String?
        let originals: [Message]
        let summarized: Bool
        let loaded: Bool
    }
}

extension ContextRequest {
    var recordsDocument: Bool {
        documentSequence != nil && basisVersion == 1 && basis?.defaultTools == true &&
        basis?.isolated == false && sensitiveReply == nil && homeResearch == nil &&
        handoffDigest == nil && !usesPreferredName && !steering.noLookup
    }
}

extension ServerState {
    mutating func captureDocumentFrame(id: UUID, plan: ContextPlan, input: ModelContext) throws {
        guard let call = context.calls[id], let pin = context.requests[call.taskID],
              pin.recordsDocument, pin.attemptID == call.attemptID, pin.modelID == call.modelID,
              call.dispatchedAt != nil, call.documentFrame == nil,
              let previous = pin.documentSequence, previous >= 0, previous < Int.max,
              context.mail[call.taskID] == nil, input.currentMessage.sourceMessageID == pin.origin else { return }
        var entries = [DocumentFrame.Entry]()
        if let preference = input.preference {
            entries.append(.init(kind: .instruction, digest: DocumentFrame.digest(preference.text),
                                 preferenceRevision: preference.revision))
        }
        for message in input.history {
            entries.append(.init(kind: .history, id: message.sourceMessageID,
                role: message.role == .user ? .user : .assistant, digest: DocumentFrame.digest(message.text)))
        }
        for block in input.blocks {
            // Never use the model-facing title as a selector.
            if let uses = plan.dependencies.blocks[block.citation], uses.count == 1,
               case let .note(note, _) = uses.first, let value = context.notes[note] {
                entries.append(.init(kind: block.kind, id: note, digest: DocumentFrame.digest(block.text),
                                     noteVersion: value.version))
            } else if let source = plan.trace.sources.first(where: { $0.id == block.citation }),
                      source.kind == .history || source.kind == .reference {
                entries.append(.init(kind: block.kind, id: source.location.id, digest: DocumentFrame.digest(block.text)))
            } else {
                entries.append(.init(kind: block.kind))
            }
        }
        for _ in input.attachments { entries.append(.init(kind: .reference)) }
        for _ in input.excerpts { entries.append(.init(kind: .history)) }
        entries.append(.init(kind: .input, id: pin.origin, role: .user, digest: DocumentFrame.digest(input.currentMessage.text)))
        let amendments = pin.steering.entries
        for (index, text) in input.userUpdates.enumerated() {
            let entry = amendments.indices.contains(index) ? amendments[index] : nil
            entries.append(.init(kind: .input, id: entry?.id, role: .user, digest: DocumentFrame.digest(text), update: true))
        }
        context.requests[pin.taskID]?.documentSequence = previous + 1
        context.calls[id]?.documentFrame = .init(ordinal: previous + 1, entries: entries)
    }

    private func documentAccess(_ task: UUID, _ device: UUID) throws -> (Run, ContextRequest, Chat, Int) {
        try requirePairedDevice(device)
        guard let pin = context.requests[task], pin.recordsDocument, pin.needsNewApproval != true,
              let work = runs.first(where: { $0.id == task }),
              let model = replyProfile(for: work), context.mail[task] == nil,
              let chat = app.chats.first(where: { $0.id == work.chatID }),
              includesOriginal(pin.origin, through: pin.cutoff), context.forgotten[pin.origin] == nil
        else { throw ObsoleteAttempt() }
        try validateRequest(work, model: model)
        let origin = try work.acceptedInput(in: chat, request: pin)
        guard origin.message.privateReplyExpiry == nil else { throw ObsoleteAttempt() }
        return (work, pin, chat, origin.index)
    }

    func contextDocumentCalls(for task: UUID, device: UUID) throws -> [UUID] {
        let (_, pin, _, _) = try documentAccess(task, device)
        var stamped = [(UUID, Int)]()
        for (id, call) in context.calls where call.taskID == task {
            guard call.attemptID == pin.attemptID, call.dispatchedAt != nil, call.subagent == nil,
                  call.modelID == pin.modelID, call.purpose == .reply || call.purpose == .lookup,
                  let frame = call.documentFrame, frame.ordinal > 0, frame.ordinal <= (pin.documentSequence ?? 0)
            else { continue }
            stamped.append((id, frame.ordinal))
        }
        guard Set(stamped.map(\.1)).count == stamped.count else { throw ObsoleteAttempt() }
        return stamped.sorted { $0.1 < $1.1 }.map(\.0)
    }

    func contextDocument(for task: UUID, device: UUID, call: UUID? = nil) throws -> ContextDocumentView {
        let (work, pin, chat, index) = try documentAccess(task, device)
        let records = try contextDocumentCalls(for: task, device: device)
        guard let id = call ?? records.last, records.contains(id), let frame = context.calls[id]?.documentFrame
        else { throw ObsoleteAttempt() }
        let history = ChatHistory(self, chat: chat, before: index, work: work, local: pin.basis?.target.provider.isLocal == true)
        var sections = [ContextDocumentView.Section]()
        var visible = [UUID: Message]()
        var present = Set<UUID>()
        let candidates = history.earlier + history.automaticRecent
        for message in candidates + [chat.messages[index]] {
            guard message.privateReplyExpiry == nil, message.notificationKind == nil,
                  context.forgotten[message.id] == nil, !history.restrictedIDs.contains(message.id),
                  HistoryClassification.level(message.text) == .ordinary,
                  projectedMessage(message, chatID: chat.id, deviceID: device).text.utf8.elementsEqual(message.text.utf8)
            else { continue }
            visible[message.id] = message
        }
        func add(_ kind: ContextKind, _ text: String?, role: MessageRole? = nil, source: UUID? = nil,
                 loaded: Bool = true) {
            let locations = source.map { [SourceLocation($0)] } ?? []
            sections.append(.init(id: String(sections.count), kind: kind, role: role, sources: locations,
                                  text: text, originals: [], summarized: false, loaded: loaded))
        }
        for entry in frame.entries {
            var content: String?
            var source: UUID?
            if let version = entry.preferenceRevision, version == app.settings.preferenceRevision {
                content = String(app.settings.preference.prefix(2_000))
            } else if let key = entry.id {
                if let version = entry.noteVersion, let note = context.notes[key], note.version == version,
                   pin.basis?.allows(note) == true, pin.scope.path.contains(note.scope),
                   disabledMemory?.contains(note.scope) != true, note.source == nil {
                    content = note.value
                } else if entry.update == true, let update = pin.steering.entries.first(where: { $0.id == key }),
                          (try? requirePairedDevice(update.device)) != nil, includesOriginal(key, through: app.revision) {
                    content = update.text
                } else if let message = visible[key], entry.role == nil || message.role == entry.role {
                    content = message.text
                    source = key
                }
            }
            guard let content, DocumentFrame.digest(content) == entry.digest, HistoryClassification.level(content) == .ordinary
            else { add(entry.kind, nil); continue }
            add(entry.kind, content, role: entry.role, source: source)
            if let source { present.insert(source) }
        }
        for message in candidates where visible[message.id] != nil && !present.contains(message.id) {
            add(.history, message.text, role: message.role, source: message.id, loaded: false)
        }
        // Access changes invalidate a pagination cursor even on the same call.
        let encoder = AppJSON.encoder()
        encoder.outputFormatting = .sortedKeys
        let data = try encoder.encode(sections)
        let bytes = Array(SHA256.hash(data: Data((id.uuidString + device.uuidString).utf8) + data).prefix(16))
        let revision = bytes.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
        return .init(taskID: task, callID: id, revision: revision, sections: sections)
    }
}
