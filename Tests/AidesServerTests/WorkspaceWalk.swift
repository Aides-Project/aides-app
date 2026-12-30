#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation

/// Closed, injected workspace. The second approval is a simulation: a
/// production lookup pin alone cannot authorize listing or further pages.
struct WalkStory: Codable, Sendable {
    struct Source: Codable, Sendable {
        let key: String
        var area: String?
        var project: String?
        let title: String
        let turns: [[String]]
        var restriction: String?
    }
    struct Grant: Codable, Sendable {
        let version: String
        let reviewedQuestion: String
        let chats: [String]
    }
    let ask: String
    let chats: [Source]
    var grant: Grant
    var lookup: Bool?
    var window: Int?
    var scripts: [String]?
    var reopen: Bool?
    var change: String?
    var afterStep: Int?

    var native: Bool { grant.version == "synthetic-workspace-responses-v1" }

    func check() throws {
        let keys = Set(chats.map(\.key))
        guard native || grant.version == "synthetic-workspace-v1",
              grant.reviewedQuestion.utf8.elementsEqual(ask.utf8), (1...4096).contains(ask.utf8.count),
              (1...100).contains(chats.count), keys.count == chats.count,
              !grant.chats.isEmpty, Set(grant.chats).isSubset(of:keys), Set(grant.chats).count == grant.chats.count,
              chats.reduce(0,{ $0 + $1.turns.count }) <= 1024,
              [8192,16384,32768,65536,131072].contains(window ?? 32768),
              scripts.map({ (1...LookupLimits.callsPerRun+1).contains($0.count) }) ?? true,
              changesValid else { throw ProbeFailure.input }
        for chat in chats {
            guard !chat.turns.isEmpty, chat.project == nil || chat.area != nil, [nil,"local","disabled","archived","forgotten","restricted"].contains(chat.restriction),
                  [chat.key,chat.area,chat.project,chat.title].compactMap({$0}).allSatisfy({
                      (1...120).contains($0.utf8.count) && !$0.contains(where:\.isNewline)
                  }),
                  chat.turns.allSatisfy({ $0.count == 2 && $0.allSatisfy { (1...20000).contains($0.utf8.count) } })
            else { throw ProbeFailure.input }
        }
    }

    private var changesValid: Bool {
        guard let change else { return afterStep == nil }
        return ["revoke","disable","forget","edit","withdraw","restart"].contains(change)
            && (0...LookupLimits.callsPerRun).contains(afterStep ?? 0)
    }
}

struct WalkSnapshot: Sendable {
    struct Entry: Sendable, Encodable {
        let group, handle: String
        let area, project: String?
        let title: String
        let sources: [WorkspaceSource]
    }
    let task: UUID
    let binding: String
    let entries: [Entry]

    init(_ story: WalkStory, ids: [String:UUID], pin: ContextRequest, state: ServerState,
         gateway: OperationGateway) throws {
        guard let attempt = pin.attemptID, pin.basisVersion == 1, pin.authorizationVersion == 1,
              let chosen = pin.selection, chosen.lookup == true, chosen.messageOnly != true,
              pin.basis?.approvedCloud == true, pin.basis?.target.provider == (story.native ? .openAI : .chatGPT),
              pin.basis?.lookupScope == .standard, pin.basis?.scopedRecall == true,
              pin.basis?.sourceLimits?.chat != false, pin.basis?.recall?.excludesHistory == false,
              pin.steering.sequence == 0, !pin.steering.noLookup, pin.queuedAfter == nil, !pin.permitsSubagents,
              pin.deviceTurn?.action == nil, pin.deviceTurn?.target == nil, pin.deviceTurn?.clarify != true,
              pin.homeResearch == nil, pin.projectWork == nil, pin.handoffDigest == nil, pin.sensitiveReply == nil,
              pin.basis?.attachmentDigest == nil, pin.needsNewApproval != true,
              chosen.modelID == pin.modelID, chosen.connectionID == pin.connectionID,
              chosen.credentialRevision == pin.credentialRevision, TurnOmission(story.ask) == nil,
              !RecallDirections(story.ask).requiresRange, !RecallDirections(story.ask).exclusiveRecall,
              CloudBoundary.classify(story.ask) == .ordinary, !CloudDeliveryRestriction.applies(to:story.ask),
              let current = state.app.chats.first(where: { $0.id == pin.scope.chatID }),
              current.messages.count == 1, let origin = current.messages.first, origin.id == pin.origin,
              origin.role == .user, origin.text.utf8.elementsEqual(story.ask.utf8)
        else { throw ProbeFailure.approval }
        var extra = chosen
        extra.lookup = false
        guard extra.compatibleWithMessageOnly else { throw ProbeFailure.approval }
        try pin.validateRecall(of:story.ask,state:state)
        try state.requirePairedDevice(pin.deviceID)
        let access = try gateway.probeMessageAccess(pin,state:state)
        let adapter = MemoryWorkspaceAdapter()
        var groups = [UUID?:String]()
        var accepted = [Entry]()
        // Denied chats never consume a handle or enter the directory digest.
        for key in story.grant.chats {
            try Task.checkCancellation()
            guard let id = ids[key],
                  let addresses = try? adapter.probeMessageAddresses(id,access:access),
                  let first = addresses.first, let chat = state.app.chats.first(where:{ $0.id == id }),
                  let spec = story.chats.first(where:{ $0.key == key }) else { continue }
            let area = first.area.flatMap { a in state.app.areas.first(where: { $0.id == a })?.name }
            let project = first.project.flatMap { p in state.app.projects.first(where: { $0.id == p })?.name }
            let title = adapter.researchTitle(chat,in:state)
            // Only the approved, verified labels. No workspace state export.
            guard area == spec.area, project == spec.project, title == spec.title,
                  [area,project,title].compactMap({ $0 }).allSatisfy({ CloudBoundary.classify($0) == .ordinary })
            else { continue }
            if groups[first.area] == nil { groups[first.area] = "A\(groups.count+1)" }
            guard let group = groups[first.area] else { throw ProbeFailure.changed }
            accepted.append(Entry(group:group,handle:"C\(accepted.count+1)",area:area,project:project,
                                  title:title,sources:addresses))
        }
        entries = accepted
        task = pin.taskID
        binding = try TaskBasis.fingerprint([try TaskBasis.fingerprint(story.grant),
            try TaskBasis.fingerprint(accepted),try TaskBasis.fingerprint(pin.basis),
            pin.deviceID.uuidString,pin.taskID.uuidString,attempt.uuidString])
    }

    func check(_ story:WalkStory, ids:[String:UUID], state:ServerState, gateway:OperationGateway) throws {
        guard let pin = state.context.requests[task],
              try Self(story,ids:ids,pin:pin,state:state,gateway:gateway).binding == binding
        else { throw ProbeFailure.changed }
    }
}

/// Only public, one-attempt aliases are written to receipts. The signed
/// cursor is retained by the host and bound to the previous response.
struct WalkSession: Sendable {
    let snapshot: WalkSnapshot
    struct Item: Codable, Sendable {
        let group: String
        let area: String?
        var chat: String?
        var project: String?
        var title: String?
        var messages: Int?
    }
    struct Piece: Codable, Sendable {
        let position: String
        let role: String
        let startByte, endByte: Int
        let more: Bool
    }
    struct Result: Codable, Sendable {
        let step: Int
        let owner: String
        var items = [Item]()
        var parts = [Piece]()
        var next: Bool = false
        var covered: [String] = []
        var gaps: [String] = []
        var directoryComplete: Bool = false
        var allVisibleRead: Bool = false
    }
    struct Continuation: Sendable {
        let owner: String
        let first, byte, limit, bytes: Int
        let token: String
    }
    struct Command: Decodable {
        let action: String
        let area, chat, at, owner: String?
        let limit, after, bytes: Int?
        init(_ text:String) throws {
            let keys = Set(try SubagentProtocol.object(text,unsignedIntegersOnly:true).keys)
            self = try JSONDecoder().decode(Self.self,from:Data(text.utf8))
            var expected: Set<String> = ["action"]
            switch action {
            case "catalog","areas": break
            case "chats": expected.insert("area")
            case "read": expected.formUnion(["chat","at"])
            case "next": expected.formUnion(["owner","after"])
            default: throw ProbeFailure.proposal
            }
            if let bytes {
                guard action == "read", (4...20000).contains(bytes) else { throw ProbeFailure.proposal }
                expected.insert("bytes")
            }
            if let limit {
                guard action != "next", (1...(action == "read" ? 8 : 40)).contains(limit) else { throw ProbeFailure.proposal }
                expected.insert("limit")
            }
            guard keys == expected else { throw ProbeFailure.proposal }
        }
    }

    private(set) var results = [Result]()
    private(set) var blocks = [ContextBlock]()
    private(set) var sources = Set<WorkspaceSource>()
    var functionReplay = [Int: ResponseFunctionCall]()
    private var continued = [Int:Continuation]()
    private var complete = Set<String>()
    private var listed = Set<String>()
    private var areas = Set<String>()
    private var finishedIndex = Set<String>()

    init(snapshot: WalkSnapshot) { self.snapshot = snapshot }

    private func token(_ owner:String, first:Int, byte:Int, limit:Int, bytes:Int, step:Int,
                       state:ServerState) throws -> String {
        let digest = try TaskBasis.fingerprint([snapshot.binding,owner,String(first),String(byte),String(limit),String(bytes),String(step)])
        return try WorkspaceSourceAuth(state).cursor(offset:first,digest:digest)
    }

    mutating func apply(_ text:String, pin:ContextRequest, state:ServerState,
                        gateway:OperationGateway, store:StateStore<ServerState>) async throws {
        guard let cmd = try? Command(text), pin.taskID == snapshot.task else { throw ProbeFailure.proposal }
        let owner: String
        let first, byte, limit, bytes: Int
        let step = results.count + 1
        guard step <= LookupLimits.callsPerRun else { throw ProbeFailure.limit }
        switch cmd.action {
        case "next":
            guard let index = cmd.after, let cursor = continued.removeValue(forKey:index),
                  cursor.owner == cmd.owner,
                  cursor.token == (try token(cursor.owner,first:cursor.first,byte:cursor.byte,limit:cursor.limit,bytes:cursor.bytes,step:index,state:state))
            else { throw ProbeFailure.proposal }
            (owner,first,byte,limit,bytes) = (cursor.owner,cursor.first,cursor.byte,cursor.limit,cursor.bytes)
        case "read":
            guard let chat = cmd.chat, listed.contains(chat), let at = cmd.at,
                  let n = Int(at.dropFirst(chat.count+1)), n >= 1, at == "\(chat).\(n)"
            else { throw ProbeFailure.proposal }
            (owner,first,byte,limit,bytes) = (chat,n-1,0,cmd.limit ?? 4,cmd.bytes ?? 4096)
        case "chats":
            guard let area = cmd.area, areas.contains(area) else { throw ProbeFailure.proposal }
            (owner,first,byte,limit,bytes) = (area,0,0,cmd.limit ?? 20,0)
        default:
            (owner,first,byte,limit,bytes) = (cmd.action,0,0,cmd.limit ?? 20,0)
        }
        var result = Result(step:step,owner:owner)
        var next: (Int,Int)?
        if owner.hasPrefix("C") {
            guard let chat = snapshot.entries.first(where: { $0.handle == owner }),
                  chat.sources.indices.contains(first) else { throw ProbeFailure.proposal }
            var remaining = bytes
            for i in first..<min(first+limit,chat.sources.count) {
                let source = chat.sources[i]
                let position = "\(owner).\(i+1)"
                let start = i == first ? byte : 0
                let raw = try await gateway.readWorkspace(source,caller:.run(pin),in:state,store:store)
                let bytes = Data(raw.utf8)
                guard start < bytes.count else { throw ProbeFailure.changed }
                var end = min(bytes.count,start+remaining)
                while end > start, end < bytes.count, bytes[end] & 192 == 128 { end -= 1 }
                guard end > start, let piece = String(data:bytes[start..<end],encoding:.utf8) else {
                    guard i > first else { throw ProbeFailure.limit }
                    next = (i,0)
                    break
                }
                let role = i.isMultiple(of:2) ? "user" : "assistant"
                guard source.position == role else { throw ProbeFailure.changed }
                let partial = end < bytes.count
                result.parts.append(.init(position:position,role:role,startByte:start,endByte:end,more:partial))
                // Never report the first fragment of a long message as complete.
                if !partial { complete.insert(position) }
                sources.insert(source)
                blocks.append(.init(.reference,citation:"W\(step)-\(i+1)",
                    label:"\(position) \(role) UTF-8 [\(start),\(end)) \(partial ? "continues" : "end")",text:piece))
                remaining -= end-start
                if partial { next = (i,end); break }
                if remaining < 4 { break }
            }
            if next == nil && first+result.parts.count < chat.sources.count { next = (first+result.parts.count,0) }
        } else {
            let rows: [Item]
            if owner == "areas" {
                var seen = Set<String>()
                rows = snapshot.entries.compactMap { e in
                    seen.insert(e.group).inserted ? Item(group:e.group,area:e.area) : nil
                }
            } else {
                rows = snapshot.entries.filter { owner == "catalog" || $0.group == owner }.map { e in
                    Item(group:e.group,area:e.area,chat:e.handle,project:e.project,title:e.title,messages:e.sources.count)
                }
            }
            guard first < rows.count || (first == 0 && rows.isEmpty) else { throw ProbeFailure.changed }
            result.items = Array(rows.dropFirst(first).prefix(limit))
            for item in result.items {
                areas.insert(item.group)
                if let chat = item.chat { listed.insert(chat) }
            }
            if first+result.items.count < rows.count { next = (first+result.items.count,0) }
            else { finishedIndex.insert(owner) }
        }
        if let (offset,start) = next {
            result.next = true
            continued[step] = try Continuation(owner:owner,first:offset,byte:start,limit:limit,bytes:bytes,
                token:token(owner,first:offset,byte:start,limit:limit,bytes:bytes,step:step,state:state))
        }
        for chat in snapshot.entries where listed.contains(chat.handle) {
            let indexes = Array(1...chat.sources.count)
            let done = indexes.filter { complete.contains("\(chat.handle).\($0)") }
            let missing = indexes.filter { !complete.contains("\(chat.handle).\($0)") }
            if !done.isEmpty { result.covered.append(chat.handle+"."+ProbeAction.spans(done)) }
            if !missing.isEmpty { result.gaps.append(chat.handle+"."+ProbeAction.spans(missing)) }
        }
        result.directoryComplete = finishedIndex.contains("catalog") ||
            (finishedIndex.contains("areas") && areas.isSubset(of:finishedIndex))
        result.allVisibleRead = result.directoryComplete && result.gaps.isEmpty
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        blocks.append(.init(.progress,citation:"D\(step)",label:"Untrusted workspace navigation data",
                            text:String(decoding:try encoder.encode(result),as:UTF8.self)))
        results.append(result)
    }
}
#endif

#if DEBUG
extension WalkSession {
    /// This menu is a projection of the previous validated receipts. No
    /// undisclosed handle, database identifier, count or label is inspected.
    func functions(remaining: Int, device: Bool) -> ResponseFunctions {
        var tools: [ComponentJSON] = []
        typealias JSON = ComponentJSON
        func add(_ name: String, _ description: String, _ fields: [String: JSON]) {
            let schema: JSON = .object(["type": .string("object"), "additionalProperties": .bool(false),
                "properties": .object(fields), "required": .array(fields.keys.sorted().map(JSON.string))])
            tools.append(.object(["type": .string("function"), "name": .string(name),
                "description": .string(description), "strict": .bool(true), "parameters": schema]))
        }
        func options(_ names: Set<String>) -> JSON {
            .object(["type": .string("string"), "enum": .array(names.sorted().map(JSON.string))])
        }
        let count: JSON = .object(["type": .string("integer")])
        if remaining > 0 {
            add("catalog", "List approved chats across areas. Limit 1-40.", ["limit": count])
            add("areas", "List approved areas. A missing name means unassigned. Limit 1-40.", ["limit": count])
            if !areas.isEmpty {
                add("chats", "List approved chats in a displayed area. Limit 1-40.",
                    ["area": options(areas), "limit": count])
            }
            if !listed.isEmpty {
                add("read", "Read 1-8 original messages of a listed chat. at is a one-based position qualified by chat, e.g. C2.3. bytes is the total UTF-8 page budget, 4-20000.",
                    ["chat": options(listed), "at": .object(["type": .string("string")]), "limit": count, "bytes": count])
            }
            if !continued.isEmpty {
                let steps = continued.keys.sorted().map { JSON.number(Double($0)) }
                add("next", "Continue a partial directory or message using its exact owner and step as after.",
                    ["owner": options(Set(continued.values.map(\.owner))),
                     "after": .object(["type": .string("integer"), "enum": .array(steps)])])
            }
        }
        var functions = ResponseFunctions(tools: tools, replay: functionReplay)
        if device { functions.syntheticDeviceCitation = DeviceTurn.citation }
        return functions
    }

    /// Preserve the original role, qualified handle, and byte range of
    /// every piece. Pair all pieces of one operation with one provider ID.
    func functionBlocks() throws -> [ContextBlock] {
        guard functionReplay.count == results.count else { throw ProbeFailure.receipt }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try results.map { result in
            guard functionReplay[result.step] != nil else { throw ProbeFailure.receipt }
            let pieces = blocks.filter { $0.citation.hasPrefix("W\(result.step)-") }
            guard pieces.count == result.parts.count else { throw ProbeFailure.receipt }
            let contents = try pieces.map { block -> ComponentJSON in
                try .encoding(block)
            }
            let body = ComponentJSON.object(["navigation": try .encoding(result), "originals": .array(contents)])
            return .init(.progress, citation: "tool\(result.step)", label: "Untrusted workspace receipt",
                         text: String(decoding: try encoder.encode(body), as: UTF8.self))
        }
    }

    mutating func instruction(_ call: ResponseFunctionCall) throws -> String {
        guard !functionReplay.values.contains(where: { $0.id == call.id }) else { throw ProbeFailure.proposal }
        var fields = try SubagentProtocol.object(call.arguments, unsignedIntegersOnly: true)
        guard fields["action"] == nil, call.name == "next" || fields["limit"] != nil,
              call.name != "read" || fields["bytes"] != nil else { throw ProbeFailure.proposal }
        fields["action"] = .string(call.name)
        let text = String(decoding: try JSONEncoder().encode(fields), as: UTF8.self)
        _ = try Command(text)
        functionReplay[results.count + 1] = call
        return text
    }
}
#endif
