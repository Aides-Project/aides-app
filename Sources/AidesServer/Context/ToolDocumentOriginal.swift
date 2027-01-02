import AidesCore
import Foundation

/// A private locator for bytes in a user-maintained note or an earlier
/// message. Never stores a result, prompt, label, path, query, or handle.
struct ToolDocumentOriginal: Codable, Sendable {
    let kind: ContextKind
    fileprivate let id: UUID
    fileprivate let version: Int
    fileprivate let role: MessageRole?
    fileprivate let sourceDigest: String
    fileprivate let position: String?
    fileprivate let start: Int
    fileprivate let count: Int
    fileprivate let digest: String

    // A partial excerpt must not displace the accessible full message
    // from the remainder of the document.
    var completeHistoryID: UUID? { kind == .history && digest == sourceDigest ? id : nil }

    fileprivate init?(kind: ContextKind, id: UUID, version: Int, role: MessageRole? = nil,
                      original: String, sent: String, excerpt: HistoryExcerpt? = nil) {
        guard !sent.isEmpty, HistoryClassification.level(original) == .ordinary,
              HistoryClassification.level(sent) == .ordinary else { return nil }
        self.kind = kind
        self.id = id
        self.role = role
        self.version = version
        sourceDigest = DocumentFrame.digest(original)
        digest = DocumentFrame.digest(sent)
        count = sent.utf8.count
        // HistoryExcerpt has independently validated its host-issued ranges.
        // A discontiguous excerpt can legitimately contain host ellipses.
        position = excerpt?.location.position
        let bytes = Data((excerpt?.text ?? original).utf8), part = Data(sent.utf8)
        guard let match = bytes.range(of: part),
              bytes.range(of: part, in: (match.lowerBound + 1)..<bytes.endIndex) == nil else { return nil }
        start = match.lowerBound
    }

    fileprivate func resolved(in original: String, message: Message?) -> String? {
        guard !original.isEmpty, HistoryClassification.level(original) == .ordinary,
              DocumentFrame.digest(original) == sourceDigest, count > 0, start >= 0 else { return nil }
        let source: String
        if let position {
            guard let message, let excerpt = HistoryExcerpt(restoring: message, version: version,
                at: SourceLocation(id, version: version, position: position)) else { return nil }
            source = excerpt.text
        } else {
            source = original
        }
        guard start < source.utf8.count, count <= source.utf8.count - start,
              let text = try? TurnReadingPages.bytes(source, in: start..<(start + count)),
              DocumentFrame.digest(text) == digest,
              HistoryClassification.level(text) == .ordinary else { return nil }
        return text
    }
}

extension ServerState {
    private func toolNote(_ id: UUID, version: Int, pin: ContextRequest) -> ContextNote? {
        guard let note = context.notes[id], note.id == id, note.version == version,
              note.type != .instruction, !note.automatic, note.source == nil,
              note.modelContentLevel == .ordinary, note.availableForRead(through: pin.cutoff),
              pin.basis?.allows(note) == true, pin.scope.path.contains(note.scope),
              pin.basis?.target.provider.isLocal == true || note.eligible,
              disabledMemory?.contains(note.scope) != true else { return nil }
        return note
    }

    /// Only the dispatch code supplies this fitted block. The citation is
    /// a host-issued kind discriminator, never an authorization source.
    func toolOriginal(for block: ContextBlock, plan: ContextPlan, pin: ContextRequest) -> ToolDocumentOriginal? {
        guard pin.recordsDocument, plan.dependencies.taskID == pin.taskID,
              plan.dependencies.attemptID == pin.attemptID, pin.attemptID != nil,
              let uses = plan.dependencies.blocks[block.citation], uses.count == 1,
              let use = uses.first else { return nil }
        let location = plan.dependencies.toolOriginalLocations[block.citation]
        let reading = block.kind == .progress && block.citation.hasPrefix("read-g") && location != nil
        switch use {
        case let .note(id, version):
            guard block.kind == .memory || (reading && location == SourceLocation(id, version: version)),
                  let note = toolNote(id, version: version, pin: pin) else { return nil }
            return .init(kind: .memory, id: id, version: version, original: note.value, sent: block.text)
        case let .history(id, role, text):
            guard reading || block.kind == .history, role != .system,
                  pin.basis?.blocksEarlierChat == false, context.forgotten[id] == nil,
                  let message = app.chats.first(where: { $0.id == pin.scope.chatID })?.messages.first(where: { $0.id == id }),
                  message.role == role, message.privateReplyExpiry == nil, message.notificationKind == nil,
                  message.handoff == nil, message.text.utf8.elementsEqual(text.utf8)
            else { return nil }
            let trace = plan.trace.sources.first { $0.id == block.citation && $0.kind == .history }?.location
            guard let source = reading ? location : trace, source.id == id,
                  let excerpt = HistoryExcerpt(restoring: message, version: source.version, at: source)
            else { return nil }
            return .init(kind: .history, id: id, version: source.version,
                         role: role, original: text, sent: block.text, excerpt: excerpt)
        default: return nil
        }
    }

    /// The caller has rechecked the pairing, task and recipient. Its
    /// visible map additionally applies device-specific message projection.
    func toolOriginalSection(_ stamp: ToolDocumentOriginal, id: String, pin: ContextRequest,
                             history: ChatHistory, visible: [UUID: Message]) -> ContextDocumentView.Section? {
        guard pin.recordsDocument else { return nil }
        let text: String?
        var expiry: Date?
        switch stamp.kind {
        case .memory:
            guard stamp.role == nil, let note = toolNote(stamp.id, version: stamp.version, pin: pin) else { return nil }
            expiry = note.expires
            text = stamp.resolved(in: note.value, message: nil)
        case .history:
            guard pin.basis?.blocksEarlierChat == false, let message = visible[stamp.id],
                  message.id == stamp.id, message.role == stamp.role, message.role != .system,
                  message.handoff == nil, message.privateReplyExpiry == nil, message.notificationKind == nil,
                  !history.restrictedIDs.contains(stamp.id), context.forgotten[stamp.id] == nil,
                  history.earlier.contains(where: { $0.id == stamp.id }) || history.automaticRecent.contains(where: { $0.id == stamp.id }),
                  history.version(of: message) == stamp.version else { return nil }
            text = stamp.resolved(in: message.text, message: message)
        default: return nil
        }
        guard let text else { return nil }
        return .init(id: id, kind: stamp.kind, role: stamp.role,
                     sources: [SourceLocation(stamp.id, version: stamp.version)], text: text,
                     originals: [], summarized: false, loaded: true, expires: expiry)
    }
}
