import AidesCore
import Foundation
import Vapor

enum ChatProjection {
    // Process rollback applies to all devices, including work resumed outside
    // a request. It never changes stored messages, ownership or retention.
    static let available = ProcessInfo.processInfo.environment["AIDES_DISABLE_PRESENTATION"] != "1"

    // Only protocol support is ambient. The requesting device always
    // comes from the authenticated service argument, never a wire field.
    @TaskLocal static var enabled = false
    @TaskLocal static var turnEnabled = false
    @TaskLocal static var projectEditEnabled = false

    static func withRequest(_ request: Request, respond: () async throws -> Response) async throws -> Response {
        let negotiated = available && request.headers[ChatPresentationProtocol.header] == [ChatPresentationProtocol.version]
        let turn = negotiated && request.headers[ChatPresentationProtocol.turnHeader] == [ChatPresentationProtocol.turnVersion]
        // Only a client with the full reply UI can review or reverse an
        // in-turn edit. Keep standalone history, binding and device RPCs
        // independent, including when this host is in text-only mode.
        let edits = request.headers[ProjectEditProtocol.header] == [ProjectEditProtocol.version]
            && (turn || standaloneEdit(request))
        return try await $enabled.withValue(negotiated) {
            try await $turnEnabled.withValue(turn) {
                let response = try await $projectEditEnabled.withValue(edits) { try await respond() }
                if edits {
                    response.headers.replaceOrAdd(name: ProjectEditProtocol.header, value: ProjectEditProtocol.version)
                }
                if negotiated {
                    response.headers.replaceOrAdd(name: ChatPresentationProtocol.header, value: ChatPresentationProtocol.version)
                }
                if turn {
                    response.headers.replaceOrAdd(name: ChatPresentationProtocol.turnHeader, value: ChatPresentationProtocol.turnVersion)
                }
                return response
            }
        }
    }

    private static func standaloneEdit(_ request: Request) -> Bool {
        let path = request.url.path.split(separator: "/")
        guard path.starts(with: ["api", "v1"]) else { return false }
        return ProjectEditProtocol.standalone(path.dropFirst(2).map(String.init))
    }
}

extension ServerState {
    /// Shared by complete snapshots (including mutation responses) and journal
    /// deltas. Never reuse another caller's projection or fetch artifact bytes.
    func projectedMessage(_ original: Message, chatID: UUID, deviceID: UUID?, handoff: HandoffDisplay? = nil) -> Message {
        var message = original
        message.discardPrivateReply()
        // A report can quote both originals. The shared chat and the private
        // Home view must lose those quotations together, including in deltas.
        if message.role == .assistant, let pin = context.requests[message.id],
           let grant = pin.homeResearch, grant.sourceEpoch != nil {
            guard pin.scope.chatID == chatID, let deviceID, (try? requirePairedDevice(deviceID)) != nil,
                  researchSourceAvailable(pin), grant.answerDigest == LocalImport.digest(Data(message.text.utf8)) else {
                let hidden = message.text.range(of: #"\p{Han}"#, options: .regularExpression) != nil
                    ? "来源已不可用。" : "The source is no longer available."
                return Message(hidden, role: .assistant, now: message.createdAt, id: message.id)
            }
        }
        // Never trust a cached or imported wire projection. Both endpoints
        // are rebuilt only from the server's private ledger for this caller.
        message.handoff = nil
        message.turnIdentity = nil
        if let handoff, handoff.chatID == chatID,
           message.role == (handoff.notice.incoming ? .user : .assistant),
           let deviceID, (try? requirePairedDevice(deviceID)) != nil {
            message = handoff.fallback(for: message)
            message.handoff = handoff.notice
            return message
        }
        // A host-computed value also appears in the plain reply. Redact it
        // before returning a legacy projection or a disabled presentation.
        if message.role == .assistant, let summary = message.presentation?.blocks.first,
           summary.id.hasPrefix("src1:"), summary.id.hasSuffix(":summary"),
           !canDisplayReplySource(summary, chat: chatID, task: message.id, device: deviceID) {
            let hidden = summary.text?.range(of: #"\p{Han}"#, options: .regularExpression) != nil
                ? "来源已不可用。" : "The source is no longer available."
            message = Message(hidden, role: message.role, now: message.createdAt, id: message.id,
                              presentation: message.presentation)
        }
        guard message.role != .system, let deviceID, ChatProjection.available, ChatProjection.enabled,
              (try? requirePairedDevice(deviceID)) != nil else {
            message.presentation = nil
            return message
        }
        if context.mail[message.id] != nil {
            // A private turn remains text-only. Its durable placeholder must
            // survive missing authority, expiry and replacement of the source.
            message.presentation = nil
            return mailDisplay(message, chatID: chatID, deviceID: deviceID)
        }

        if message.role == .assistant {
            message = projectChatCards(message, device: deviceID)
            message.turnIdentity = completedChatTurn(message.id, chatID: chatID)
        }
        guard let presentation = message.presentation else { return message }
        var blocks = presentation.blocks
        var changed = false
        for index in blocks.indices {
            let block = blocks[index]
            if !canDisplayReplySource(block, chat: chatID, task: message.id, device: deviceID) {
                let hidden = block.fallback.range(of: #"\p{Han}"#, options: .regularExpression) != nil
                    ? "来源已不可用。" : "The source is no longer available."
                blocks[index] = MessageBlock(id: "unavailable-\(index)", kind: "fallback", fallback: hidden)
                changed = true
                continue
            }
            guard let ref = block.artifact,
                  !canDisplayArtifact(ref, chatID: chatID, messageID: message.id, deviceID: deviceID) else { continue }
            // Never send a denied block's metadata, inline body or locator.
            blocks[index] = MessageBlock(id: block.id, kind: "fallback", fallback: block.fallback)
            changed = true
        }
        if changed {
            if message.role == .user { blocks.removeAll { $0.artifact == nil } }
            message.presentation = MessagePresentation(version: presentation.version, revision: presentation.revision,
                                                       blocks: blocks)
        }
        return message
    }
}
