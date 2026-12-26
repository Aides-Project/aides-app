import AidesCore
import Foundation

struct ChatHistory {
    let recent: [Message]
    let earlier: [Message]
    let restrictedIDs: Set<UUID>

    init(_ state: ServerState, chat: Chat, before index: Int, work: Run, local: Bool) {
        let request = state.context.requests[work.id]
        let messages = chat.messages.prefix(index)
        let replies = state.runs.filter { $0.chatID == chat.id }
        var byUser: [UUID: Run] = [:]
        for task in replies {
            byUser[task.inputMessageID] = task
        }
        let knownOrigins = Set(state.runs.map(\.inputMessageID)).union(state.legacy.blockedIDs)
        let taskIDs = Set(state.runs.map(\.id))
        var restricted = Set<UUID>()
        var turns = [[Message]]()
        var legacy: [Message] = []
        for i in messages.indices where messages[i].role == .user {
            let user = messages[i]
            let next = i + 1 < index ? messages[i + 1] : nil
            // Exclude both sides of the exchange before ranking or truncation.
            guard (try? CloudBoundary.validate(user.text, local: local)) != nil else { continue }
            if let next, next.role == .assistant,
               (try? CloudBoundary.validate(next.text, local: local)) == nil { continue }
            if let task = byUser[user.id] {
                guard task.status == .completed, let next, next.role == .assistant, next.id == task.id else { continue }
                guard user.attachments?.isEmpty != false, task.matches(user) else { continue }
                if let request {
                    guard state.canReplay(task, for: request, local: local) else { continue }
                } else {
                    // Pre-context pending work cannot acquire restricted history.
                    guard state.context.traces[task.id]?.restricted != true,
                          local || (task.approvedCloud && task.modelID == work.modelID &&
                              task.cloudCredentialRevision == work.cloudCredentialRevision &&
                              state.context.requests[task.id]?.connectionID == nil) else { continue }
                }
                if state.context.traces[task.id]?.restricted == true {
                    restricted.insert(task.id)
                    restricted.insert(user.id)
                }
                turns.append([user, next])
            } else if local && !state.legacy.blockedChats.contains(chat.id) && !knownOrigins.contains(user.id) && user.attachments?.isEmpty != false {
                // Older imports have no work IDs. Never use these for cloud replay.
                if let next, next.role == .assistant, !taskIDs.contains(next.id) {
                    turns.append([user, next])
                } else { legacy.append(user) }
            }
        }
        var cost = 0
        var count = 0
        for pair in turns.reversed() {
            let size = pair.reduce(0) { $0 + $1.text.utf8.count }
            if !local && count >= 6 || local && count >= 4 && cost + size > 24_000 { break }
            if count >= 511 { break }
            count += 1
            cost += size
        }
        restrictedIDs = restricted
        recent = turns.suffix(count).flatMap { $0 }
        earlier = local ? legacy + turns.dropLast(count).flatMap { $0 } : []
    }

    func search(_ query: String) -> [Message] {
        earlier.reversed().compactMap { message -> (Message, Int)? in
            let date = message.createdAt.ISO8601Format().prefix(10)
            let score = ContextBuilder.score(query, in: message.text)
            if query == message.id.uuidString || query == date { return (message, 1000) }
            return score > 0 ? (message, score) : nil
        }.sorted { $0.1 > $1.1 }.prefix(8).map(\.0)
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

extension ServerState {
    /// Consult the *completed* turn's dependencies. A local standing default
    /// cannot make an exchange replayable in the cloud or after replacement.
    func canReplay(_ task: Run, for request: ContextRequest, local: Bool) -> Bool {
        guard task.chatID == request.scope.chatID, task.status == .completed else { return false }
        let prior = context.requests[task.id]
        let trace = context.traces[task.id]
        if let prior {
            guard prior.scope.workspaceID == request.scope.workspaceID,
                  prior.scope.path == request.scope.path, prior.origin == task.inputMessageID,
                  let end = trace?.completedAtRevision, end <= request.cutoff else { return false }
        } else if let end = trace?.completedAtRevision, end > request.cutoff {
            return false
        }
        if !local {
            guard let prior, prior.sensitiveReply == nil, let connection = request.connectionID,
                  task.approvedCloud, task.modelID == request.modelID,
                  task.cloudCredentialRevision == request.credentialRevision,
                  prior.connectionID == connection else { return false }
            if let basis = prior.basis {
                guard basis.approvedCloud, basis.target == request.basis?.target,
                      basis.method == request.basis?.method else { return false }
            }
        }
        guard let trace, trace.restricted else { return true }
        guard local, let prior, trace.localReplayRevision == prior.scope.revision else { return false }
        guard let previous = prior.basis, let current = request.basis else { return prior.scope == request.scope }
        return !trace.sources.isEmpty && trace.sources.allSatisfy { source in
            guard source.kind == .instruction, let note = context.notes[source.location.id],
                  note.type == .instruction, note.expires == nil, note.version == source.location.version,
                  request.scope.path.contains(note.scope) else { return false }
            return previous.allows(note) && current.allows(note)
        }
    }

    mutating func indexCompletedTurn(_ work: Run) {
        let (chatID, id) = (work.chatID, work.inputMessageID)
        guard (context.traces[work.id]?.restricted != true || context.traces[work.id]?.localReplayRevision != nil),
              context.summaries[work.id] == nil,
              runs.contains(where: { $0.id == work.id && $0.status == .completed }),
              let message = app.chats.first(where: { $0.id == chatID })?.messages.first(where: { $0.id == id }),
              work.matches(message), Self.safeNote(message.text), context.forgotten[id] == nil else { return }
        context.summaries[work.id] = TurnSummary(chatID: chatID, user: id, reply: work.id,
            excerpt: String(message.text.prefix(320)), revision: app.revision + 1)
    }
}
