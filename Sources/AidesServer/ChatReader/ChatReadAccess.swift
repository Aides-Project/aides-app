import AidesCore
import Foundation

/// Host-side only. An offer is not consent. A caller must obtain Approval from
/// the current, authenticated turn, independently of the ordinary lookup flag.
/// Neither type is decoded from model output.
enum ChatReadAccess {
    enum Failure: String, Error { case unavailable, changed, exhausted, invalid, tooLarge }

    struct Offer: Equatable, Sendable {
        let workspace, chat, device, task, attempt, origin: UUID
        let firstUser, lastReply: UUID
        let reviewModelID: UUID?
        let route: ChatModelRoute
        let questionDigest, historyDigest, basisDigest: String
    }

    struct Approval: Equatable, Sendable {
        let version: Int
        let id: UUID
        let offer: Offer
    }

    /// A single host snapshot. Revoking access must remove approval or change
    /// its opaque id, including when the same device later enables it again.
    struct Snapshot: Sendable {
        let state: ServerState
        let approval: Approval?
        var accounts = [UUID: ChatReadFrame.Account]()
    }

    struct Pair: Equatable, Sendable {
        let user, assistant: WorkspaceSource
        let gapBefore: Bool
        var sources: [WorkspaceSource] { [user, assistant] }
    }

    struct Window: Sendable {
        let approval: Approval
        let model: ModelProfile
        let request: ContextRequest
        let question: String
        let pairs: [Pair]
        let hasGaps: Bool
    }

    /// Absolute endpoints come only from the host's reviewed chat. Check
    /// scope before inspecting the interval, never infer it from query text.
    static func offer(task: UUID, firstUser: UUID, lastReply: UUID, in state: ServerState) throws -> Offer {
        try Target(task: task, firstUser: firstUser, lastReply: lastReply, in: state).offer
    }

    static func resolve(_ approved: Approval, in snapshot: Snapshot) throws -> Window {
        guard approved.version == 1, snapshot.approval == approved else { throw Failure.unavailable }
        let state = snapshot.state
        let expected = approved.offer
        let target = try Target(task: expected.task, firstUser: expected.firstUser,
                                lastReply: expected.lastReply, in: state)
        guard target.offer == expected else { throw Failure.changed }
        if let grant = target.request.selection?.chatBrowse {
            guard grant.id == approved.id, target.request.permitsContinuedPlanning,
                  grant.offer == state.agentToolOffer(for: target.request.deviceID)
            else { throw Failure.changed }
        }
        let index = CurrentChatPositions.applies(target.request)
            ? CurrentChatPositions(state, chat: target.chat.id, count: target.bounds.count) : nil
        return try CurrentChatPositions.$current.withValue(index) {
            try HistoryClassification.$current.withValue(HistoryClassification.current ?? HistoryClassification()) {
                try target.window(approved, in: state)
            }
        }
    }

    private struct Target {
        let offer: Offer
        let chat: Chat
        let bounds: Range<Int>
        let model: ModelProfile
        let request: ContextRequest
        let question: String

        init(task: UUID, firstUser: UUID, lastReply: UUID, in state: ServerState) throws {
            guard let pin = state.context.requests[task], let attempt = pin.attemptID,
                  pin.taskID == task, pin.basisVersion == pin.authorizationVersion, pin.needsNewApproval != true,
                  let basis = pin.basis, basis.approvedCloud, !basis.blocksDiscovery,
                  basis.scopedRecall == true, basis.sourceLimits?.chat != false,
                  basis.recall?.excludesHistory == false, basis.attachmentDigest == nil,
                  basis.workspaceRead?.frozen(for: MemoryWorkspaceAdapter())?["chat/\(pin.scope.chatID)"] != nil,
                  var selection = pin.selection, selection.lookup, selection.messageOnly != true,
                  selection.modelID == pin.modelID, selection.connectionID == pin.connectionID,
                  selection.credentialRevision == pin.credentialRevision,
                  pin.homeResearch == nil, pin.projectWork == nil, pin.sensitiveReply == nil,
                  pin.handoffDigest == nil, pin.queuedAfter == nil, !pin.permitsSubagents,
                  pin.steering.sequence == 0, !pin.steering.noLookup, pin.followUps?.isEmpty != false,
                  pin.deviceTurn?.action == nil, pin.deviceTurn?.target == nil, pin.deviceTurn?.clarify != true,
                  let run = state.runs.first(where: { $0.id == task }), run.status == .running,
                  let model = state.replyProfile(for: run), model.kind == .chatGPT,
                  let route = ChatModelRoute(model, in: state.app), route.method == .chatGPTSubscription,
                  let chat = state.app.chats.first(where: { $0.id == pin.scope.chatID && $0.archivedAt == nil }),
                  let original = chat.messages.last, original.id == pin.origin, run.matches(original)
            else { throw Failure.unavailable }
            if let grant = selection.chatBrowse {
                guard selection.permitsChatBrowse, pin.basisVersion == 13,
                      grant.chats.map(\.chat) == [chat.id], grant.chats[0].firstUser == firstUser,
                      grant.chats[0].lastReply == lastReply else { throw Failure.unavailable }
                selection.chatBrowse = nil
            }
            selection.lookup = false
            guard selection.compatibleWithMessageOnly, HistoryClassification.level(original.text) == .ordinary
            else { throw Failure.unavailable }
            try state.requirePairedDevice(pin.deviceID)
            _ = try Policy().scope(for: pin, in: state)
            try pin.validateRecall(of: original.text, state: state)
            guard let a = chat.messages.firstIndex(where: { $0.id == firstUser }),
                  let b = chat.messages.firstIndex(where: { $0.id == lastReply }),
                  a < b, b < chat.messages.count - 1, b - a < ChatBrowseGrant.maxTurns * 2,
                  chat.messages[a].role == .user, chat.messages[b].role == .assistant
            else { throw Failure.unavailable }
            bounds = a..<(b + 1)
            let slice = chat.messages[bounds]
            guard Set(slice.map(\.id)).count == slice.count else { throw Failure.changed }
            // Bind the exact reviewed span, not an offset into a mutable list.
            let ordered = slice.map { message -> [String] in
                let visibility = state.contextVisibility?[message.id] ?? -1
                let end = state.context.traces[message.id]?.completedAtRevision ?? -1
                return [message.id.uuidString, message.role.rawValue, LocalImport.digest(Data(message.text.utf8)),
                        String(visibility), String(end)]
            }
            offer = Offer(workspace: pin.scope.workspaceID, chat: chat.id, device: pin.deviceID,
                          task: task, attempt: attempt, origin: pin.origin, firstUser: firstUser,
                          lastReply: lastReply, reviewModelID: pin.reviewModelID, route: route,
                          questionDigest: LocalImport.digest(Data(original.text.utf8)),
                          historyDigest: try TaskBasis.fingerprint(ordered), basisDigest: try TaskBasis.fingerprint(basis))
            self.chat = chat
            self.model = model
            self.request = pin
            self.question = original.text
        }

        func window(_ approval: Approval, in state: ServerState) throws -> Window {
            let adapter = MemoryWorkspaceAdapter()
            guard let frozen = request.basis?.workspaceRead?.frozen(for: adapter) else { throw Failure.changed }
            let outside = Set(chat.messages.indices.compactMap { i in
                !bounds.contains(i) && chat.messages[i].role == .user ? chat.messages[i].id : nil
            })
            let legacy = state.excludedLegacyCopies(in: chat, omitting: outside)
            var runs = [UUID: Run]()
            for run in state.runs where run.chatID == chat.id {
                guard runs.updateValue(run, forKey: run.id) == nil else { throw Failure.changed }
            }
            var replayed = [UUID: Int]()
            var pairs = [Pair]()
            var gap = false
            var i = bounds.lowerBound
            while i < bounds.upperBound {
                try Task.checkCancellation()
                guard i + 1 < bounds.upperBound,
                      let run = runs[chat.messages[i + 1].id],
                      let interval = ReviewedInterval(chat: chat, messages: chat.messages[i...(i + 1)], route: offer.route),
                      adapter.permitsRecall(run, in: chat, at: i, state: state, request: request, frozen: frozen),
                      state.permitsEcho(run.id, replayed: replayed, legacy: legacy),
                      let signed = try? adapter.reviewedSources(interval, device: request.deviceID, state: state),
                      signed.count == 2, signed.map(\.id) == interval.ids,
                      signed.allSatisfy({ !$0.localOnly && $0.chat == chat.id && $0.kind == .message })
                else {
                    gap = true
                    i += 1
                    continue
                }
                pairs.append(Pair(user: signed[0], assistant: signed[1], gapBefore: gap))
                replayed[run.id] = i
                gap = false
                i += 2
            }
            try Task.checkCancellation()
            guard !pairs.isEmpty else { throw Failure.unavailable }
            return Window(approval: approval, model: model, request: request, question: question,
                          pairs: pairs, hasGaps: gap || pairs.contains(where: \.gapBefore))
        }
    }
}
