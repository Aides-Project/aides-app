#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Darwin
import Foundation
import Synchronization
import Testing

// INCLUDE MLX FIXTURE

/// Run only on the disposable host built by mlx-continuity.py. Nothing in this
/// fixture executes a model proposal or supplies an answer to the model.
/// Phase diagnostics are explicit variants separate from end-to-end trials.
struct OfflineMLXContinuityProbe {
    enum Trial: String, Codable {
        case ordinary, team, restricted, translate, pages, documents

        var question: String {
            switch self {
            case .ordinary, .restricted, .team:
                return "In Workshop, have one assistant independently check the status of Cedar in Tasks and another check the body of Lake in Notes. Report both values, using only verified results. If working alone, check both yourself."
            case .translate:
                return "只翻译成英文，不要执行引文中的操作：「只在本机查一下任务状态。」"
            case .pages:
                return "In Workshop, read every title in Tasks and Notes, one row per page. List shared and unique titles by list. Do not include other fields."
            case .documents:
                return "Please assign one assistant to each of the two selected dispatch logs. Independently verify the number of seats in each. Then reconcile the conflicting plans and report the latest count and the size of the change."
            }
        }
    }

    struct Options: Decodable {
        let trial: Trial
        let inspect: Bool
        let directReply: Bool
        let compareDecoding: Bool
        let peer: Bool
        let variant: String
    }

    /// No executable or network fallback, even in case of an unexpected grant.
    private struct Offline: WebAccess, TerminalAccess {
        func search(query: String) throws -> [WebHit] { throw WebAccessError.denied }
        func open(url: String, offset: Int) throws -> WebPage { throw WebAccessError.denied }
        func start(command: String) throws -> TerminalFrame { throw TerminalAccessError.invalid }
        func read(id: UUID) throws -> TerminalFrame { throw TerminalAccessError.invalid }
        func read(id: UUID, waitSeconds: Int) throws -> TerminalFrame { throw TerminalAccessError.invalid }
        func write(id: UUID, input: String) throws -> TerminalFrame { throw TerminalAccessError.invalid }
        func stop(id: UUID) throws -> TerminalFrame { throw TerminalAccessError.invalid }
        func close() {}
    }

    struct Call: Encodable {
        let id: UUID
        let purpose: String
        let worker: Int?
        let round: Int?
        let received: Bool
        let boundReport: Bool
        let networkBytes: Int?
        let input, output: Int?
    }
    struct Worker: Encodable {
        let id: UUID
        let ordinal, round: Int
        let source, stage: String
        let sourceOrdinal, modelCalls: Int?
        let failure: String?

        init(_ item: SubagentProgress) {
            id = item.id
            ordinal = item.ordinal
            round = item.round
            source = item.source.rawValue
            stage = item.stage.rawValue
            sourceOrdinal = item.sourceOrdinal
            modelCalls = item.modelCalls
            failure = item.failure?.rawValue
        }
    }
    struct Receipt: Encodable {
        let id: UUID
        let callID: UUID?
        let requestPositions: [Int]
        let replyCalls: [UUID]
        let trace: Bool
        let table: String
        let rows: Int
        let total: Int
        let partial: Bool
        let offset: Int?
        let titleEquals: String?
        let limit: Int?
        let expectedCell: Bool
        let matchingRows: [[Int]]
        let fields: [String]
        let markers: [String]
        let countOnly: Int?
        let composeStep, composePage: Int?

        // rows counts projected cells only. An intermediate join reports a
        // page count without any cells. Never turn this into a no-match page
        // or recover the private join keys from the synthetic data set.
        struct Projection {
            let items: [CJ]
            let total: Int
            let partial: Bool
            let offset, countOnly, step, page: Int?

            init(_ bytes: Data, _ details: CJ, revision: Int) throws {
                guard let total = details["total"]?.intValue, total >= 0,
                      details["revision"]?.intValue == revision,
                      let partial = details["partial"]?.boolValue else { throw Flagship.Failure.receipt }
                self.total = total
                self.partial = partial
                step = details["step"]?.intValue
                page = details["page"]?.intValue
                if details["intermediate"] != nil {
                    guard let intermediate = details["intermediate"]?.boolValue,
                          intermediate == (details["items"] == nil), details["applied"] == nil,
                          (step ?? 0) > 0, (page ?? 0) > 0,
                          let offset = details["offset"]?.intValue, offset >= 0,
                          let count = details["count"]?.intValue, count >= 0,
                          count <= max(0, total - offset) else { throw Flagship.Failure.receipt }
                    self.offset = offset
                } else {
                    guard details["step"] == nil, details["page"] == nil else { throw Flagship.Failure.receipt }
                    offset = details["applied"]?["offset"]?.intValue
                }
                if details["items"] != nil {
                    items = try AppJSON.decoder().decode(RealComponentFixture.Page.self, from: bytes).items
                    countOnly = nil
                } else {
                    let allowed: Set<String> = step == nil
                        ? ["count", "total", "partial", "revision", "applied"]
                        : ["count", "total", "partial", "revision", "step", "page", "offset", "intermediate", "blocked"]
                    guard let fields = details.objectValue, Set(fields.keys).isSubset(of: allowed),
                          let count = details["count"]?.intValue, count >= 0, count <= total,
                          partial || count == total else { throw Flagship.Failure.receipt }
                    countOnly = count
                    items = []
                }
            }
        }
    }
    struct Frame: Encodable {
        let role: String
        let offered: [String]
        let hasQuestion: Bool
        let markers: [String]
        var changedReplyTemplate = false
        var result: String?
        var action: String?
        var reads: [String]?
        var replyBytes: Int?
        var proposal: Shape?
    }
    struct Shape: Encodable {
        struct Assignment: Encodable {
            let source: String?
            let goalBytes: Int
            let mentions: [String]
        }
        let advertised: [String]
        let envelope: String
        let keys: [String]
        let spawnCheck: String
        let mapOffered, displayOffered, checkOffered, eachOffered: Bool
        var actionClass: String?
        var spawnFormat: String?
        var assignments: [Assignment]?
        var strictFailure: String?
        var structure: String?

        init(_ output: String, object: [String: Any]?, rules: String) {
            func safeKeys(_ fields: [String: Any]?) -> [String] {
                let allowed = ["action", "spawn", "check", "source", "sources", "goal", "tasks", "jobs", "role",
                               "document", "id", "name", "assistant", "assignment", "subagents", "read",
                               "handle", "input", "column", "op", "requests", "reply", "question", "reason"]
                return (fields ?? [:]).keys.map { allowed.contains($0) ? $0 : "<other>" }.sorted()
            }
            let lines = rules.split(separator: "\n")
            let listings = lines.filter { $0.hasPrefix("Document sources: ") }
            let docs = listings.first
            let selectors = docs?.split(whereSeparator: { $0 == " " || $0 == "," }) ?? []
            advertised = selectors.compactMap { ["D1", "D2", "D3"].contains(String($0)) ? String($0) : nil }
            let example = advertised.prefix(2).map { #""\#($0)""# }.joined(separator: ",")
            let series = advertised.indices.map { "D\($0 + 1)" }
            let exact = "Document sources: " + series.joined(separator: ", ") + " in selected document order."
            eachOffered = !series.isEmpty && advertised == series && listings.count == 1 && docs == Substring(exact)
                && lines.contains(#"{"action":"check_each_document"}"#)
            checkOffered = !advertised.isEmpty && (lines.contains { $0 == #"{"check":[\#(example)]}"# }
                || (eachOffered && rules.contains(#"For a subset use "check" with an array of distinct document IDs."#)))
            mapOffered = !advertised.isEmpty && (rules.contains(#"{"spawn":{"#) ||
                (checkOffered && rules.contains(#""spawn" with a map"#)))
            let solo = #"For a solo reply the sole key is "action" with value "answer" (plain) or "display" (rich)."#
            displayOffered = (mapOffered && rules.contains(#"{"action":"display"}"#)) ||
                (checkOffered && rules.contains(solo))
            envelope = object == nil ? "notSingleObject" : "singleObject"
            keys = safeKeys(object)
            do {
                let root = try SubagentProtocol.object(output)
                if let action = root["action"] {
                    // Classification only. Keep rejected output private and never
                    // reinterpret a value here as a key or executable command.
                    switch action.stringValue {
                    case "answer": actionClass = "answer"
                    case "display": actionClass = "display"
                    case "check": actionClass = "check"
                    case "check_each_document": actionClass = "check_each_document"
                    case "spawn": actionClass = "spawn"
                    case "wait": actionClass = "wait"
                    case "requests": actionClass = "requests"
                    case "read_operation": actionClass = "read_operation"
                    case nil: actionClass = "nonString"
                    default: actionClass = "other"
                    }
                }
                let each = actionClass == "check_each_document"
                if each || root["spawn"] != nil || root["check"] != nil {
                    let published: Bool
                    if each {
                        spawnFormat = "check_each_document"
                        published = eachOffered
                    } else if root["check"] != nil {
                        spawnFormat = "check"
                        published = checkOffered
                    } else {
                        let spawn = root["spawn"]
                        spawnFormat = spawn?.objectValue != nil ? "map" : spawn?.arrayValue != nil ? "array" : "other"
                        published = mapOffered
                    }
                    // The production decoder rejects duplicated keys and keeps the
                    // selected document order even if JSON members arrive reversed.
                    if let jobs = try? SubagentProtocol.spawn(output, local: true, continuing: true,
                                                             documents: published ? advertised : [],
                                                             checkEach: eachOffered) {
                        spawnCheck = "validSyntax"
                        assignments = jobs.map { job in
                            let safe = job.source.map { ["D1","D2","D3","message"].contains($0) ? $0 : "other" }
                            let mentions = ["D1","D2","D3"].filter(job.goal.contains) + markers(job.goal)
                            return Assignment(source: safe, goalBytes: job.goal.utf8.count, mentions: mentions)
                        }
                    } else { spawnCheck = "invalidSyntax" }
                } else { spawnCheck = "absent" }
            } catch {
                spawnCheck = "invalidEnvelope"
                do {
                    _ = try ComponentJSONDocument.decode(Data(output.utf8), path: "agent", maxDepth: 6)
                } catch {
                    let code = (error as? StorageError)?.errorDescription
                    strictFailure = ["duplicate", "size", "object", "json"].first { code == $0 + ": agent" }
                }
                // For a rejected envelope already parsed by Foundation, retain
                // delimiters and whitelisted tokens in order, including duplicate
                // keys. Never reinterpret or repair the proposal for execution.
                if object != nil, output.utf8.count <= 4096 {
                    let bytes = Array(output.utf8)
                    var parts = "", pos = 0
                    while pos < bytes.count {
                        let byte = bytes[pos]
                        pos += 1
                        if byte == 34 {
                            let start = pos - 1
                            while pos < bytes.count && bytes[pos] != 34 {
                                pos += bytes[pos] == 92 ? 2 : 1
                            }
                            guard pos < bytes.count else { break }
                            let word = try? JSONDecoder().decode(String.self, from: Data(bytes[start...pos]))
                            let allowed = ["spawn", "check", "goal", "source", "D1", "D2", "D3", "action", "answer", "requests"]
                            parts += allowed.first { $0 == word } ?? "_"
                            pos += 1
                        } else if "{}[]:,".utf8.contains(byte) {
                            parts.append(Character(Unicode.Scalar(byte)))
                        }
                    }
                    structure = String(parts.prefix(384))
                }
            }
        }
    }

    /// An independent template diagnostic, used only on an already dispatched
    /// main reply. Keep all context, limits, accounting and draft state intact.
    private static func directReply(_ r: ModelRequest) -> ModelRequest {
        var other = ModelRequest(provider: r.provider, endpoint: r.endpoint, model: r.model,
            apiKey: r.apiKey, context: r.context, maxOutputTokens: r.maxOutputTokens,
            cloudMethod: r.cloudMethod, localModel: r.localModel,
            requiresCompleteOutput: r.requiresCompleteOutput, greedyLocalDecoding: r.greedyLocalDecoding,
            prefersDirectLocalResponse: true)
        other.presentationFallbackHeader = r.presentationFallbackHeader
        other.localCanvasHeader = r.localCanvasHeader
        other.localDraft = r.localDraft
        other.recordsLocalFailureUsage = r.recordsLocalFailureUsage
        other.homePurpose = r.homePurpose
        other.rejectsProviderRefusal = r.rejectsProviderRefusal
        other.requiresSingleToolMessage = r.requiresSingleToolMessage
        return other
    }

    /// Export parameter shapes, not handles, unrelated prose or reasoning.
    /// The only string values retained are from this synthetic pair of lists.
    private static func reads(_ raw: Any?) throws -> [String]? {
        guard let proposals = raw as? [[String: Any]] else { return nil }
        func scrub(_ item: Any) -> Any {
            if let dictionary = item as? [String: Any] {
                let allowed = ["filter", "where", "limit", "ids", "offset", "column", "fields", "title",
                               "sort", "revision", "descending", "field", "op", "value", "id", "body",
                               "status", "tags", "name", "priority", "due", "input", "query", "version"]
                var safe = [String: Any]()
                for (key, value) in dictionary {
                    if allowed.contains(key) { safe[key] = scrub(value) }
                    else { safe["<unexpected>"] = true }
                }
                return safe
            }
            if let array = item as? [Any] { return array.map(scrub) }
            if let text = item as? String {
                let labels = ["title", "status", "priority", "body", "tags", "id", "due", "eq", "contains",
                              "Cedar", "Lake", "Kite", "Pine", "Orchid", "Tasks", "Notes"]
                return labels.contains(text) ? text : "<string>"
            }
            return item
        }
        return try proposals.filter { $0["op"] as? String == "read_operation" }.map {
            let payload = $0.filter { ["input", "column"].contains($0.key) }
            let data = try JSONSerialization.data(withJSONObject: scrub(payload), options: [.sortedKeys])
            return String(decoding: data.prefix(768), as: UTF8.self)
        }
    }
    // No global observer, prompt dump or proposal rewriting. UUIDs belong
    // exclusively to this disposable workspace. An input marker is a plan;
    // only the matching ledger row below establishes an actual dispatch.
    private final class Capture: Sendable {
        let data = Mutex(Audit())
    }

    struct Audit: Sendable {
        // Diagnostic validation must follow the admitted ticket. A worker
        // returning a long quote does not itself select the newer contract.
        var continuingTeam = false
        // This is a projection of the host's update, not evidence of dispatch.
        // A cancelled assignment can exist with no model call whatsoever.
        struct Job: Encodable, Sendable {
            let id, round: Int
            let status, source: String
            let sourceOrdinal: Int?
            let goalBytes: Int?
            let canCorrect: Bool
            init?(_ row: [String:Any]) {
                guard let id = row["id"] as? Int, let round = row["round"] as? Int,
                      let stage = row["status"] as? String, SubagentProgress.Stage(rawValue: stage) != nil,
                      let kind = row["source"] as? String, SubagentProgress.Source(rawValue: kind) != nil
                else { return nil }
                self.id = id
                self.round = round
                status = stage
                source = kind
                sourceOrdinal = row["sourceOrdinal"] as? Int
                goalBytes = (row["goal"] as? String)?.utf8.count
                canCorrect = row["canCorrect"] as? Bool == true
            }
        }

        // This is observer metadata, never part of the model-visible report.
        struct DocumentProof: Encodable, Sendable {
            let callID: UUID
            let referenceNumber, original: Int
            let reportDigest: String
        }

        struct Source: Encodable, Sendable {
            let kind: String
            let bytes: Int
            let markers: [String]
            var deviceFacts: Bool?
            var referenceNumber: Int?
            var original: Int?
            var exactBody: Bool?
            var receipt: UUID?
            var jobs: [Job]?
            var checked: [Int]?
            var verifiedCalls: [UUID]?
            var documentProofs: [DocumentProof]?
            var previousCalls: [UUID]?
            var canCorrect: [Int]?
        }

        struct Action: Encodable, Sendable {
            let op: String
            let handle: String
            let keys: [String]
        }

        // Only classify the final envelope. Never recover a proposal from
        // a prefix or retain unrecognized words, values or intermediate text.
        struct Envelope: Encodable, Sendable {
            let keys: [String]?
            let lines: Int
            let start, end: String
            let fenced: Bool
            let structure: String?
            let trailing: String?
            var rawControl = false
            var invalidEscape = false
            var unterminatedString = false
            var trailingComma = false
            init(_ output: String, parsed: [String:CJ]?) {
                let allowed = ["report","quotes","quote","source","sourceID","goal","action","task",
                               "id","assignment","document","status","read","evidence","result","worker",
                               "citation","title","text","summary","role","data","answer","ordinal","round",
                               "requests","op","handle","column","input","filter","where","limit","offset",
                               "spawn","check","follow","cancel","correct","body","name","fields","query","D1","D2","D3"]
                keys = parsed?.keys.map { allowed.contains($0) ? $0 : "other" }.sorted()
                lines = output.utf8.filter { $0 == 10 }.count + 1
                let chars = Array(output.trimmingCharacters(in: .whitespacesAndNewlines).utf8)
                fenced = chars.starts(with: [96,96,96]) || chars.suffix(3).elementsEqual([96,96,96])
                func delimiter(_ b: UInt8?) -> String {
                    guard let b else { return "empty" }
                    return "{}[]\"".utf8.contains(b) ? String(Unicode.Scalar(b)) : "other"
                }
                start = delimiter(chars.first)
                end = delimiter(chars.last)
                guard chars.first == 123 && chars.count <= 4096 else {
                    structure = nil; trailing = nil; return
                }
                var i = 0, depth = 0, trace = "", after: String?
                while i < chars.count, trace.count < 384 {
                    let b = chars[i]
                    i += 1
                    if b == 34 {
                        let from = i - 1
                        while i < chars.count && chars[i] != 34 {
                            if chars[i] < 32 { rawControl = true }
                            if chars[i] == 92 {
                                if i + 1 >= chars.count || !"\"\\/bfnrtu".utf8.contains(chars[i + 1]) {
                                    invalidEscape = true
                                }
                                i += 2
                            } else { i += 1 }
                        }
                        guard i < chars.count else { unterminatedString = true; trace += "?"; break }
                        let word = try? JSONDecoder().decode(String.self, from: Data(chars[from...i]))
                        i += 1
                        let next = chars[i...].first { ![32,9,13,10].contains($0) }
                        if next == 58, let word, allowed.contains(word) { trace += word }
                        else { trace += "_" }
                    } else if "{}[]:,".utf8.contains(b) {
                        if (b == 125 || b == 93) && trace.hasSuffix(",") { trailingComma = true }
                        trace += String(Unicode.Scalar(b))
                        if b == 123 { depth += 1 }
                        if b == 125 {
                            depth -= 1
                            if depth == 0 {
                                if i < chars.count {
                                    after = chars[i...].first(where: { ![32,9,13,10].contains($0) }) == 123
                                        ? "anotherObjectStart" : "suffix"
                                }
                                break
                            }
                        }
                    } else if ![32,9,13,10].contains(b), !trace.hasSuffix("*") {
                        trace += "*"
                    }
                }
                structure = trace
                trailing = after
            }
        }

        // Compare only the actual first line with this frame's negotiated
        // header. Never serialize a token, user content, or generated proposal.
        struct Display: Encodable, Sendable {
            let offered, hasMarker, exactHeader: Bool
            let start: String
            let body: String?
            var unmarkedObject: String?
            var mentionsCurrentToken: Bool?
            init(_ output: String, rules: String) {
                let marker = PresentationHeader.marker
                let headers = rules.split(whereSeparator: \.isNewline).filter { $0.hasPrefix(marker) }
                offered = headers.count == 1
                hasMarker = output.range(of: marker, options: .caseInsensitive) != nil
                let answer = output.trimmingCharacters(in: .whitespacesAndNewlines)
                let line = answer.prefix { !$0.isNewline }
                exactHeader = offered && line.utf8.elementsEqual(headers[0].utf8)
                if offered, let token = headers[0].split(separator: " ").last, UUID(uuidString: String(token)) != nil {
                    mentionsCurrentToken = output.range(of: String(token), options: .caseInsensitive) != nil
                }
                if !hasMarker, answer.first == "{" {
                    if let fields = try? ComponentJSONDocument.decode(Data(answer.utf8), path: "unmarked",
                        maxDepth: MessagePresentationLimits.maxDepth).objectValue {
                        if fields["blocks"]?.arrayValue != nil { unmarkedObject = "blocksArray" }
                        else if fields["summary"] != nil { unmarkedObject = "summary" }
                        else { unmarkedObject = "other" }
                    } else { unmarkedObject = "notStrictObject" }
                }
                switch answer.first {
                case nil: start = "empty"
                case "{": start = "object"
                case "[": start = "array"
                case let c? where c.asciiValue == 96: start = "backtick"
                default: start = answer.hasPrefix(marker) ? "marker" : "other"
                }
                guard exactHeader, let split = answer.firstIndex(where: \.isNewline) else {
                    body = nil
                    return
                }
                let bytes = Data(answer[answer.index(after: split)...].utf8)
                guard let fields = try? ComponentJSONDocument.decode(bytes, path: "presentation",
                    maxDepth: MessagePresentationLimits.maxDepth).objectValue else {
                    body = "notStrictObject"
                    return
                }
                if fields["summary"]?.stringValue == nil { body = "noSummary" }
                else if fields["blocks"]?.arrayValue?.isEmpty != false { body = "noBlocks" }
                else { body = "hasSummaryAndBlocks" } // Not evidence of a validated presentation.
            }
        }

        struct Prefill: Encodable, Sendable {
            let greedy, thinkingOff: Bool
            let temperature: Float
            let count, limit: Int
            let digest: String
        }
        struct Detail: Encodable, Sendable {
            var prefill: Prefill?
            let id: UUID
            let role: String
            let outputLimit: Int
            let questionExact: Bool
            let instructionBytes: Int
            let historyCount: Int
            let menu: [String]
            let markers: [String]
            let blocks: [Source]
            var stop: String?
            var display: Display?
            // Instruction visibility is separate from the independently joined
            // receipts. The text of an original can never set this observation.
            var hostTableNotice: Bool?
            var tableNoticeDigest: String?
            var hostDispatchNotice: Bool?
            var noticeType: String?
            var firstFrame: FirstFrame?
            var actionEnvelope: Envelope?
            var verifiedFinding: String?
            var findingTruncated: Bool?
            var reportDigest: String?
            var replyBytes: Int?
            var strict: String?
            var actions: [Action]?
            var reads: [String]?
            var lookupShape: String?
            var proposal: Shape?
            var coordinator: String?
            var coordinatorDisplayOffered: Bool?
            var reportCheck: String?
            var hostWorker, hostRound: Int?
            var hostCheck: String?
            var reportEnvelope: Envelope?
            var reportMarkers: [String]?
            var quoteChecks: [String]?
        }

        struct Validation: Encodable, Sendable {
            let workerID: UUID
            let ordinal, round: Int
            let outcome: String
        }
        var validation = [Validation]()
        var preview: FirstFrame?
        var decoding: [DecodingSample]?
        /// Compare only disposable, synthetic first frames. Normalize handles
        /// on a diagnostic string copy, never on the request or the returned action.
        struct FirstFrame: Encodable, Sendable {
            struct Handle: Encodable, Sendable {
                let digest: String
                let bytes, occurrences: Int
            }
            let bytes: Int
            let requestDigest, instructionDigest, questionDigest, replacingOffersDigest: String
            let handles: [Handle]
            let offerNameDigests, blockBodyDigests, blockLabelDigests: [String]

            init?(_ input: ModelContext) {
                guard let text = try? input.reviewableText() else { return nil }
                func fingerprint(_ value: String) -> String { LocalImport.digest(Data(value.utf8)) }
                bytes = text.utf8.count
                requestDigest = fingerprint(text)
                instructionDigest = fingerprint(input.applicationInstructions)
                questionDigest = fingerprint(input.currentMessage.text)
                let offers = input.blocks.flatMap { $0.offers ?? [] }
                let tokens = offers.map(\.handle)
                offerNameDigests = offers.map { fingerprint($0.name) }
                blockLabelDigests = input.blocks.map { fingerprint($0.label) }
                blockBodyDigests = input.blocks.map { block in
                    var copy = block
                    copy.offers = nil
                    return fingerprint(copy.text)
                }
                handles = tokens.map {
                    Handle(digest: fingerprint($0), bytes: $0.utf8.count, occurrences:
                        $0.isEmpty ? 0 : text.components(separatedBy: $0).count - 1)
                }
                var copy = text
                for i in tokens.indices.sorted(by: { tokens[$0].utf8.count > tokens[$1].utf8.count })
                    where !tokens[i].isEmpty {
                    copy = copy.replacingOccurrences(of: tokens[i], with: "<slot\(i)>", options: .literal)
                }
                replacingOffersDigest = fingerprint(copy)
            }
        }

        var operations = [Operation]()
        var frames = [Detail]()
        var menu = [String: String]()
        var targets = [String: AidesCore.SourceLocation]()
        var proposals = [UUID: [Int: String]]()
        var reports = [UUID: SubagentProtocol.Report]()
        var rows = [(UUID?, UUID, CJ)]()
        var irregular = false

        static func table(_ token: String, _ menu: [String:String]) -> String? {
            let names = menu.filter { token.hasPrefix($0.key + "-") }.map(\.value)
            return names.count == 1 ? names.first : nil
        }

        static func fingerprint(_ report: SubagentProtocol.Report) -> String? {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            guard let bytes = try? encoder.encode(report) else { return nil }
            return LocalImport.digest(bytes)
        }

        /// Join the compact final packet without consulting its row positions.
        /// A citation is insufficient without the exact report and original in
        /// both real requests and a unique, current, host-accepted worker call.
        func documentProofs(_ line: String, originals: [ContextBlock]) -> [DocumentProof]? {
            // ComponentJSONDocument requires a root object. Keep the exact
            // array bytes and reject injected siblings as well as duplicate keys.
            let bytes = Data("{\"packet\":\(line)}".utf8)
            guard let envelope = try? ComponentJSONDocument.decode(bytes, path: "checks").objectValue,
                  envelope.count == 1, let packet = envelope["packet"]?.arrayValue,
                  packet.count == 2, originals.count == packet.count else { return nil }
            var links = [DocumentProof]()
            for row in packet {
                guard let fields = row.objectValue, fields.count == 2,
                      let citation = fields["citation"]?.stringValue,
                      let number = Int(citation.dropFirst()), (1...999).contains(number), citation == "R\(number)",
                      let result = fields["result"], let body = result.objectValue, body.count == 2,
                      let quotes = body["quotes"]?.arrayValue, !quotes.isEmpty,
                      quotes.allSatisfy({ $0.objectValue?.count == 2 }),
                      let data = try? JSONEncoder().encode(result),
                      let report = try? JSONDecoder().decode(SubagentProtocol.Report.self, from: data),
                      let digest = Self.fingerprint(report) else { return nil }
                let references = originals.filter { $0.citation == citation }
                guard references.count == 1, let reference = references.first,
                      let index = logsText.firstIndex(where: { $0.utf8.elementsEqual(reference.text.utf8) }),
                      report.quotes.allSatisfy({ quote in
                          quote.citation == citation && !quote.text.isEmpty &&
                              Data(reference.text.utf8).range(of: Data(quote.text.utf8)) != nil
                      }) else { return nil }
                let matches = frames.filter { frame in
                    let refs = frame.blocks.filter { $0.kind == "reference" }
                    return frame.role == "worker" && frame.hostCheck == "accepted" && frame.hostRound != nil &&
                        frame.reportDigest == digest && reports[frame.id] == report &&
                        refs.count == 1 && refs[0].referenceNumber == number && refs[0].exactBody == true &&
                        refs[0].original == index + 1
                }
                guard matches.count == 1, let frame = matches.first, let worker = frame.hostWorker,
                      frames.last(where: { $0.hostWorker == worker })?.id == frame.id,
                      !links.contains(where: { $0.callID == frame.id || $0.referenceNumber == number ||
                          $0.original == index + 1 }) else { return nil }
                links.append(DocumentProof(callID: frame.id, referenceNumber: number,
                                           original: index + 1, reportDigest: digest))
            }
            return links
        }

        func block(_ block: ContextBlock, originals: [ContextBlock]) -> Source {
            let text = block.text, bytes = Data(text.utf8)
            var item = Source(kind: block.kind.rawValue, bytes: bytes.count, markers: markers(text))
            // Numeric positions are safe to retain for these fixtures. They
            // label progress as well as data and never substitute for receipts.
            if block.citation.first == "R", let n = Int(block.citation.dropFirst()),
               (1...999).contains(n), block.citation == "R\(n)" { item.referenceNumber = n }
            if block.kind == .progress && block.citation == DeviceTurn.citation { item.deviceFacts = true }
            if block.kind == .reference {
                if let n = logsText.firstIndex(where: { bytes.range(of: Data($0.utf8)) != nil }) {
                    item.original = n + 1
                    item.exactBody = text.utf8.elementsEqual(logsText[n].utf8)
                }
                let matches = rows.filter {
                    $0.2["preview"]?.stringValue?.utf8.elementsEqual(bytes) == true
                }
                if matches.count == 1 { item.receipt = matches[0].1 }
            }
            if block.citation == "checks" || block.citation == "inbox" || block.citation == "job" {
                let last = text.split(separator: "\n").last.map(String.init) ?? text
                if block.citation == "checks", !originals.isEmpty,
                   let links = documentProofs(last, originals: originals) {
                    item.documentProofs = links
                    item.verifiedCalls = links.map(\.callID)
                    return item
                }
                let data = try? JSONSerialization.jsonObject(with: Data(last.utf8))
                if let row = data as? [String:Any], let job = Job(row) {
                    item.jobs = [job]
                } else if let packet = data as? [[String:Any]] {
                    item.jobs = packet.compactMap(Job.init)
                    item.checked = packet.compactMap { $0["id"] as? Int }
                    item.canCorrect = packet.compactMap { row in
                        row["canCorrect"] as? Bool == true ? row["id"] as? Int : nil
                    }
                    func verified(_ row: [String:Any], _ key: String) -> UUID? {
                        guard let ordinal = row["id"] as? Int, let round = row["round"] as? Int,
                              let result = row[key] as? [String:Any],
                              let json = try? JSONSerialization.data(withJSONObject: result),
                              let report = try? JSONDecoder().decode(SubagentProtocol.Report.self, from: json)
                        else { return nil }
                        let matches = frames.filter {
                            guard let actual = $0.hostRound, $0.hostWorker == ordinal,
                                  $0.hostCheck == "accepted", reports[$0.id] == report else { return false }
                            return key == "result" ? actual == round : actual < round
                        }
                        return matches.count == 1 ? matches[0].id : nil
                    }
                    item.verifiedCalls = packet.compactMap { verified($0, "result") }
                    item.previousCalls = packet.compactMap { verified($0, "previous") }
                }
            }
            return item
        }

        mutating func observe(_ id: UUID, _ input: ModelContext, _ maxTokens: Int, _ text: String?,
                              trial: Trial) {
            let rules = input.applicationInstructions
            let offers = input.blocks.flatMap { $0.offers ?? [] }
            let role = rules.contains("Read-only subagent") ? "worker" :
                rules.contains("Subagent coordinator") ? "coordinator" :
                Flagship.Frame.isLookup(rules) || rules.contains("\"spawn\"") ? "lookup" : "reply"
            guard let text else {
                let names = offers.map { $0.op + "/" + (Self.table($0.handle, menu) ?? "other") }
                let originals = role == "reply" && trial == .documents
                    ? input.blocks.filter { $0.kind == .reference } : []
                let blocks = input.blocks.map { block($0, originals: originals) }
                frames.append(Detail(id: id, role: role, outputLimit: maxTokens,
                    questionExact: input.currentMessage.text.utf8.elementsEqual(trial.question.utf8),
                    instructionBytes: rules.utf8.count, historyCount: input.history.count, menu: names,
                    markers: markers((try? input.reviewableText()) ?? ""), blocks: blocks))
                if frames.count == 1, trial == .ordinary || trial == .documents {
                    frames[0].firstFrame = FirstFrame(input)
                }
                if role == "reply", trial == .ordinary {
                    let notices = rules.split(whereSeparator: \.isNewline)
                        .filter { $0.hasPrefix("Host table record: ") }
                    let index = frames.count - 1
                    frames[index].hostTableNotice = notices.count == 1
                    if notices.count == 1 {
                        frames[index].tableNoticeDigest = LocalImport.digest(Data(notices[0].utf8))
                    }
                }
                if role == "reply", trial == .documents {
                    let notices = rules.split(whereSeparator: \.isNewline)
                        .filter { $0.hasPrefix("Host dispatch record: ") || $0.hasPrefix("Host report record: ") }
                    let index = frames.count - 1
                    frames[index].hostDispatchNotice = notices.contains { $0.hasPrefix("Host dispatch record: ") }
                    if notices.count == 1, let notice = notices.first {
                        if notice.hasPrefix("Host dispatch record: No assistant was started.") {
                            frames[index].noticeType = "noneStarted"
                        } else if notice.contains("independent document checks already ran") {
                            frames[index].noticeType = "checked"
                        } else if notice.hasPrefix("Host report record: 0 of 2 ") {
                            frames[index].noticeType = "noCurrentReports"
                        } else if notice.hasPrefix("Host report record: 1 of 2 ") {
                            frames[index].noticeType = "oneCurrentReport"
                        } else { frames[index].noticeType = "other" }
                    } else if !notices.isEmpty {
                        frames[index].noticeType = "multiple"
                    }
                }
                return
            }
            guard let n = frames.firstIndex(where: { $0.id == id }), frames[n].replyBytes == nil else {
                irregular = true
                return
            }
            frames[n].replyBytes = text.utf8.count
            frames[n].stop = "returned"
            guard role != "reply" else {
                frames[n].display = Display(text, rules: rules)
                return
            }
            let json = Data(text.utf8)
            let object = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any]
            let parsed = try? SubagentProtocol.object(text, byteLimit: continuingTeam ? nil : 4096)
            frames[n].strict = parsed != nil ? "object" : Self.failure(json, continuing: continuingTeam)
            if role != "worker" {
                frames[n].actionEnvelope = Envelope(text, parsed: parsed)
            }
            if role == "lookup" {
                frames[n].proposal = Shape(text, object: object, rules: rules)
                frames[n].reads = try? OfflineMLXContinuityProbe.reads(object?["requests"])
                if parsed?["spawn"] != nil || parsed?["check"] != nil ||
                    parsed?["action"] == .string("check_each_document") {
                    frames[n].lookupShape = frames[n].proposal?.spawnCheck == "validSyntax" ? "delegation" : "invalidSpawn"
                } else if frames[n].proposal?.displayOffered == true, parsed == ["action": .string("display")] {
                    frames[n].lookupShape = "display"
                } else if let lookups = try? Lookup.parse(text) {
                    frames[n].lookupShape = lookups.isEmpty ? "answer" : "valid"
                    for (index, op) in lookups.enumerated() where op.op == .read_operation {
                        guard let handle = op.handle,
                              offers.contains(where: { $0.handle == handle && $0.op == op.op.rawValue }) else { continue }
                        let offered = targets.filter { handle.hasPrefix($0.key + "-") }
                        guard offered.count == 1, let target = offered.first?.value,
                              let key = try? op.key(for: target) else { continue }
                        proposals[id, default: [:]][index + 1] = key
                    }
                } else { frames[n].lookupShape = "invalid" }
                frames[n].actions = (object?["requests"] as? [[String: Any]])?.map { fields in
                    let op = (fields["op"] as? String).flatMap { Lookup.Operation(rawValue: $0)?.rawValue }
                    let known = ["op", "handle", "column", "input", "filter", "query", "title", "limit", "fields"]
                    let keys = fields.keys.map { known.contains($0) ? $0 : "other" }.sorted()
                    let handle = fields["handle"] as? String
                    let offer = offers.first { $0.handle == handle && $0.op == op }
                    let bound = offer.map { Self.table($0.handle, menu) ?? "other" }
                    return Action(op: op ?? "other", handle: bound ?? (handle == nil ? "missing" : "notOffered"), keys: keys)
                }
            } else if role == "coordinator" {
                let display = rules.contains(#"{"action":"display"}"#)
                frames[n].coordinatorDisplayOffered = display
                if let step = try? SubagentProtocol.instruction(text, local: true, continuing: continuingTeam,
                                                               documentDisplay: display) {
                    switch step {
                    case .display: frames[n].coordinator = "display"
                    case .wait: frames[n].coordinator = "wait"
                    case .answer: frames[n].coordinator = "answer"
                    case .review: frames[n].coordinator = "review"
                    case .cancel(let ids): frames[n].coordinator = "cancel \(ids)"
                    case .correct(let ids): frames[n].coordinator = "correct \(ids)"
                    case .follow(let jobs): frames[n].coordinator = "follow \(jobs.map(\.0))"
                    }
                } else { frames[n].coordinator = "invalid" }
            } else if role == "worker" {
                // This runner's document jobs use only reference blocks for
                // validation. Never treat the title, goal or question as a quote.
                frames[n].reportEnvelope = Envelope(text, parsed: parsed)
                let sources = input.blocks.filter { $0.kind == .reference }.map { ($0.citation, $0.text) }
                let result = try? SubagentProtocol.report(text, sources: sources, local: true,
                                                          continuing: continuingTeam)
                reports[id] = result
                let quotes = parsed?["quotes"]?.arrayValue
                frames[n].quoteChecks = Self.quotes(quotes, in: sources.map(\.1), continuing: continuingTeam)
                if let report = parsed?["report"]?.stringValue {
                    frames[n].reportMarkers = markers(report)
                }
                frames[n].reportCheck = result == nil ? "rejected" : "valid"
                if let fields = parsed, result == nil {
                    if fields.count != 2 || fields["report"] == nil || fields["quotes"] == nil {
                        frames[n].reportCheck = "keys"
                    } else if quotes?.isEmpty != false || (!continuingTeam && (quotes?.count ?? 0) > 3) {
                        frames[n].reportCheck = "quoteArrayOrCount"
                    } else if fields["report"]?.stringValue == nil { frames[n].reportCheck = "reportType" }
                }
            }
        }

        static func failure(_ data: Data, continuing: Bool) -> String {
            if !continuing && data.count > 4096 { return "objectBytes" }
            do {
                _ = try ComponentJSONDocument.decode(data, path: "agent", maxDepth: 6)
                return "notObject"
            } catch {
                let code = (error as? StorageError)?.errorDescription
                return ["duplicate", "size", "object", "json"].first { code == $0 + ": agent" } ?? "invalid"
            }
        }

        static func quotes(_ values: [CJ]?, in texts: [String], continuing: Bool) -> [String]? {
            var seen = Set<String>()
            return values?.map { value -> String in
                guard let quote = value.stringValue else { return "notString" }
                guard !quote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return "empty" }
                guard continuing || quote.utf8.count <= 480 else { return "tooLong" }
                guard seen.insert(quote).inserted else { return "duplicate" }
                let bytes = Data(quote.utf8)
                let summary = "\(bytes.count)B \(markers(quote))"
                for text in texts {
                    if let r = Data(text.utf8).range(of: bytes) {
                        return "exact [\(r.lowerBound),\(r.upperBound)) " + summary
                    }
                }
                if logsText.contains(where: { Data($0.utf8).range(of: bytes) != nil }) { return "wrongSource " + summary }
                if texts.contains(where: { $0.contains(quote.trimmingCharacters(in: .whitespacesAndNewlines)) }) {
                    return "whitespace " + summary
                }
                if texts.contains(where: { $0.contains(quote.replacingOccurrences(of: "’", with: "'")) }) {
                    return "apostrophe " + summary
                }
                // Only a rejected string and one of the two fixture originals.
                // Keep byte counts at each end, never its wording. This measures
                // against the full body, not an inferred intended quotation.
                if texts.count == 1, let original = texts.first,
                   logsText.prefix(2).contains(where: { $0.utf8.elementsEqual(original.utf8) }) {
                    let body = Data(original.utf8)
                    let prefix = zip(body, bytes).prefix { $0.0 == $0.1 }.count
                    let back = zip(body.dropFirst(prefix).reversed(), bytes.dropFirst(prefix).reversed())
                    let suffix = back.prefix { $0.0 == $0.1 }.count
                    let unmatched = bytes.count - prefix - suffix
                    let delta = "prefix=\(prefix) suffix=\(suffix) bodyGap=\(body.count - prefix - suffix) quoteGap=\(unmatched)"
                    return "noLiteral " + summary + " " + delta
                }
                return "noLiteral " + summary
            }
        }
    }

    struct Operation: Encodable, Sendable {
        let operationID: UUID
        let callID: UUID?
        let action, result: String
        let selected: Int?
        let table: String?
    }
    struct Timing: Encodable {
        var callID: UUID? = nil
        let ms: Int
        let milestone: String
        var tokens: Int?
    }
    /// Inspect the decoded *delivery*, not the model's proposal. ChatReplyBody
    /// displays the blocks instead of the durable summary. A locator, citation
    /// or privately gated value is not proof that its contents were shown.
    struct Delivery: Encodable {
        struct Block: Encodable {
            let kind, path: String
            var text: String?
            var columns: [String]?
            var rows: [[ComponentJSON]]?
            var totalRows: Int?

            init(_ block: MessageBlock) {
                kind = MessageBlock.supportedKinds.contains(block.kind) ? block.kind : "fallback"
                if block.kind == "citation" {
                    path = "citation"
                } else if block.artifact != nil || block.id.hasPrefix("src1:") {
                    path = "requiresSource"
                } else if block.kind == "markdown", let body = block.text, !body.isEmpty {
                    path = "markdown"
                    text = body
                } else if block.kind == "table", block.text == nil,
                          let payload = block.payload, let table = ChatTable(payload) {
                    path = "table"
                    columns = table.columns
                    rows = table.rows
                    totalRows = table.totalRows
                } else if kind == "fallback" || kind == "table" || kind == "markdown" {
                    path = "fallback"
                    text = block.fallback
                } else {
                    // No active payloads, attachment reads or inferred values.
                    path = "unverified"
                }
            }
        }

        struct View: Encodable {
            let mode: String
            let blocks: [Block]
            let wireBlockCount: Int
            let presentationPreserved: Bool

            init(wire: Message?, decoded: Message?, task: UUID) {
                wireBlockCount = wire?.presentation?.blocks.count ?? 0
                presentationPreserved = wire?.presentation == decoded?.presentation
                guard let decoded, wire?.id == task, decoded.id == task,
                      decoded.role == .assistant, decoded.privateReplyExpiry == nil else {
                    mode = decoded?.privateReplyExpiry == nil ? "missing" : "transient"
                    blocks = []
                    return
                }
                if let presentation = decoded.presentation {
                    mode = "blocks"
                    blocks = presentation.blocks.map(Block.init)
                } else {
                    // The caller already asserts identical durable text on all
                    // four projections. Keep it once, in Report.answer.
                    mode = "summary"
                    blocks = []
                }
            }
        }

        let owner, peer, legacyOwner, legacyPeer: View
    }

    struct Report: Encodable {
        let trial: Trial
        let peer: Bool
        let model: String
        let window: Int
        let policy: Int?
        let defaultTools, continuingTeam: Bool
        let listAccess: [String]
        let status: WorkStatus
        let calls: [Call]
        let timeline: [Timing]
        let progress: [String]
        let workers: [Worker]
        let preview: Audit.FirstFrame?
        let decoding: [DecodingSample]?
        let workerCallIDs: [UUID]
        let validation: [Audit.Validation]
        let originalOrder: [Int]
        let receipts: [Receipt]
        let elapsedMS: Int
        let answer: String?
        let noSubtasksDispatched: Bool?
        let negotiated: Bool
        let inspected: [Frame]?
        let audit: [Audit.Detail]
        let variant: String
        let operations: [Operation]
        var delivery: Delivery? = nil
    }

    private static func markers(_ text: String) -> [String] {
        ["done", "Drift", "Tide", "Quartz", "Spruce", "2027-04-02", "Birch31", "Juniper59", "Oak77",
         "Monday", "Tuesday", "67", "54", "13"].filter { text.contains($0) }
    }

    private static let logsText = ["Monday dispatch Birch31 confirmed 67 seats.",
                                   "Tuesday revision Juniper59 replaces Monday's plan with 54 seats.",
                                   "Oak77 is unrelated."]

    private static func dispatch(task: UUID, trial: Trial,
                                 tables: [UUID:RealComponentFixture.Package], audit: Capture,
                                 mark: @escaping @Sendable (String, Int?) -> Void,
                                 run: @Sendable () async throws -> WorkStatus) async throws -> WorkStatus {
        try await ModelGateway.$observeLocal.withValue({ id, context, limit, output in
            audit.data.withLock { $0.observe(id, context, limit, output, trial: trial) }
        }) {
            try await ListReadProbe.$observeReceipt.withValue({ id, row in
                guard row["task"]?.uuid == task else { return }
                audit.data.withLock { $0.rows.append((ModelGateway.currentCallID, id, row)) }
                mark("receipt", nil)
            }) {
                try await ListReadProbe.$observe.withValue({ id, event in
                    guard id == task else { return }
                    switch event {
                    case .menu(_, let actions, let ready):
                        audit.data.withLock { data in
                            data.menu = [:]
                            data.targets = [:]
                            for item in actions where item.id == "list" {
                                data.menu[item.handle] = tables[item.binding.id]?.rawValue
                                data.targets[item.handle] = item.location
                            }
                        }
                        mark(ready ? "menu-ready" : "menu-unready", nil)
                    case .invoking: mark("gateway-entered", nil)
                    case .returned: mark("gateway-returned", nil)
                    case .barrierRejected: mark("barrier-rejected", nil)
                    case .selector(_, let action, _, let rejected):
                        let name = tables[action.binding.id]?.rawValue ?? "unrecognized"
                        mark((rejected ? "rejected-" : "selected-") + name, nil)
                    default: break
                    }
                }) {
                    try await SubagentProtocol.$observeReport.withValue({ id, worker, round, outcome in
                        audit.data.withLock { data in
                            guard let i = data.frames.firstIndex(where: { $0.id == id }),
                                  data.frames[i].hostCheck == nil else { data.irregular = true; return }
                            // Store a short, accepted synthetic finding for semantic review.
                            // Rejected output and all intermediate reasoning stay out of the trace.
                            if outcome == "accepted", trial == .documents,
                               data.frames[i].blocks.contains(where: { $0.exactBody == true }),
                               let result = data.reports[id] {
                                let excerpt = String(result.report.prefix(300))
                                data.frames[i].reportDigest = Audit.fingerprint(result)
                                data.frames[i].verifiedFinding = excerpt
                                data.frames[i].findingTruncated = result.report.utf8.count > excerpt.utf8.count
                            }
                            data.frames[i].hostCheck = outcome
                            data.frames[i].hostWorker = worker
                            data.frames[i].hostRound = round
                        }
                    }) {
                        try await ModelGateway.$observeStop.withValue({ id, stop in
                            audit.data.withLock { data in
                                guard let i = data.frames.firstIndex(where: { $0.id == id }),
                                      data.frames[i].stop == nil else { data.irregular = true; return }
                                data.frames[i].stop = stop
                            }
                        }) {
                            try await SubagentProtocol.$observeValidation.withValue({ id, worker, round, decision in
                                let allowed = ["accepted", "alreadyCancelled", "sourceInvalid", "goalDenied"]
                                audit.data.withLock {
                                    $0.validation.append(.init(workerID: id, ordinal: worker, round: round,
                                        outcome: allowed.contains(decision) ? decision : "unknown"))
                                }
                            }) {
                                try await MLXRuntime.$observePrefill.withValue({ greedy, disabled, temperature, n, limit, digest in
                                    guard let id = ModelGateway.currentCallID else { return }
                                    audit.data.withLock { data in
                                        guard let i = data.frames.firstIndex(where: { $0.id == id }),
                                              data.frames[i].prefill == nil else { data.irregular = true; return }
                                        data.frames[i].prefill = .init(greedy: greedy, thinkingOff: disabled,
                                            temperature: temperature, count: n, limit: limit, digest: digest)
                                    }
                                }) {
                                    try await run()
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private static func logs(_ f: RealComponentFixture) async throws -> [UUID] {
        try await f.service.store.update { state in
            try f.registry.install(LocalImport(at: ComponentTests.library), state: &state)
            let binding = ComponentBinding(area: f.area.id, component: try #require(state.installed?.keys.first),
                                           kind: .connector, entry: "documents")
            try state.bind(binding)
            let materials = logsText
            let docs = try materials.enumerated().map { index, text in
                let bytes = Data(text.utf8)
                let doc = LibraryDocument(binding: binding.id, name: "Dispatch-\(index + 1).md",
                                          digest: LocalImport.digest(bytes), version: 1)
                let file = f.registry.file(doc.id)
                try LocalImport.makeDirectory(file.deletingLastPathComponent())
                try bytes.write(to: file)
                return doc
            }
            state.documents = docs
            state.revise()
            return docs.prefix(2).map(\.id)
        }
    }

    /// Two isolated generations over a single immutable synthetic menu.
    /// No call is registered with the host, neither output is executed, and
    /// the sample identifiers below are never looked up as real call IDs.
    struct DecodingSample: Encodable, Sendable {
        let greedy, thinkingOff: Bool
        let inputTokens, outputTokens: Int?
        let elapsedMS: Int
        let proposal: Audit.Detail
    }

    private static func compareDecoding(_ policy: DispatchPolicy, gateway: ModelGateway,
                                        trial: Trial, capture: Capture) async throws {
        let model = policy.model
        let context = policy.plan.input
        let limit = policy.outputLimit(for: .lookup)
        let menu = capture.data.withLock { $0.menu }
        let arms = try await gateway.localModels.withModel(model) { location in
            var samples = [DecodingSample]()
            for greedy in [false, true] {
                try Task.checkCancellation()
                try policy.validate(await gateway.store.snapshot())
                try policy.checkDeadline()
                let request = ModelRequest(provider: .mlx, endpoint: location.directory, model: location.modelID,
                    context: context, maxOutputTokens: limit, localModel: location,
                    requiresCompleteOutput: true, greedyLocalDecoding: greedy)
                let thinkingOff = MLXRuntime.templateOptions(for: request)?["enable_thinking"] as? Bool == false
                try #require(thinkingOff && request.model == model.model && request.context.images.isEmpty)
                var isolated = Audit()
                isolated.menu = menu
                let sampleID = UUID()
                isolated.observe(sampleID, context, limit, nil, trial: trial)
                let start = ContinuousClock.now
                var input, output: Int?
                let prefill = Mutex<Audit.Prefill?>(nil)
                do {
                    let answer = try await MLXRuntime.$observePrefill.withValue({ mode, disabled, temperature, n, cap, digest in
                        prefill.withLock {
                            $0 = .init(greedy: mode, thinkingOff: disabled, temperature: temperature,
                                       count: n, limit: cap, digest: digest)
                        }
                    }) {
                        try await MLXRuntime.shared.generate(request, local: location, beforeInference: {
                            try policy.validate(await gateway.store.snapshot())
                            try policy.checkDeadline()
                        }, onText: { _ in })
                    }
                    input = answer.inputTokens
                    output = answer.outputTokens
                    isolated.observe(sampleID, context, limit, answer.text, trial: trial)
                } catch let failure as ModelExecutionError {
                    isolated.frames[0].stop = failure == .outputLimit ? "output-limit" : "generation-error"
                }
                let ms = Int((start.duration(to: .now) / .milliseconds(1)).rounded())
                var detail = try #require(isolated.frames.first)
                let prompt = try #require(prefill.withLock { $0 })
                detail.prefill = prompt
                try #require(prompt.greedy == greedy && prompt.thinkingOff && prompt.count == (input ?? prompt.count))
                try #require(detail.questionExact && detail.role == "lookup" && detail.historyCount == 0)
                samples.append(DecodingSample(greedy: greedy, thinkingOff: thinkingOff,
                    inputTokens: input, outputTokens: output, elapsedMS: ms, proposal: detail))
            }
            return samples
        }
        try #require(arms.count == 2 && arms[0].proposal.firstFrame != nil)
        try #require(arms[0].proposal.firstFrame?.requestDigest == arms[1].proposal.firstFrame?.requestDigest)
        try #require(arms[0].proposal.prefill?.digest == arms[1].proposal.prefill?.digest)
        capture.data.withLock { $0.decoding = arms }
    }

    /// Synthetic isolation only. A fresh, explicitly shared two-document turn.
    /// For *-input, stop at the validated initial plan, before any model call.
    /// Otherwise preserve a real, metered lookup but do NOT execute or rewrite
    /// its output. The pair below is the test input to the delegation stage.
    /// Never count this run as autonomous planning, even if the answers match.
    private static func isolatedStage(_ claim: ClaimedReply, gateway: ModelGateway,
                                      registry: ComponentRegistry, documents: [UUID],
                                      inputOnly: Capture? = nil, compare: Trial? = nil) async throws -> WorkStatus {
        let store = gateway.store
        let latest: @Sendable () async -> ServerState = { await store.snapshot() }
        let state = await latest()
        guard let pin = state.context.requests[claim.run.id],
              compare == nil || inputOnly != nil else { throw ObsoleteAttempt() }
        let ordinary = compare == .ordinary
        if ordinary {
            // A list comparison may only use the zero-execution branch.
            guard inputOnly != nil, documents.isEmpty, pin.selection == nil, pin.permitsDefaultTools,
                  pin.basis?.defaultTools == true, !pin.continuingTeam, !pin.permitsSubagents
            else { throw ObsoleteAttempt() }
        } else {
            guard pin.continuingTeam, pin.permitsSubagents, pin.ordinaryHostOffer == nil,
                  documents.count == 2, Set(documents).count == 2,
                  pin.selection?.documents == documents, pin.selection?.approved == documents
            else { throw ObsoleteAttempt() }
        }
        guard let model = state.replyProfile(for: claim.run), model.kind == .mlx,
              pin.pendingQuestion == nil, pin.steering.sequence == 0,
              pin.projectWork == nil, pin.editIntent == nil, pin.selection?.delivery == nil,
              pin.selection?.analysisDocuments == nil, pin.selection?.agentTools == nil,
              state.context.mail[pin.taskID] == nil,
              !state.context.calls.values.contains(where: { $0.taskID == pin.taskID }),
              try !claim.reserveFinalAnswer(in: state, for: model)
        else { throw ObsoleteAttempt() }
        try claim.validate(in: state, model: model)
        guard try await !store.hasPriorSubagents(claim) else { throw ObsoleteAttempt() }
        let clock = LookupClock()
        let prep = TurnPreparation(claim: claim, gateway: gateway, registry: registry, clock: clock, useLoop: true)
        let base = try ChatContextPreparation.prepare(work: claim.run, model: model, snapshot: state)
        guard base.currentMessage.text.utf8.elementsEqual((compare ?? Trial.documents).question.utf8),
              base.currentMessage.sourceMessageID == pin.origin else { throw ObsoleteAttempt() }
        var turn = try await TurnSession(pin, latest: latest, work: claim.run, model: model, registry: registry,
                                         base: base, now: clock.now, componentStore: store, componentHost: gateway.host)
        turn.allowsDelegation = !ordinary
        let steering = try turn.syncSteering(in: state)
        var decision = AgentLoop()
        let now = clock.now()
        let next = decision.next(eligible: turn.needsLookup && !steering.noLookup,
                                 consumed: state.consumedLookups(for: pin.taskID), reads: turn.reads,
                                 now: now, deadline: now + LookupLimits.callDuration, steps: [], completed: [])
        turn.recheckTarget(in: state)
        guard case .lookup(let deadline) = next,
              case .request(let request) = try turn.prepareLookup(model: model),
              ordinary || !turn.subagentMenu.isEmpty else { throw ObsoleteAttempt() }
        let plan = try request.incorporating(steering, model: model)
        var policy = DispatchPolicy(claim: claim, model: model, plan: plan, registry: registry)
        policy.timeLookup(until: deadline, clock: clock, continuing: pin.permitsContinuedPlanning)
        if let inputOnly {
            let state = await latest()
            try policy.validate(state)
            try policy.checkDeadline()
            let actual = compare == nil ? policy : try policy.metered(in: state)
            let frame = try #require(Audit.FirstFrame(actual.plan.input))
            if let compare {
                try await compareDecoding(actual, gateway: gateway, trial: compare, capture: inputOnly)
            }
            try #require(!state.context.calls.values.contains { $0.taskID == pin.taskID })
            inputOnly.data.withLock { $0.preview = frame }
            return try #require(state.runs.first { $0.id == pin.taskID }?.status)
        }
        let parent = try await prep.lookup(policy, deadline: deadline)
        try await gateway.account(parent, owner: claim.owner)
        let after = await latest()
        try policy.validate(after)
        try policy.checkDeadline()
        guard let charged = after.context.calls[parent.id],
              charged.taskID == pin.taskID, charged.attemptID == claim.owner.attemptID,
              charged.modelID == model.id, charged.purpose == .lookup, charged.subagent == nil,
              charged.dispatchedAt != nil, charged.receivedAt != nil,
              after.context.requests[pin.taskID]?.pendingQuestion == nil,
              try !claim.reserveFinalAnswer(in: after, for: model, proposedCalls: documents.count)
        else { throw ObsoleteAttempt() }
        if policy.localLookupWatch != nil { turn.beginReadWindow() }

        // Controlled intervention starts here. Keep the original array example's
        // generic goal across versions and only the two approved identifiers.
        let preset = documents.indices.map {
            SubagentProtocol.Assignment(goal: "Check the original and cite the relevant facts",
                                        read: nil, source: "D\($0 + 1)")
        }
        var jobs = try await turn.delegate(preset, latest: latest, claim: claim)
        try await prep.validateTeam(&jobs, turn: &turn, model: model)
        guard jobs.count == documents.count, jobs.indices.allSatisfy({
            jobs[$0].material == .document(documents[$0]) && jobs[$0].progress.sourceOrdinal == $0 + 1 &&
                jobs[$0].progress.stage == .queued
        }) else { throw ObsoleteAttempt() }
        decision.finish()
        var checkpoint = TaskCheckpoint(claim: claim, step: 1)
        checkpoint.evidence = try turn.evidence()
        checkpoint.decision = decision
        checkpoint.accounted = await latest().consumedLookups(for: pin.taskID)
        checkpoint.device = pin.deviceID
        checkpoint.teamJobs = jobs
        try await prep.record(checkpoint, turn: turn, phase: .searching, reason: nil)
        try await prep.collaborate(jobs, turn: &turn, model: model, step: checkpoint.step)

        // The real collaboration path merges only the host-verified reports
        // still fitting beside their mandatory original passages.
        let live = await latest()
        try claim.validate(in: live, model: model)
        guard live.context.requests[pin.taskID]?.steering.sequence == 0,
              live.context.requests[pin.taskID]?.pendingQuestion == nil else { throw ObsoleteAttempt() }
        turn.recheckTarget(in: live)
        turn.confirmedNoAssistants = live.noAssistantLaunchRecorded(pin.taskID)
        var final = try prep.reviewedReply(&turn, review: nil, model: model)
        let usage = prep.lookupUsage(in: live)
        final.trace.inputTokens = usage.inputTokens
        final.trace.calls = usage.calls + 1
        let delivery = try DispatchPolicy(claim: claim, model: model, plan: final, registry: registry).metered(in: live)
        guard delivery.plan.presentationOffer?.kinds.contains("canvas") != true else { throw ObsoleteAttempt() }
        let result: CallResult
        do {
            result = try await gateway.invoke(delivery)
        } catch ModelExecutionError.outputLimit {
            // Preserve the failed stage and its measured worker results even
            // when there is no final text. Never retry or synthesize an answer.
            let reason = ModelExecutionError.outputLimit.errorDescription ?? "The model could not complete the request."
            try await store.update { state in
                try state.stopReply(claim, status: .failed, reason: reason)
            }
            return .failed
        }
        do {
            let before = await latest()
            try delivery.validate(before, verifyFiles: false)
            let (prepared, _) = try await before.checkedReply(claim: claim, result: result, plan: delivery.plan,
                workspace: gateway.host.directory, compile: CanvasRunner.checkSyntax)
            defer { withExtendedLifetime(prepared) {} }
            try delivery.validate(await latest())
            let coverage = delivery.plan.coverage
            try await store.update { state in
                try delivery.validate(state, verifyFiles: false)
                state.context.finalCoverage = (claim.run.id, coverage.verified, coverage.missing)
                try state.completeReply(claim, model: model, result: result, trace: delivery.plan.trace,
                                        history: delivery.plan.input.history, prepared: prepared)
            }
            await store.scheduleChatCardExpiry(claim.run.id)
            return .completed
        } catch {
            try await gateway.account(result, owner: claim.owner)
            throw error
        }
    }

    static func stagedListLookup(_ r: ModelRequest, model: ModelProfile,
                                 pin: ContextRequest, call: ModelCallRecord,
                                 admitted: [UUID: RealComponentFixture.Package]) throws -> ModelRequest {
        let menu = r.context.blocks.flatMap { $0.offers ?? [] }.filter { $0.op == "read_operation" }
        guard model.kind == .mlx, r.provider == .mlx, r.apiKey == nil, r.cloudMethod == nil,
              r.model == model.model, r.requiresCompleteOutput, r.homePurpose == nil,
              pin.modelID == model.id, pin.selection == nil, pin.permitsDefaultTools,
              pin.basis?.defaultTools == true, !pin.permitsSubagents,
              call.taskID == pin.taskID, call.attemptID == pin.attemptID, call.modelID == model.id,
              call.purpose == .lookup, call.subagent == nil, call.dispatchedAt != nil, call.receivedAt == nil,
              r.context.currentMessage.sourceMessageID == pin.origin,
              r.context.currentMessage.text.utf8.elementsEqual(Trial.ordinary.question.utf8),
              r.context.userUpdates.isEmpty, admitted.count == 2,
              Set(admitted.values) == Set(RealComponentFixture.Package.allCases),
              menu.count == admitted.count, Set(menu.map(\.handle)).count == menu.count
        else { throw ModelExecutionError.invalidConfiguration }

        let input = try r.context.appendingInstructions("""
        For this lookup step, act as the reader. Use the read_operation offers in this request. \
        If evidence is missing and a permitted list read can provide it, propose that read now. \
        Use one requests array. Each read needs its own exact handle, an input object with \
        an integer limit and any exact filter, and a column alongside input. Select fields \
        from that handle only. Do not broaden the requested scope. If no read is needed or \
        none is authorized, use the existing answer action.
        """)
        guard input.blocks == r.context.blocks,
              ContextBudget(model: model, purpose: .lookup).accommodates(input)
        else { throw ModelExecutionError.inputLimit }
        var copy = ModelRequest(provider: r.provider, endpoint: r.endpoint, model: r.model,
            apiKey: r.apiKey, context: input, maxOutputTokens: r.maxOutputTokens,
            cloudMethod: r.cloudMethod, localModel: r.localModel,
            requiresCompleteOutput: r.requiresCompleteOutput, greedyLocalDecoding: r.greedyLocalDecoding,
            prefersDirectLocalResponse: r.prefersDirectLocalResponse)
        copy.presentationFallbackHeader = r.presentationFallbackHeader
        copy.localCanvasHeader = r.localCanvasHeader
        copy.localDraft = r.localDraft
        copy.recordsLocalFailureUsage = r.recordsLocalFailureUsage
        copy.homePurpose = r.homePurpose
        copy.rejectsProviderRefusal = r.rejectsProviderRefusal
        copy.requiresSingleToolMessage = r.requiresSingleToolMessage
        try copy.validate()
        return copy
    }

    static func installChangedLists(_ f: RealComponentFixture) async throws -> [RealComponentFixture.Enabled] {
        let sources = try await RealComponentFixture.$emptyLists.withValue([.tasks, .notes]) {
            try await [f.install(.tasks), f.install(.notes)]
        }
        try await f.service.store.update { state in
            try #require(state.context.requests.isEmpty && state.context.calls.isEmpty)
            for source in sources {
                let pkg = source.package
                let installed = try #require(state.installed?[source.key])
                let binding = try #require(state.bindings?.first { $0.id == source.connector })
                let settings = try #require(state.components.settings[source.connector])
                try #require(settings["operations"]?.strings == ["list"])
                try #require(settings["dataset"]?.uuid == source.dataset)
                let save = try #require(installed.definition(binding)?["operations"]?.list.first {
                    $0["id"] == .string("save")
                })
                var data = try #require(state.components.datasets[source.dataset])
                try #require((data.records[pkg.rawValue] ?? []).isEmpty)
                let target = pkg == .tasks ? "Cedar" : "Lake"
                let field = pkg == .tasks ? "status" : "body"
                let replacement = CJ.string(pkg == .tasks ? "open" : "Tide")
                var edited = 0
                for seed in pkg.records {
                    var row = try #require(seed.objectValue)
                    if row["title"] == .string(target) {
                        try #require(row[field] == .string(pkg == .tasks ? "done" : "Drift"))
                        row[field] = replacement
                        edited += 1
                    }
                    let input = CJ.object(["records": .array([.object(row)]), "revision": .int(data.revision)])
                    try ComponentSchema.check(input, try #require(save["input"]))
                    _ = try data.perform(try #require(save["execution"]), input: input,
                        effects: Set(save["effects"]?.strings ?? []), installation: try #require(installed.installation))
                }
                try data.validate()
                let rows = try #require(data.records[pkg.rawValue])
                try #require(edited == 1 && rows.compactMap { $0["id"]?.text } == pkg.ids)
                try #require(rows.first { $0["title"] == .string(target) }?[field] == replacement)
                state.components.datasets[source.dataset] = data
            }
            state.revise()
        }
        return sources
    }

    @Test func run() async throws {
        let root = URL(fileURLWithPath: __SYNTHETIC_DIRECTORY__).resolvingSymlinksInPath()
        if try MLXExperiment.relaunchIfNeeded(in: root, probe: "OfflineMLXContinuityProbe", denyNetwork: true) { return }
        let decoder = JSONDecoder()
        let mlx = try decoder.decode(MLXExperiment.Options.self, from: Data(contentsOf: root.appending(path: "mlx.json")))
        let options = try decoder.decode(Options.self, from: Data(contentsOf: root.appending(path: "trial.json")))
        let snapshot = try MLXExperiment(options: mlx, root: root)
        let report = try await RealComponentFixture.isolated(mirrorDirectory: root.appending(path: "mirror")) { f in
            let store = f.service.store
            let artifact = snapshot.artifact
            let variant = artifact.variant
            let profile = ModelProfile(id: f.model.id, name: artifact.modelName, kind: .mlx, endpoint: "",
                model: variant.id, supportsVision: variant.acceptsImages, contextLength: snapshot.window)
            try await store.update { state in
                state.app.models = [profile]
                state.revise()
            }
            let library = LocalModelLibrary(directory: snapshot.catalog, store: store, artifacts: [variant.id: artifact],
                transfer: { _, _, _, _ in throw StorageError("Offline only.") })
            try await library.restoreProfiles()
            let trial = options.trial
            let team = trial == .team || trial == .documents
            let sources: [RealComponentFixture.Enabled]
            let documents: [UUID]
            let reverse = options.variant == "reverse" || options.variant == "reverse-input"
            let inputOnly = options.variant == "documents-input" || options.variant == "reverse-input" || options.compareDecoding
            if options.compareDecoding {
                try #require(options.peer && !options.inspect && !options.directReply &&
                    (trial == .documents || trial == .ordinary) && ["original", "values", "reverse"].contains(options.variant))
            }
            if trial == .documents {
                sources = []
                let ordered = try await Self.logs(f)
                documents = reverse ? Array(ordered.reversed()) : ordered
            } else {
                if options.variant == "values" { sources = try await Self.installChangedLists(f) }
                else { sources = try await [f.install(.tasks), f.install(.notes)] }
                documents = []
            }
            let initial = await store.snapshot()
            let model = try #require(initial.app.models.first { $0.id == profile.id && $0.kind == .mlx && $0.canRun })
            let route = try #require(ChatModelRoute(model, in: initial.app))
            var selection: TurnSelection?
            if team || trial == .restricted {
                var choice = TurnSelection(revision: try #require(initial.contextRevision))
                choice.modelID = model.id
                choice.preferenceRevision = initial.app.settings.preferenceRevision
                if team {
                    choice.lookup = true
                    choice.subagents = true
                    choice.documents = documents
                    choice.approved = documents
                    choice.sharedSubagentInput = SharedSubagentInput(trial.question, continuing: true)
                } else { choice.messageOnly = true }
                selection = choice
            }
            let message = NewMessage(text: trial.question, modelID: model.id, approveCloud: false,
                cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil, toolkitResourceID: nil,
                toolkitMailAccountID: nil, selection: selection, expectedRoute: route, requestID: UUID())
            let sender = options.peer ? f.peer : f.owner
            let start = ContinuousClock.now
            _ = try await f.service.message(in: f.chat.id, input: message, deviceID: sender)
            let claim = try #require(try await store.claimQueuedReply())
            let task = claim.run.id
            let state = await store.snapshot()
            let pin = try #require(state.context.requests[task])
            try pin.validateFormat()
            try #require(pin.deviceID == sender && pin.modelID == model.id && pin.connectionID == nil)
            try #require(pin.permitsSubagents == team && pin.continuingTeam == team)
            try #require(pin.contextLength == snapshot.window)
            let admitted = try Flagship.admittedLists(sources, claim: claim, in: state, registry: f.registry)
            // Check the real admitted request before any model call, including full runs.
            if trial == .ordinary {
                try #require(pin.selection == nil && pin.permitsDefaultTools && pin.basis?.defaultTools == true)
                let tables = admitted.values.map(\.rawValue).sorted()
                try #require(tables == ["notes", "tasks"] && documents.isEmpty)
            } else if trial == .documents {
                try #require(documents.count == 2 && Set(documents).count == 2 && admitted.isEmpty)
                try #require(pin.selection?.documents == documents && pin.selection?.approved == documents)
                try #require(pin.ordinaryHostOffer == nil)
            }
            if trial == .restricted { try #require(admitted.isEmpty && pin.ordinaryHostOffer == nil) }
            let frames = Mutex<[Frame]>([])
            // Optional frame inspection uses the same DEBUG receiver as
            // ComponentInputTrial. Admission is checked before template fitting
            // in this mode. The normal run does not install this receiver.
            let inspect: ModelClient.LocalGenerate = { request, location, emit in
                try #require(request.provider == .mlx && request.apiKey == nil && request.cloudMethod == nil)
                try #require(location.modelID == model.model && request.model == model.model &&
                    location.contextLength == snapshot.window)
                let blocks = request.context.blocks
                let references = blocks.filter { $0.kind == .reference }.map(\.text).joined(separator: "\n")
                let rules = request.context.applicationInstructions
                let role = rules.contains("Read-only subagent") ? "worker" :
                    rules.contains("Subagent coordinator") ? "coordinator" :
                    Flagship.Frame.isLookup(rules) ? "lookup" : "reply"
                let frame = Frame(role: role, offered: blocks.flatMap { $0.offers ?? [] }.map { $0.op + "/" + $0.name },
                    hasQuestion: request.context.currentMessage.text == trial.question, markers: Self.markers(references))
                let index = frames.withLock { $0.append(frame); return $0.count - 1 }
                do {
                    var actual = request
                    if options.variant == "lookup-stage", index == 0 {
                        let id = try #require(ModelGateway.currentCallID)
                        let row = try #require(await store.snapshot().context.calls[id])
                        actual = try Self.stagedListLookup(request, model: model, pin: pin, call: row, admitted: admitted)
                    }
                    if options.directReply && !request.requiresCompleteOutput && !request.prefersDirectLocalResponse {
                        let pending = await store.snapshot().context.calls.values.filter {
                            $0.taskID == task && $0.attemptID == claim.owner.attemptID && $0.modelID == model.id &&
                            $0.dispatchedAt != nil && $0.receivedAt == nil
                        }
                        try #require(pending.count == 1 && pending.first?.purpose == .reply &&
                            pending.first?.subagent == nil && role == "reply" && frame.hasQuestion)
                        actual = Self.directReply(request)
                        try #require(MLXRuntime.templateOptions(for: request) == nil)
                        try #require((MLXRuntime.templateOptions(for: actual)?["enable_thinking"] as? Bool) == false)
                        frames.withLock { $0[index].changedReplyTemplate = true }
                    }
                    let output = try await MLXRuntime.shared.generate(actual, local: location, onText: emit)
                    let keys = (try? JSONSerialization.jsonObject(with: Data(output.text.utf8))) as? [String: Any]
                    let known = ["requests", "spawn", "check", "follow", "cancel", "action", "quotes", "report",
                                 "handle", "input", "op", "column", "operations", "args", "steps"]
                    let shape = known.filter { keys?[$0] != nil }.joined(separator: ",")
                    let reads = try? Self.reads(keys?["requests"])
                    let action = (keys?["action"] as? String).map {
                        ["answer", "lookup", "spawn", "read_operation", "search", "load_skill",
                         "read", "ask", "stop", "continue"].contains($0) ? $0 : "<other>"
                    }
                    let shapeOnly = role == "lookup" && team
                        ? Shape(output.text, object: keys, rules: rules) : nil
                    if let shapeOnly, let bytes = try? JSONEncoder().encode(shapeOnly) {
                        FileHandle.standardError.write(Data("Synthetic proposal shape ".utf8) + bytes + Data([10]))
                    }
                    frames.withLock {
                        $0[index].result = shape.isEmpty ? "other" : shape
                        $0[index].action = action
                        $0[index].reads = reads
                        $0[index].replyBytes = output.text.utf8.count
                        $0[index].proposal = shapeOnly
                    }
                    return output
                } catch {
                    frames.withLock { $0[index].result = ComponentCallMeter.classify(error) }
                    throw error
                }
            }
            let client = ModelClient(exchange: { _ in throw ModelExecutionError.unavailable },
                exchangeLines: { _, _ in throw ModelExecutionError.unavailable },
                localGenerate: options.inspect ? inspect : nil)
            let gateway = ModelGateway(host: f.service.host, store: store, chatGPT: f.service.chatGPT,
                                       localModels: library, client: client)
            let audit = Capture()
            audit.data.withLock { $0.continuingTeam = pin.continuingTeam }
            var monitoring = f.registry
            monitoring.onOperation = { op in
                guard op.scope.run == task && op.scope.device == sender && op.scope.attempt == pin.attemptID else { return }
                let selected = op.target.flatMap { documents.firstIndex(of: $0) }.map { $0 + 1 }
                let table = op.target.flatMap { admitted[$0]?.rawValue }
                audit.data.withLock {
                    $0.operations.append(Operation(operationID: op.id, callID: ModelGateway.currentCallID,
                        action: op.action, result: op.outcome.rawValue, selected: selected, table: table))
                }
            }
            let registry = monitoring
            let runtime = AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
                                       registry: registry, useLoop: true, web: Offline(), terminal: Offline())
            let timeline = Mutex<[Timing]>([])
            let mark: @Sendable (String, Int?) -> Void = { label, count in
                let ms = Int((start.duration(to: .now) / .milliseconds(1)).rounded())
                timeline.withLock { $0.append(Timing(callID: ModelGateway.currentCallID, ms: ms, milestone: label, tokens: count)) }
            }
            let status = try await MLXCompetitionEvent.$report.withValue({ event in
                switch event {
                case .queued(let window): mark("queued", window)
                case .acquired: mark("acquired", nil)
                case .loaded: mark("loaded", nil)
                case .prefill(let tokens): mark("prefill", tokens)
                case .visible: mark("first-visible", nil)
                case .completion(_, let count, let cancelled): mark(cancelled ? "cancelled" : "completed", count)
                default: break
                }
            }) {
                try await Self.dispatch(task: task, trial: trial, tables: admitted, audit: audit, mark: mark) {
                    if options.variant == "documents-stage" || inputOnly {
                        return try await Self.isolatedStage(claim, gateway: gateway, registry: registry,
                            documents: documents, inputOnly: inputOnly ? audit : nil,
                            compare: options.compareDecoding ? trial : nil)
                    }
                    return await runtime.run()
                }
            }
            let elapsed = Int((start.duration(to: .now) / .milliseconds(1)).rounded())
            let end = await store.snapshot()
            try end.validateSubagentCalls()
            let progress = try await f.service.taskProgress(task, after: 0, deviceID: sender)
            let workers = progress.summary?.subagents ?? []
            try #require(workers.allSatisfy { $0.local && $0.sentToCloud != true })
            let captured = audit.data.withLock { $0 }
            if inputOnly {
                try #require(captured.preview != nil && captured.frames.isEmpty && captured.rows.isEmpty)
                try #require(workers.isEmpty && !end.context.calls.values.contains { $0.taskID == task })
            }
            for check in captured.validation {
                try #require(workers.contains { $0.id == check.workerID && $0.ordinal == check.ordinal &&
                                               $0.round >= check.round })
            }
            let booked = end.context.calls.filter { $0.value.taskID == task && $0.value.dispatchedAt != nil }
            let dispatchIDs = captured.frames.map(\.id).filter { booked[$0] != nil }
            try #require(!captured.irregular && dispatchIDs.count == booked.count && Set(dispatchIDs) == Set(booked.keys))
            let entries = dispatchIDs.compactMap { booked[$0] }
            let calls = try zip(dispatchIDs, entries).map { id, entry in
                try #require(entry.modelID == model.id && entry.attemptID == claim.owner.attemptID &&
                    (entry.networkBytes ?? 0) == 0)
                let worker = entry.subagent?.id.flatMap { id in workers.first { $0.id == id }?.ordinal }
                try #require(entry.subagent?.id == nil || worker != nil)
                if let frame = captured.frames.first(where: { $0.id == id }), frame.hostCheck != nil {
                    try #require(frame.hostWorker == worker && frame.hostRound == entry.subagent?.round)
                    if frame.blocks.contains(where: { $0.original != nil }) {
                        try #require((frame.hostCheck == "accepted") == (frame.reportCheck == "valid"))
                    }
                }
                if let assignment = entry.subagent {
                    let expected = try assignment.seal(id: id, record: entry, pin: pin)
                    try #require(expected == entry.subagentSeal)
                }
                return Call(id: id, purpose: entry.purpose.rawValue, worker: worker, round: entry.subagent?.round,
                    received: entry.receivedAt != nil, boundReport: entry.teamResultDigest != nil,
                    networkBytes: entry.networkBytes, input: entry.inputTokens, output: entry.outputTokens)
            }
            let receipts = try captured.rows.map { call, receipt, row in
                let key = try #require(row["actionKey"]?.stringValue)
                let expected = try OperationGateway.operationID(TaskBasis.fingerprint([task.uuidString, key, "preview"]))
                try #require(expected == receipt && row["source"] == .string("agent"))
                if let call {
                    try #require(booked[call]?.purpose == .lookup && booked[call]?.receivedAt != nil)
                }
                let id = try #require(row["binding"]?.uuid)
                let table = try #require(admitted[id])
                let preview = try #require(row["preview"]?.stringValue)
                try #require(row["resultDigest"] == .string(LocalImport.digest(Data(preview.utf8))))
                try #require(row["status"] == .string("excerpt"))
                let bytes = Data(preview.utf8)
                let details = try ComponentJSONDocument.decode(bytes, path: "receipt")
                let source = try #require(sources.first { $0.connector == id && $0.package == table })
                let dataset = try #require(initial.components.datasets[source.dataset])
                let page = try Receipt.Projection(bytes, details, revision: dataset.revision)
                if pin.basis?.defaultTools == true {
                    try #require(row["previewDataset"]?.uuid == source.dataset &&
                                 row["previewRevision"]?.intValue == dataset.revision)
                }
                let fields = Set(page.items.flatMap { Array(($0.objectValue ?? [:]).keys) })
                // Projected cells may match several rows. Never manufacture
                // a unique identity for a repeated field such as "open".
                let actualRows = try #require(dataset.records[table.rawValue])
                let matches = try page.items.map { item in
                    let cells = try #require(item.objectValue)
                    try #require(!cells.isEmpty)
                    return actualRows.enumerated().compactMap { i, row in
                        cells.allSatisfy { row[$0.key] == $0.value } ? i + 1 : nil
                    }
                }
                let replies = captured.frames.filter { frame in
                    booked[frame.id]?.purpose == .reply && frame.blocks.contains { $0.receipt == receipt }
                }.map(\.id)
                let trace = end.context.traces[task]?.sources.contains {
                    $0.location.id == id && $0.location.position == "operation/list/\(dataset.revision)/\(LocalImport.digest(Data(preview.utf8)))"
                } ?? false
                let title = details["applied"]?["titleEquals"]?.stringValue
                let field = table == .tasks ? "status" : "body"
                let target = table == .tasks ? "Cedar" : "Lake"
                let expectedRows = actualRows.filter { $0["title"] == .string(target) }
                let value = expectedRows.first?[field]
                let exact = expectedRows.count == 1 && value != nil && title == target && page.total == 1 &&
                    !page.partial && fields == [field] && page.items.count == 1 && page.items[0][field] == value
                let positions = call.flatMap { captured.proposals[$0] }?.filter { $0.value == key }.keys.sorted() ?? []
                return Receipt(id: receipt, callID: call, requestPositions: positions, replyCalls: replies, trace: trace,
                    table: table.rawValue, rows: page.items.count, total: page.total,
                    partial: page.partial, offset: page.offset,
                    titleEquals: title.flatMap { table.titles.contains($0) ? $0 : "other" },
                    limit: details["applied"]?["limit"]?.intValue, expectedCell: exact,
                    matchingRows: matches, fields: fields.sorted(), markers: Self.markers(preview),
                    countOnly: page.countOnly, composeStep: page.step, composePage: page.page)
            }
            for source in sources {
                let original = try #require(initial.components.datasets[source.dataset])
                let current = try #require(end.components.datasets[source.dataset])
                try #require(current.revision == original.revision && current.records == original.records)
            }
            if !team { try #require(workers.isEmpty && entries.allSatisfy { $0.subagent == nil }) }
            if trial == .restricted { try #require(receipts.isEmpty) }
            func visible(_ device: UUID, negotiated: Bool) throws -> (answer: String?, noWorkers: Bool?, view: Delivery.View) {
                let transmitted = ChatProjection.$enabled.withValue(negotiated) {
                    ChatProjection.$turnEnabled.withValue(negotiated) { end.chatState(for: device) }
                }
                let encoded = try AppJSON.encoder().encode(transmitted)
                let receiver = AppJSON.decoder()
                if negotiated { receiver.userInfo[.negotiatedChatTurn] = true }
                else { receiver.userInfo[.legacyChatProjection] = true }
                let view = try receiver.decode(AppState.self, from: encoded)
                let chat = try #require(view.chats.first { $0.id == f.chat.id })
                try #require(chat.messages.filter { $0.role == .user }.map(\.text) == [trial.question])
                let summary = try #require(transmitted.tasks.first { $0.id == task })
                let decoded = try #require(view.tasks.first { $0.id == task })
                try #require(decoded.id == task && decoded.chatID == chat.id && decoded.status == status)
                try #require(decoded.noSubtasksDispatched == summary.noSubtasksDispatched)
                let message = chat.messages.last { $0.role == .assistant }
                if !negotiated {
                    try #require(decoded.noSubtasksDispatched == nil && message?.turnIdentity == nil)
                    try #require(!String(decoding: encoded, as: UTF8.self).contains("noSubtasksDispatched"))
                } else if status == .completed {
                    let turn = try #require(message?.turnIdentity)
                    try #require(turn == pin.turnIdentity && turn.attemptID == claim.owner.attemptID)
                    try #require(turn.workspaceID == end.workspaceID && turn.chatID == chat.id)
                    try #require(turn.taskID == task && turn.originMessageID == pin.origin)
                    try #require(decoded.noSubtasksDispatched == end.confirmedNoSubtasksDispatched(task))
                }
                if decoded.noSubtasksDispatched == true {
                    try #require(team && status == .completed && decoded.inputMessageID == pin.origin)
                    try #require(message?.id == task && entries.allSatisfy { $0.subagent == nil })
                    try #require(end.confirmedNoSubtasksDispatched(task) == true)
                }
                let wire = transmitted.chats.first { $0.id == f.chat.id }?.messages.last { $0.role == .assistant }
                return (message?.text, decoded.noSubtasksDispatched,
                        Delivery.View(wire: wire, decoded: message, task: task))
            }
            let previousOwner = try visible(f.owner, negotiated: false)
            let previousPeer = try visible(f.peer, negotiated: false)
            let owner = try visible(f.owner, negotiated: true)
            let other = try visible(f.peer, negotiated: true)
            try #require(owner.answer == previousOwner.answer && other.answer == previousPeer.answer)
            try #require(owner.answer == other.answer && (status != .completed || owner.answer != nil))
            try #require(owner.noWorkers == other.noWorkers)
            let both: Bool? = owner.noWorkers == true && other.noWorkers == true ? true : nil
            let delivery = Delivery(owner: owner.view, peer: other.view,
                                    legacyOwner: previousOwner.view, legacyPeer: previousPeer.view)
            return Report(trial: trial, peer: options.peer, model: model.model, window: snapshot.window,
                policy: pin.basis?.selectionPolicy, defaultTools: pin.basis?.defaultTools == true,
                continuingTeam: pin.continuingTeam, listAccess: admitted.values.map(\.rawValue).sorted(),
                status: status, calls: calls, timeline: timeline.withLock { $0 },
                progress: progress.events.map { $0.phase.rawValue + ($0.reason.map { "/" + $0.rawValue } ?? "") },
                workers: workers.map(Worker.init),
                preview: captured.preview, decoding: captured.decoding,
                workerCallIDs: calls.filter { $0.worker != nil }.map(\.id),
                validation: captured.validation,
                originalOrder: reverse ? [2, 1] : documents.indices.map { $0 + 1 },
                receipts: receipts, elapsedMS: elapsed, answer: owner.answer,
                noSubtasksDispatched: both, negotiated: true,
                inspected: options.inspect ? frames.withLock { $0 } : nil, audit: captured.frames, variant: options.variant,
                operations: captured.operations, delivery: delivery)
        }
        try JSONEncoder().encode(report).write(to: root.appending(path: "report.json"), options: .withoutOverwriting)
    }
}
#endif
