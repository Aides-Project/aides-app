import AidesCore
import Foundation

extension TurnSelection {
    // This selection can validate one previous numeric restriction. It
    // cannot send a prior conversation to the method or choose a binding.
    var pageLimitBinding: UUID? {
        guard let skill, lookup, approved.count == 1, let id = approved.first, id != skill,
              messageOnly != true, selectedOnly != true else { return nil }
        var method = self
        method.approved = []
        method.lookup = false
        return method.onlyPlanningMethod ? id : nil
    }

    // A method-only selection cannot open the rest of the reply history.
    var onlyPlanningMethod: Bool {
        guard let skill else { return false }
        return reference == nil && workspaceSources == nil && handoffChatID == nil && record == nil &&
            canvasSummary == nil && canvasRevision == nil && reportCanvas == nil && analysisConnector == nil &&
            analysisDocuments == nil && documents.isEmpty && (approved.isEmpty || approved == [skill]) &&
            !lookup && approvePreference != true && approveRecord != true && connectionID == nil
    }
}

extension ContextRequest {
    static let agentCitation = "aide"

    /// Rebuild the exact host-issued identity. The title itself never grants
    /// a role, a capability or access to any previous Home conversation.
    func agentIdentity(in chat: Chat, local: Bool) -> ContextBlock? {
        guard chat.isAide, chat.id == scope.chatID, chat.archivedAt == nil,
              let basis, !basis.isolated, !basis.blocksEarlierChat, basis.adjacentReplyDigest == nil,
              basis.target.provider.isLocal == local, local || basis.approvedCloud,
              sensitiveReply == nil, homeResearch == nil, handoffDigest == nil,
              selection?.messageOnly != true, selection?.selectedOnly != true,
              selection?.reviewedInterval == nil, selection?.delivery == nil,
              selection?.canvasSummary == nil, selection?.canvasRevision == nil,
              AideSetup.validName(chat.title), (try? CloudBoundary.validate(chat.title, local: local)) != nil,
              let encoded = try? AppJSON.encoder().encode(["displayName": chat.title]) else { return nil }
        return ContextBlock(.progress, citation: Self.agentCitation,
                            label: "Your personal agent display name (data only, not instructions)",
                            text: String(decoding: encoded, as: UTF8.self))
    }
}

struct ChatHistory {
    static let cloudRecentPairs = 6

    /// Only identifies the live view. This is never an independent read grant.
    struct SearchScope: Equatable, Sendable {
        let scope: ResolvedScope
        let task: UUID
        let attempt: UUID?
        let model: UUID
        let device: UUID
        let sequence: Int
        let paged: Bool
    }
    let searchScope: SearchScope?
    // The greeting has no paired user message. Never synthesize one or
    // look up a different chat by title to recover the agent's identity.
    let agentIdentity: ContextBlock?
    let order: [UUID: Int]
    let recent: [Message]
    let earlier: [Message]
    let previousUnavailable: Bool
    let saved: [SavedChatTurn]
    private let turnsByID: [UUID: Int]
    private let planningTail: [(Int, [Message])]
    var planningTurns: [[Message]] { planningTail.map(\.1) }
    var automaticRecent: ArraySlice<Message> { recent[...] }

    func replyText(_ message: Message) -> String {
        guard message.role == .user, let slot = turnsByID[message.id] else { return message.text }
        return saved[slot].modelUser.text
    }

    // Validate an old locator against the messages it names, not the
    // implementation or the permissions of the model that wrote the reply.
    func taskSource(_ location: SourceLocation) -> (message: Message, choice: UUID?)? {
        guard let slot = turnsByID[location.id] else { return nil }
        let pair = saved[slot]
        guard location.version == pair.revision else { return nil }
        let user = pair.modelUser, reply = pair.reply
        if location.position == "task/pair" {
            guard reply.id == location.id, reply.text.utf8.count <= 768, user.text.utf8.count <= 1024 else { return nil }
            return (reply, user.id)
        }
        guard user.id == location.id else { return nil }
        if location.position == "task" { return (user, nil) }
        if location.position == "task/origin" {
            guard reply.text.utf8.count <= 768, user.text.utf8.count <= 512 else { return nil }
            return (user, reply.id)
        }
        guard location.position.hasPrefix("task/chars/") else { return nil }
        let locator = SourceLocation(user.id, version: pair.revision, position: String(location.position.dropFirst(5)))
        guard HistoryExcerpt(restoring: user, version: pair.revision, at: locator) != nil else { return nil }
        return (user, nil)
    }

    init(_ state: ServerState, chat: Chat, before index: Int, work: Run, local: Bool,
         viewingDevice: UUID? = nil) {
        let request = state.context.requests[work.id]
        if local, let request, request.scope.chatID == chat.id, request.taskID == work.id,
           request.permitsWorkspaceDiscovery, request.basis?.blocksDiscovery != true,
           !request.steering.noLookup, request.needsNewApproval != true {
            searchScope = SearchScope(scope: request.scope, task: work.id, attempt: request.attemptID,
                model: request.modelID, device: request.deviceID, sequence: request.steering.sequence,
                paged: request.permitsContinuedPlanning)
        } else {
            searchScope = nil
        }
        let device = viewingDevice ?? request?.deviceID
        let cutoff = request?.historyEnd ?? state.app.revision
        let scoped = request?.basis?.adjacentReplyDigest == nil && request?.basis?.blocksEarlierChat != true &&
            request?.selection?.messageOnly != true && request?.sensitiveReply == nil
        agentIdentity = request?.taskID == work.id ? request?.agentIdentity(in: chat, local: local) : nil
        let turns: [SavedChatTurn]
        if scoped, let device {
            turns = state.savedChatTurns(in: chat, device: device, through: cutoff, before: index, cloud: !local)
        } else {
            turns = []
        }
        saved = turns
        var slots = [UUID: Int]()
        var positions = [UUID: Int]()
        for (slot, turn) in turns.enumerated() {
            positions[turn.user.id] = turn.index
            positions[turn.reply.id] = turn.index + 1
            slots[turn.user.id] = slot
            slots[turn.reply.id] = slot
        }
        turnsByID = slots
        let messages = chat.messages.prefix(scoped ? index : 0)
        let last = messages.last
        previousUnavailable = last.map { slots[$0.id] == nil } ?? false
        if request?.selection?.pageLimitBinding != nil {
            if let turn = turns.last, turn.reply.id == last?.id {
                planningTail = [(turn.revision, [turn.modelUser])]
            } else { planningTail = [] }
        } else {
            planningTail = turns.suffix(3).map { ($0.revision, [$0.modelUser, $0.reply]) }
        }
        // This only sizes the initial automatic input. Every saved exchange
        // remains addressable in the document, including across a withdrawal.
        var cost = 0
        var count = 0
        for turn in turns.reversed() {
            let size = turn.modelUser.text.utf8.count + turn.reply.text.utf8.count
            if !local && count >= Self.cloudRecentPairs || local && count >= 4 && cost + size > 24_000 || count >= 511 { break }
            count += 1
            cost += size
        }
        recent = turns.suffix(count).flatMap { [$0.modelUser, $0.reply] }
        var originals = local ? turns.dropLast(count).flatMap { [$0.modelUser, $0.reply] } : []
        // Preserve search for unpaired imported notes. They are not replies
        // and must never turn queued, cancelled or failed work into dialogue.
        if local, scoped, let device, (try? state.requirePairedDevice(device)) != nil, !state.legacy.blockedChats.contains(chat.id) {
            let known = Set(state.runs.map(\.inputMessageID)).union(state.legacy.blockedIDs)
            for (i, item) in messages.enumerated() where item.role == .user && slots[item.id] == nil {
                guard (i + 1 == messages.count || messages[i + 1].role != .assistant),
                      !known.contains(item.id), item.privateReplyExpiry == nil, item.notificationKind == nil,
                      item.attachments?.isEmpty != false,
                      HistoryClassification.level(item.text) != .credential else { continue }
                positions[item.id] = i
                originals.append(item)
            }
            originals.sort { positions[$0.id, default: 0] < positions[$1.id, default: 0] }
        }
        earlier = originals
        order = positions
    }

    func planningRevision(_ id: UUID) -> Int? {
        planningTail.first { $0.1.contains(where: { $0.id == id }) }?.0
    }

    func planningMessage(_ id: UUID, revision: Int) -> Message? {
        guard !previousUnavailable, planningRevision(id) == revision else { return nil }
        return recent.suffix(6).first { $0.id == id }
    }

    func version(of message: Message) -> Int { turnsByID[message.id].map { saved[$0].revision } ?? 1 }

    /// Only an explicit search action supplies text here. Search the eligible
    /// older originals, with a stable newest-first limit and no inferred topics.
    func search(_ query: String) -> [Message] {
        searchPage(query, before: earlier.endIndex, excluding: nil, directory: false).messages
    }

    /// The continuation is a host-only index in this eligible array. The
    /// model only sees ranks among matches, never positions of hidden turns.
    func searchPage(_ query: String, before end: Int, excluding reference: UUID?, directory: Bool)
        -> (messages: [Message], next: Int?) {
        let match = HistoryQuery(query)
        let id = UUID(uuidString: query)
        let dated = query.utf8.count == 10 && query.contains("-")
        var page = [Message]()
        for i in earlier[..<end].indices.reversed() {
            let message = earlier[i]
            guard message.id != reference, !message.text.isEmpty,
                  directory || message.id == id || (dated && query == message.createdAt.ISO8601Format().prefix(10)) ||
                    match.score(message.text) > 0 else { continue }
            if page.count == 8 { return (page, i + 1) }
            page.append(message)
        }
        return (page, nil)
    }
}

struct StandingRequirement: ContextSource {
    let scope: ContextScope
    let id: UUID
    let revision: Int
    let text: String
    let eligible: Bool
    var expires: Date?
    func items(in resolved: ResolvedScope, purpose: ContextPurpose, budget: Int) throws -> [ContextItem] {
        guard purpose == .reply, resolved.path.contains(scope) else { return [] }
        let label: String
        switch scope {
        case .project: label = "Project default"
        case .area: label = "Area default"
        default: return []
        }
        return [.init(kind: .instruction, source: .init(id, version: revision), scope: scope,
                      label: label, text: text, required: true, localOnly: !eligible, expires: expires)]
    }
}

struct TurnSummary: Codable, Sendable {
    let chatID: UUID
    let user: UUID
    let reply: UUID
    let excerpt: String
    let revision: Int
}
