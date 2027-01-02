import AidesCore
import AidesExecution
import CryptoKit
import Foundation
import Vapor

/// A read of the persistent conversation. It never snapshots a model input,
/// includes an in-flight user draft or reads a live tool or external source.
struct CurrentChatDocument: Sendable {
    struct Entry: Sendable, Encodable {
        let role: MessageRole?
        let text: String
    }
    let revision: UUID
    let entries: [Entry]
}

/// Text and identity, never a grant to reopen an attachment or repeat an operation.
struct SavedChatTurn: Sendable {
    let user: Message
    let reply: Message
    let revision: Int
    let index: Int
    let updates: [String]

    /// The exact input representation is also the text ranked and
    /// revalidated by history lookups. The viewer keeps each line separate.
    var modelUser: Message {
        guard !updates.isEmpty else { return user }
        let text = (try? ModelContext.priorUserText(user.text, updates: updates))
            ?? ([user.text] + updates).joined(separator: "\n")
        return Message(text, role: .user, now: user.createdAt, id: user.id)
    }
}

extension RunFollowUp {
    /// Check only the identity and words of this amendment. A replaced
    /// supplement cannot disqualify the saved question and answer.
    func submissionDigest(in request: ContextRequest) throws -> String {
        guard let basis = request.basis else { throw ObsoleteAttempt() }
        let target = basis.target
        let route = ChatModelRoute(recordedModelID: target.id, kind: target.provider, model: target.identifier,
                                   connectionID: request.connectionID, method: basis.method,
                                   credentialRevision: request.credentialRevision)
        var sent = ChatFollowUpRequest(workspaceID: request.scope.workspaceID, chatID: display.chatID,
            taskID: display.taskID, originMessageID: display.originMessageID, attemptID: display.attemptID,
            requestID: requestID, mode: display.mode, text: display.text, expectedRoute: route,
            approveCloud: cloudModel != nil, cloudPreferenceRevision: cloudPreferenceRevision)
        sent.inputPolicyVersion = basis.selectionPolicy
        return try TaskBasis.fingerprint(sent)
    }

    func appliedText(in request: ContextRequest, at position: Int) -> Bool {
        guard display.mode == .steer, display.status == .applied, steeringText != nil,
              display.sequence == position + 1, display.taskID == request.taskID,
              display.originMessageID == request.origin, display.chatID == request.scope.chatID,
              display.id == ChatSubmission.messageID(device: deviceID, chat: display.chatID, request: requestID)
        else { return false }
        return (try? submissionDigest(in: request)) == (normalizedDigest ?? digest)
    }
}

extension ServerState {
    func savedChatTurns(in chat: Chat, device: UUID, through cutoff: Int,
                        before index: Int? = nil, cloud: Bool = false) -> [SavedChatTurn] {
        guard chat.archivedAt == nil, (try? requirePairedDevice(device)) != nil,
              (try? resolve(chat)) != nil else { return [] }
        let messages = chat.messages.prefix(index ?? chat.messages.count)
        func visible(_ text: String) -> Bool {
            let level = HistoryClassification.level(text)
            return level != .credential && (!cloud || level == .ordinary)
        }
        func body(_ message: Message) -> Message? {
            guard message.privateReplyExpiry == nil, message.notificationKind == nil,
                  context.mail[message.id] == nil, visible(message.text),
                  projectedMessage(message, chatID: chat.id, deviceID: device).text.utf8.elementsEqual(message.text.utf8)
            else { return nil }
            return Message(message.text, role: message.role, now: message.createdAt, id: message.id)
        }

        var turns = [SavedChatTurn]()
        for i in messages.indices.dropLast() where messages[i].role == .user {
            let input = messages[i], answer = messages[i + 1]
            guard answer.role == .assistant else { continue }
            let request = context.requests[answer.id]
            // These consents explicitly end with the individual reply.
            // Their output is not a general grant to disclose a private field.
            guard request?.usesPreferredName != true, context.traces[answer.id]?.preferredNameRevision == nil,
                  request?.sensitiveReply == nil else { continue }
            let revision = context.traces[answer.id]?.completedAtRevision ?? 0
            guard revision <= cutoff,
                  let user = body(input), let reply = body(answer) else { continue }
            let applied = (request?.followUps ?? []).enumerated().compactMap { index, item -> RunFollowUp? in
                guard let request, request.taskID == answer.id, request.origin == input.id,
                      request.scope.chatID == chat.id, request.scope.workspaceID == workspaceID,
                      item.appliedText(in: request, at: index) else { return nil }
                return item
            }
            guard applied.allSatisfy({ visible($0.display.text) })
            else { continue }
            turns.append(SavedChatTurn(user: user, reply: reply, revision: revision, index: i,
                                       updates: applied.map(\.display.text)))
        }
        return turns
    }

    func currentChatDocument(chatID: UUID, device: UUID) throws -> CurrentChatDocument {
        try requirePairedDevice(device)
        guard let chat = app.chats.first(where: { $0.id == chatID }) else { throw Abort(.notFound) }
        guard chat.archivedAt == nil, let scope = try? resolve(chat) else { throw Abort(.forbidden) }
        let saved = savedChatTurns(in: chat, device: device, through: app.revision)
        let document = WorkingDocument(state: self, chatID: chatID, saved: saved, device: device)
        struct Retained: Encodable {
            let source: WorkingDocument.Source
            let change: UUID?
            let entries: [CurrentChatDocument.Entry]
        }
        struct Version: Encodable {
            let scope: ResolvedScope
            let device: UUID
            let model: UUID?
            let retained: [Retained]
        }
        let retained = document.pairs.map { pair in
            let edit = document.active[pair.reply.id]
            var entries = [CurrentChatDocument.Entry]()
            if let summary = edit?.summary {
                entries.append(.init(role: nil, text: summary))
            } else {
                entries.append(.init(role: .user, text: pair.user.text))
                for update in pair.updates { entries.append(.init(role: .user, text: update)) }
                entries.append(.init(role: .assistant, text: pair.reply.text))
            }
            return Retained(source: pair.source, change: edit?.call, entries: entries)
        }
        let version = Version(scope: scope, device: device, model: chat.modelID, retained: retained)
        let encoder = AppJSON.encoder()
        encoder.outputFormatting = .sortedKeys
        let digest = SHA256.hash(data: try encoder.encode(version))
        let revision = digest.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
        return CurrentChatDocument(revision: revision, entries: retained.flatMap(\.entries))
    }
}
