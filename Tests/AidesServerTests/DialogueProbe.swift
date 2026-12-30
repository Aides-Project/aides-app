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
        // Separate affirmative trial scope. Never inferred from regular
        // lookup, a prior trial, or an unrecognized version.
        var capacity: Bool { version == "synthetic-chat-v2" || localFirst || positioned }
        var positioned: Bool { version == "synthetic-chat-v4" || version == "synthetic-chat-v4-local" || paged }
        var paged: Bool { version == "synthetic-chat-v5" || version == "synthetic-chat-v5-local" || directory }
        var directory: Bool { version == "synthetic-chat-v6" || version == "synthetic-chat-v6-local" }
        var localFirst: Bool { version == "synthetic-chat-v3" || version == "synthetic-chat-v4-local" || version == "synthetic-chat-v5-local" || version == "synthetic-chat-v6-local" }
    }
    let turns: [[String]]
    let ask: String
    let grant: Grant
    let days: [Int]?
    let window: Int?
    let scripts: [String]?
    let revoke: String?
    let lookup: Bool?
    enum Guide: String, Decodable, Sendable { case original, checkGaps }
    var guide: Guide?
    var senderReview: ProbeSenderGrant?
    // Excluded from coding keys. Never trust a pre-filled decision.
    var checkedScope: ProbeScopeDecision? = nil
    enum CodingKeys: String, CodingKey {
        case turns,ask,grant,days,window,scripts,revoke,lookup,guide,senderReview
    }

    // Days are synthetic selection metadata, never read from message content
    // or inferred by the model. Missing chronology cannot satisfy a time pin.
    func range() throws -> Range<Int> {
        guard grant.version == "synthetic-chat-v1" || grant.capacity, (1...1024).contains(turns.count),
              (1...turns.count).contains(grant.first), (grant.first...turns.count).contains(grant.last),
              !ask.isEmpty, turns.allSatisfy({ $0.count == 2 }) else { throw ProbeFailure.approval }
        var lo = grant.first - 1, hi = grant.last
        guard guide == nil || grant.positioned || grant.version == "synthetic-chat-v2",
              grant.localFirst == (senderReview != nil), grant.localFirst == (checkedScope != nil)
        else { throw ProbeFailure.approval }
        if let checkedScope {
            switch checkedScope.scope {
            case .none, .review: throw ProbeFailure.approval
            case .ordinary: break
            case .last:
                guard let count = checkedScope.count else { throw ProbeFailure.proposal }
                lo = max(lo,turns.count-count)
            }
        }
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
    let capacity, positioned, checkGaps, paged, directory: Bool
    let pairs: [Pair]
    let binding: String
    let grant: Range<Int>
    let task, attempt, device, chat: UUID

    init(story: ProbeStory, pin: ContextRequest, state: ServerState) throws {
        grant = try story.range()
        capacity = story.grant.capacity
        positioned = story.grant.positioned
        paged = story.grant.paged
        directory = story.grant.directory
        checkGaps = story.guide.map { $0 == .checkGaps } ?? positioned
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
            String(checkGaps), try TaskBasis.fingerprint(story.checkedScope),try TaskBasis.fingerprint(pin.basis), LocalImport.digest(Data(story.ask.utf8)),sourceDigest])
    }

    func revalidate(_ story: ProbeStory, state:ServerState) throws {
        guard let pin = state.context.requests[task], pin.attemptID == attempt,
              try Self(story:story,pin:pin,state:state).binding == binding else { throw ProbeFailure.changed }
    }
}

struct ProbeAction: Decodable {
    let action: String
    let start, end, count, after, offset, startAt, followingPairs: Int?
    let terms: [String]?
    let maxHits, precedingPairs, maxItems: Int?
    let positions: [Int]?

    struct Result: Codable, Sendable {
        let action: String
        let positions: [Int]
        let moreMatches: Bool
        let nextOffset: Int?
        var requiredUnits: Int? = nil
        var nextStartAt: Int? = nil
        var hitPositions: [Int]? = nil
        var fullPageUnits: Int? = nil
        var directory: ProbeDirectory? = nil

        var needsCorrection: Bool { action == "invalidSearch" || action == "mixedResponse" }

        // Only host-checked actions and numbers can enter instructions.
        // No historical text, proposed commands or free-form search terms.
        var description: String {
            if let directory {
                var note = directory.note
                if let nextStartAt { note += " More, use startAt=\(nextStartAt)." }
                return note
            }
            if action == "browseClosed" { return "No preview issued. No remaining step to open it." }
            if action == "mixedResponse" {
                return "Nothing run. Your response combined a command with another command or an answer. Send exactly ONE JSON command alone, or only a plain text answer. No further correction attempts."
            }
            if action == "invalidSearch" {
                return "Search NOT run. Invalid arguments. Use terms, optional startAt (inclusive position), optional followingPairs (0 to 3 extra pairs per hit). Do not use after or offset. Send a corrected request or answer. No further correction attempts."
            }
            if let hits = hitPositions {
                if let requiredUnits {
                    return "Search page too large. First window needs \(requiredUnits) units. Nothing added. Retry from startAt=\(nextStartAt ?? 1) with smaller context, change terms, or choose a different range."
                }
                guard !hits.isEmpty else { return "Search found no additional matching windows in the searched scope." }
                var note = "Search hits \(ProbeAction.spans(hits)), pairs \(ProbeAction.spans(positions))."
                if let fullPageUnits { note += " Limited by space (requested page needs \(fullPageUnits) units)." }
                if let nextStartAt { note += " More available, continue with startAt=\(nextStartAt)." }
                return note
            }
            if let requiredUnits {
                return "\(action) needs \(requiredUnits) input units. Too large. No new positions. Choose a smaller slice or answer."
            }
            var note = "\(action) -> \(ProbeAction.spans(positions))"
            if let nextOffset { note += " more matches, nextOffset=\(nextOffset)" }
            if let nextStartAt { note += " more matches, use startAt=\(nextStartAt)" }
            return note
        }
    }

    static func spans(_ positions: [Int]) -> String {
        var spans = [String](), i = 0
        while i < positions.count {
            let first = positions[i]
            while i+1 < positions.count && positions[i+1] == positions[i]+1 { i += 1 }
            let last = positions[i]
            spans.append(first == last ? "\(first)" : "\(first)-\(last)")
            i += 1
        }
        return "[" + spans.joined(separator:",") + "]"
    }

    // Shape and position checks have no access to the underlying conversation.
    private enum Checked {
        case receipt(Result)
        case search([String], start: Int, following: Int, offset: Int)
        case page(ProbeKeywordPage)
        case browse(Int,Int)
        case open([Int])
        case around([Int], before: Int, after: Int)

        var validCommand: Bool {
            if case .receipt(let result) = self { return !result.needsCorrection }
            return true
        }
    }

    private static func check(_ raw: String, count n: Int, capacity: Bool, positioned: Bool, paged: Bool, directory: Bool) throws -> Checked {
        let keys = Set(try SubagentProtocol.object(raw,unsignedIntegersOnly:true).keys)
        let command = try JSONDecoder().decode(Self.self,from:Data(raw.utf8))
        switch command.action {
        case "all" where capacity:
            guard keys == ["action"] else { throw ProbeFailure.proposal }
            return .receipt(Result(action:"all",positions:Array(1...n),moreMatches:false,nextOffset:nil))
        case "range" where capacity:
            guard keys == ["action","start","end"], let start = command.start, let end = command.end,
                  (1...n).contains(start), (start...n).contains(end) else { throw ProbeFailure.proposal }
            return .receipt(Result(action:"range",positions:Array(start...end),moreMatches:false,nextOffset:nil))
        case "read":
            guard keys == ["action","start","count"], let start = command.start,
                  let count = command.count, (1...4).contains(count), (1...n).contains(start),
                  count <= n-start+1 else { throw ProbeFailure.proposal }
            return .receipt(Result(action:"read",positions:Array(start..<(start+count)),moreMatches:false,nextOffset:nil))
        case "browse" where directory:
            guard keys.isSubset(of:["action","startAt","maxItems"]),
                  keys.contains("startAt") == (command.startAt != nil),
                  keys.contains("maxItems") == (command.maxItems != nil),
                  (1...n).contains(command.startAt ?? 1),
                  (1...1024).contains(command.maxItems ?? 1024)
            else { throw ProbeFailure.proposal }
            return .browse(command.startAt ?? 1, command.maxItems ?? 1024)
        case "open" where directory:
            guard keys == ["action","positions"], let indices = command.positions,
                  (1...8).contains(indices.count), Set(indices).count == indices.count,
                  indices.allSatisfy({ (1...n).contains($0) }) else { throw ProbeFailure.proposal }
            return .open(indices.sorted())
        case "around" where paged:
            guard keys == ["action","positions","precedingPairs","followingPairs"],
                  let centers = command.positions, !centers.isEmpty, centers.count <= n,
                  Set(centers).count == centers.count, centers.allSatisfy({ (1...n).contains($0) }),
                  let before = command.precedingPairs, let after = command.followingPairs,
                  (0...3).contains(before), (0...3).contains(after), before+after > 0
            else { throw ProbeFailure.proposal }
            return .around(centers,before:before,after:after)
        case "search":
            let termLimit = paged ? 12 : 4
            guard let terms = command.terms, (1...termLimit).contains(terms.count),
                  terms.allSatisfy({ !$0.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty &&
                                      $0.utf8.count <= 96 && !$0.contains("\u{0}") })
            else { throw ProbeFailure.proposal }
            let start: Int, following: Int
            if positioned {
                // Never reinterpret an ambiguous number as a position. Unknown
                // keys, non-integers, cross-scope arguments and invalid positions
                // stop before any scan. Retry only recognized paging mistakes.
                var allowed: Set<String> = ["action","terms","startAt","followingPairs","after","offset"]
                if paged { allowed.formUnion(["maxHits","precedingPairs"]) }
                guard keys.isSubset(of:allowed),
                      keys.contains("maxHits") == (command.maxHits != nil),
                      keys.contains("precedingPairs") == (command.precedingPairs != nil),
                      keys.contains("startAt") == (command.startAt != nil),
                      keys.contains("followingPairs") == (command.followingPairs != nil),
                      keys.contains("after") == (command.after != nil),
                      keys.contains("offset") == (command.offset != nil),
                      (1...n).contains(command.startAt ?? 1),
                      (0...n).contains(command.offset ?? 0)
                else { throw ProbeFailure.proposal }
                guard command.after == nil, command.offset == nil,
                      (1...1024).contains(command.maxHits ?? 4),
                      (0...3).contains(command.precedingPairs ?? 0),
                      (0...3).contains(command.followingPairs ?? 0) else {
                    return .receipt(Result(action:"invalidSearch",positions:[],moreMatches:false,nextOffset:nil))
                }
                start = command.startAt ?? 1
                following = command.followingPairs ?? 0
                if paged {
                    return .page(ProbeKeywordPage(terms:terms,start:start,maxHits:command.maxHits ?? 4,
                                                  preceding:command.precedingPairs ?? 0,following:following))
                }
            } else {
                guard keys.isSubset(of:["action","terms","after","offset"]),
                      (0...3).contains(command.after ?? 0), (0...n).contains(command.offset ?? 0)
                else { throw ProbeFailure.proposal }
                start = 1
                following = command.after ?? 0
            }
            return .search(terms,start:start,following:following,offset:command.offset ?? 0)
        default: throw ProbeFailure.proposal
        }
    }

    // Recognize a *format* problem only after each apparent command passes
    // the strict validator. No prefix is dispatched, scored or returned.
    private static func isMixed(_ raw: String, count: Int, paged: Bool, directory: Bool) -> Bool {
        guard raw.utf8.count <= 4096 else { return false }
        var quoted = false, escaped = false
        for index in raw.indices {
            let c = raw[index]
            if escaped { escaped = false; continue }
            if quoted && c == "\\" { escaped = true; continue }
            if c == "\"" { quoted.toggle(); continue }
            guard !quoted && c == "}" else { continue }
            let rest = raw[raw.index(after:index)...].trimmingCharacters(in:.whitespacesAndNewlines)
            guard !rest.isEmpty,
                  let first = try? check(String(raw[...index]),count:count,capacity:true,positioned:true,paged:paged,directory:directory),
                  first.validCommand else { return false }
            if rest.hasPrefix("{") {
                return (try? check(rest,count:count,capacity:true,positioned:true,paged:paged,directory:directory).validCommand) == true
            }
            return rest.first?.isLetter == true && !rest.contains(where:{ "{}[]".contains($0) })
        }
        return false
    }

    static func interpret(_ text:String, in dialogue:ProbeDialogue, visible:Set<Int>, prior:[Result],
                          excess:(Result) throws -> Int?) throws -> Result? {
        let raw = text.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !raw.isEmpty else { throw ProbeFailure.proposal }
        // Plain text ends the turn, with no separate intent call.
        guard raw.hasPrefix("{") else { return nil }
        let n = dialogue.pairs.count
        let checked: Checked
        do {
            checked = try check(raw,count:n,capacity:dialogue.capacity,positioned:dialogue.positioned,paged:dialogue.paged,directory:dialogue.directory)
        } catch {
            guard dialogue.positioned, isMixed(raw,count:n,paged:dialogue.paged,directory:dialogue.directory) else { throw error }
            return Result(action:"mixedResponse",positions:[],moreMatches:false,nextOffset:nil)
        }
        switch checked {
        case .receipt(let result): return result
        case .browse(let start,let count):
            guard prior.count+1 < LookupLimits.callsPerRun else {
                return Result(action:"browseClosed",positions:[],moreMatches:false,nextOffset:nil)
            }
            let shown = Set(prior.flatMap { $0.directory?.positions ?? [] })
            return try ProbeDirectory.page(in:dialogue.pairs,skipping:visible.union(shown),
                                           start:start,count:count,excess:excess)
        case .open(let requested):
            // Only receipts already delivered to this attempt count. A label
            // in an untrusted body or a position inside the grant is not proof.
            let shown = Set(prior.flatMap { $0.directory?.positions ?? [] })
            guard requested.allSatisfy(shown.contains) else { throw ProbeFailure.proposal }
            return Result(action:"open",positions:requested,moreMatches:false,nextOffset:nil)
        case .page(let page):
            return try page.run(pairs:dialogue.pairs,visible:visible,excess:excess)
        case .around(let centers,let before,let after):
            guard centers.allSatisfy(visible.contains) else { throw ProbeFailure.proposal }
            let spans = centers.flatMap { ProbeKeywordPage.span($0,before,after,n) }
            return Result(action:"around",positions:Set(spans).sorted(),moreMatches:false,nextOffset:nil)
        case .search(let terms,let start,let following,let offset):
            // Page across literal matches in stable chronological order.
            // A bounded successor may carry a correction with no keyword.
            let hits = dialogue.pairs.enumerated().dropFirst(start-1).compactMap { i,pair -> Int? in
                terms.contains { term in pair.messages.contains {
                    $0.text.range(of:term,options:[.literal,.caseInsensitive]) != nil
                }} ? i+1 : nil
            }
            var found = Set<Int>(), consumed = 0
            for hit in hits.dropFirst(offset) {
                let span = Set(hit...min(n,hit+following))
                guard found.union(span).count <= 4 else { break }
                consumed += 1
                found.formUnion(span)
            }
            let more = offset+consumed < hits.count
            if dialogue.positioned {
                // Continue just after the last consumed hit, not its successors.
                // Do not disclose the position of an unread match in advance.
                let next = more && consumed > 0 ? hits[consumed-1]+1 : nil
                return Result(action:"search",positions:found.sorted(),moreMatches:more,
                              nextOffset:nil,nextStartAt:next)
            }
            return Result(action:"search",positions:found.sorted(),moreMatches:more,
                          nextOffset:more ? offset+consumed : nil)
        }
    }
}
#endif
