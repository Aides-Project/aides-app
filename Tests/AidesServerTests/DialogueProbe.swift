#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Testing

/// Synthetic range permits only this attempt's paired, approved conversation.
/// Positions start at one *inside* the approved window. No workspace search.
enum ProbeFailure: String, Error {
    case input, approval, incomplete, changed, proposal, limit, timeout, payload, receipt, unavailable
}

struct ProbeStory: Decodable, Sendable {
    struct Grant: Codable, Sendable {
        let version: String
        let first, last: Int
        let lastPairs, fromDay, throughDay: Int?
    }
    let turns: [[String]]
    let ask: String
    let grant: Grant
    let days: [Int]?
    let window: Int?
    let scripts: [String]?
    let revoke: String?
    let lookup: Bool?

    // Days are synthetic selection metadata, never read from message content
    // or inferred by the model. Missing chronology cannot satisfy a time pin.
    func range() throws -> Range<Int> {
        guard grant.version == "synthetic-chat-v1", (1...1024).contains(turns.count),
              (1...turns.count).contains(grant.first), (grant.first...turns.count).contains(grant.last),
              !ask.isEmpty, turns.allSatisfy({ $0.count == 2 }) else { throw ProbeFailure.approval }
        var lo = grant.first - 1, hi = grant.last
        if let count = grant.lastPairs {
            guard (1...turns.count).contains(count) else { throw ProbeFailure.approval }
            lo = max(lo, turns.count - count)
        }
        if grant.fromDay != nil || grant.throughDay != nil {
            guard let days, days.count == turns.count, days == days.sorted() else { throw ProbeFailure.approval }
            let lower = grant.fromDay ?? Int.min, upper = grant.throughDay ?? Int.max
            guard lower <= upper else { throw ProbeFailure.approval }
            lo = max(lo,days.firstIndex(where: { $0 >= lower }) ?? turns.count)
            hi = min(hi,days.firstIndex(where: { $0 > upper }) ?? turns.count)
        }
        guard lo < hi else { throw ProbeFailure.approval }
        return lo..<hi
    }
}

struct ProbeDialogue: Sendable {
    struct Pair: Sendable {
        let messages: [ModelMessage]
        let sources: [WorkspaceSource]
    }
    let pairs: [Pair]
    let binding: String
    let grant: Range<Int>
    let task, attempt, device, chat: UUID

    init(story: ProbeStory, pin: ContextRequest, state: ServerState) throws {
        grant = try story.range()
        guard let attemptID = pin.attemptID, let selection = pin.selection, selection.lookup == true,
              pin.basisVersion == 1, pin.authorizationVersion == 1, pin.basis?.approvedCloud == true,
              pin.basis?.target.provider == .chatGPT, pin.basis?.blocksDiscovery == false,
              pin.basis?.scopedRecall == true, pin.basis?.sourceLimits?.chat != false, pin.basis?.recall?.excludesHistory == false,
              pin.steering.sequence == 0, !pin.steering.noLookup, pin.queuedAfter == nil,
              pin.homeResearch == nil, pin.projectWork == nil, pin.sensitiveReply == nil,
              pin.deviceTurn?.action == nil, pin.deviceTurn?.target == nil, pin.deviceTurn?.clarify != true,
              pin.handoffDigest == nil, pin.basis?.attachmentDigest == nil, !pin.permitsSubagents,
              let original = state.app.chats.first(where: { $0.id == pin.scope.chatID }),
              original.messages.count == story.turns.count * 2 + 1,
              let question = original.messages.last, question.id == pin.origin, question.role == .user,
              question.text.utf8.elementsEqual(story.ask.utf8), TurnOmission(story.ask) == nil,
              CloudBoundary.classify(story.ask) == .ordinary else { throw ProbeFailure.approval }
        var standalone = selection
        standalone.lookup = false
        guard standalone.compatibleWithMessageOnly, selection.messageOnly != true,
              selection.modelID == pin.modelID, selection.connectionID == pin.connectionID,
              selection.credentialRevision == pin.credentialRevision else { throw ProbeFailure.approval }
        try pin.validateRecall(of:story.ask,state:state)
        try state.requirePairedDevice(pin.deviceID)
        task = pin.taskID
        attempt = attemptID
        device = pin.deviceID
        chat = original.id
        let adapter = MemoryWorkspaceAdapter()
        var verified = [Pair]()
        // Apply the grant BEFORE looking at text or scoring any candidate.
        // A hole invalidates this trial instead of silently renumbering it.
        for ordinal in grant {
            let index = 2 * ordinal
            let user = original.messages[index], reply = original.messages[index+1]
            guard user.role == .user, reply.role == .assistant,
                  let run = state.runs.first(where: { $0.id == reply.id && $0.inputMessageID == user.id }),
                  user.text.utf8.elementsEqual(story.turns[ordinal][0].utf8),
                  reply.text.utf8.elementsEqual(story.turns[ordinal][1].utf8) else { throw ProbeFailure.changed }
            let signed = try adapter.dialogueProbePair(in:state,request:pin,chat:original,at:index,run:run)
            guard signed.map(\.id) == [user.id,reply.id] else { throw ProbeFailure.changed }
            verified.append(Pair(messages:[.init(role:.user,text:user.text,sourceMessageID:user.id),
                                           .init(role:.assistant,text:reply.text,sourceMessageID:reply.id)],
                                 sources:signed))
        }
        pairs = verified
        let sourceDigest = try TaskBasis.fingerprint(verified.flatMap(\.sources))
        binding = try TaskBasis.fingerprint([task.uuidString,attemptID.uuidString,device.uuidString,chat.uuidString,
            try TaskBasis.fingerprint(story.grant),try TaskBasis.fingerprint(story.days ?? []),
            try TaskBasis.fingerprint(pin.basis), LocalImport.digest(Data(story.ask.utf8)),sourceDigest])
    }

    func revalidate(_ story: ProbeStory, state:ServerState) throws {
        guard let pin = state.context.requests[task], pin.attemptID == attempt,
              try Self(story:story,pin:pin,state:state).binding == binding else { throw ProbeFailure.changed }
    }
}

struct ProbeAction: Decodable {
    let action: String
    let start, count, after, offset: Int?
    let terms: [String]?

    struct Result: Codable, Sendable {
        let action: String
        let positions: [Int]
        let moreMatches: Bool
        let nextOffset: Int?
    }

    static func interpret(_ text:String, in dialogue:ProbeDialogue) throws -> Result? {
        let raw = text.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !raw.isEmpty else { throw ProbeFailure.proposal }
        // Plain text ends the turn, with no separate intent call.
        guard raw.hasPrefix("{") else { return nil }
        let keys = Set(try SubagentProtocol.object(raw,unsignedIntegersOnly:true).keys)
        let command = try JSONDecoder().decode(Self.self,from:Data(raw.utf8))
        let n = dialogue.pairs.count
        switch command.action {
        case "read":
            guard keys == ["action","start","count"], let start = command.start,
                  let count = command.count, (1...4).contains(count), (1...n).contains(start),
                  count <= n-start+1 else { throw ProbeFailure.proposal }
            return Result(action:"read",positions:Array(start..<(start+count)),moreMatches:false,nextOffset:nil)
        case "search":
            guard keys.isSubset(of:["action","terms","after","offset"]),
                  let terms = command.terms, (1...4).contains(terms.count),
                  terms.allSatisfy({ !$0.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty &&
                                      $0.utf8.count <= 96 && !$0.contains("\u{0}") }),
                  (0...3).contains(command.after ?? 0), (0...n).contains(command.offset ?? 0) else {
                throw ProbeFailure.proposal
            }
            // Page across literal matches in stable chronological order.
            // A bounded successor may carry a correction with no keyword.
            let hits = dialogue.pairs.enumerated().compactMap { i,pair -> Int? in
                terms.contains { term in pair.messages.contains {
                    $0.text.range(of:term,options:[.literal,.caseInsensitive]) != nil
                }} ? i+1 : nil
            }
            let offset = command.offset ?? 0
            var found = Set<Int>(), consumed = 0
            for hit in hits.dropFirst(offset) {
                let span = Set(hit...min(n,hit+(command.after ?? 0)))
                guard found.union(span).count <= 4 else { break }
                consumed += 1
                found.formUnion(span)
            }
            return Result(action:"search",positions:found.sorted(),moreMatches:offset+consumed < hits.count,
                          nextOffset:offset+consumed < hits.count ? offset+consumed : nil)
        default: throw ProbeFailure.proposal
        }
    }
}
#endif
