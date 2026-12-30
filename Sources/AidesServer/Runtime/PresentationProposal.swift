import AidesCore
import AidesExecution
import Foundation

/// A per-reply syntax negotiation, never a grant. The header has no meaning
/// outside the current final model call. Never store it in history or a trace.
struct PresentationOffer: Sendable {
    fileprivate static let marker = PresentationHeader.marker
    fileprivate static let inline: Set<String> = ["markdown", "code", "math", "mermaid"]
    fileprivate static let referenced: Set<String> = ["citation", "file", "gallery", "component", "weeklyReport"]
    fileprivate static let structured: Set<String> = ["chart", "table", "canvas"]

    let kinds: Set<String>
    let sources: Set<String>
    let chinese: Bool
    let projectDrafts: Bool
    /// Source-free optional display neither pre-fills nor replaces ordinary text.
    var allowsTextPreview: Bool { sources.isEmpty && kinds.contains("chart") && kinds.contains("canvas") }
    private let token = PresentationHeader()
    var header: String { token.line }
    var creationHeader: PresentationHeader? {
        kinds == ["markdown", "canvas"] ? token : nil
    }

    init(kinds: Set<String>, sources: Set<String> = [], chinese: Bool = false,
         projectDrafts: Bool = false) {
        self.projectDrafts = projectDrafts && kinds.contains("code") && sources.isEmpty
        let tokens = sources.filter { token in
            (1...64).contains(token.utf8.count) && token.utf8.allSatisfy(Self.tokenByte)
        }
        self.sources = Set(tokens.sorted().prefix(MessagePresentationLimits.maxBlocks))
        let available = Self.inline.union(Self.structured).union(self.sources.isEmpty ? [] : Self.referenced)
        self.kinds = kinds.intersection(self.sources.isEmpty ? available : available.union(["sum"]))
        self.chinese = chinese
    }

    // Only a validated all-code proposal can label a block as a candidate.
    // These presentation IDs never designate a destination or an operation.
    fileprivate func blockID(_ index: Int, draft: Bool) -> String {
        draft ? "draft.\(index)" : "b\(index)"
    }

    fileprivate static func tokenByte(_ byte: UInt8) -> Bool {
        (65...90).contains(byte) || (97...122).contains(byte) || (48...57).contains(byte) || byte == 45 || byte == 95
    }

    fileprivate var canvasDraft: Bool { kinds == ["canvas"] && sources.isEmpty }

    var instruction: String {
        guard !kinds.isEmpty else { return "" }
        if allowsTextPreview {
            let drafts = projectDrafts
                ? " For complete proposed file contents only, add fileDrafts:true at top level and use only code blocks, one per file in order, preserving newlines. No paths or operations."
                : ""
            return """
            Answer normally in plain text or Markdown. Only for requested interactive or rich display, use this exact first line then one JSON object:
            \(header)
            {"summary":"Short answer","blocks":[{"kind":"…","fallback":"Plain description","payload":{}}]}
            No source, tools, block IDs or action claims. Use text instead of payload for markdown, math, mermaid or code.\(drafts)
            For supplied numbers or examples only: table payload has columns and rows; chart has kind, title, sample:true and points [{label,y}]. Never invent measurements.
            For an example canvas: payload has version:1, title, purpose, summary, interaction, controls [{id,kind,label}], initialState, script. Initialize each control. JS body (input,state,event) returns {state}. No network, external resources or host APIs.
            """
        }
        if projectDrafts {
            return """
            Draft complete file contents for display only. No files are selected, read or changed. \
            Use only requirements and public examples given by the user. If information is missing, ask in plain text. \
            Otherwise return this exact first line, followed by one JSON object without fences:
            \(header)
            {"summary":"Two proposed drafts for review.","blocks":[{"kind":"code","text":"First draft\\n"},{"kind":"code","text":"Second draft\\n"}]}
            Use one code block per requested file, in order, with its complete text including exact newlines. \
            Use a short plain summary in the user's language. No paths, IDs, commands, actions, approvals or status claims. \
            At most 16 drafts, 64 KiB per draft and 128 KiB for the entire response.
            """
        }
        if canvasDraft {
            return """
            Return the exact first line below, then one JSON object with one complete canvas and no source, block ID or artifact ID:
            \(header)
            {"summary":"\(CanvasAuthoringGuidance.revisionSummary)","blocks":[{"kind":"canvas","fallback":"Double a number","payload":\(CanvasAuthoringGuidance.examplePayload)}]}
            Use plain text for summary and fallback in the user's language. No fences, paths, tools or approvals.
            """
        }
        var lines = [
            "For rich display only, return this exact first line, then one JSON object without fences:",
            header,
            #"{"summary":"Short plain answer","blocks":[{"kind":"markdown","text":"Answer"}]}"#,
            "Use only " + kinds.sorted().joined(separator: ", ") + ". Limit 64 blocks, 128 KiB total. Use a plain fallback per block, optional for text blocks."
        ]
        let textKinds = kinds.intersection(Self.inline)
        if !textKinds.isEmpty {
            lines.append("Use text for " + textKinds.sorted().joined(separator: ", ") + ".")
        }
        if kinds.contains("code") { lines.append("Code may include payload.language.") }
        let objectKinds = kinds.intersection(Self.structured)
        if !objectKinds.isEmpty {
            lines.append("Use an object payload for " + objectKinds.sorted().joined(separator: ", ") + ".")
        }
        if !sources.isEmpty {
            let references = kinds.intersection(Self.referenced)
            if !references.isEmpty {
                lines.append("For " + references.sorted().joined(separator: ", ") + " use source and fallback, no payload.")
            }
            if kinds.contains("table") {
                lines.append("For a source table supply only kind, source and fallback. Never send its rows or totals.")
            }
            if kinds.contains("chart") {
                lines.append("Use a source token and chart payload.kind. Use column names for xLabel/yLabel where applicable. Never supply points or calculated values.")
            }
            if kinds.contains("file") { lines.append("A file proposes an in-chat CSV from a complete selected table. It never saves to disk.") }
            if kinds.contains("sum") {
                lines.append("Only for a complete selected CSV: request a checked sum with kind sum, source, fallback and payload {\"column\":\"exact header\"}, or a downloadable reading-week report with kind weeklyReport, source and fallback. No totals, rows, paths or success claims.")
            }
            if kinds.contains("canvas") { lines.append("For canvas a source token is required.") }
            lines.append("Allowed source tokens: " + sources.sorted().joined(separator: ", ") + ".")
        }
        lines.append("No block IDs, tokens in prose, paths, approvals or action claims. If unsure or asked for source code, answer in ordinary Markdown.")
        return lines.joined(separator: "\n")
    }
}

/// Keep only a suffix that might start the reserved marker. This also handles
/// providers that send a preamble, a byte-sized delta or several lines at once.
struct PresentationStreamFilter: Sendable {
    private var pending = ""
    private var withheld = false
    private var started = false

    mutating func append(_ delta: String) -> String {
        guard !withheld, !delta.isEmpty else { return "" }
        let marker = PresentationOffer.marker
        let text = pending.isEmpty ? delta : pending + delta
        pending = ""
        if !started {
            if PresentationProposal.isBareDisplay(text) {
                withheld = true
                return ""
            }
            let start = text.first { !$0.isWhitespace }
            if start == "{", text.utf8.count < 32 {
                pending = text
                return ""
            }
            started = start != nil
        }
        if let match = text.range(of: marker, options: [.literal, .caseInsensitive]) {
            withheld = true
            return String(text[..<match.lowerBound])
        }
        // Match on UTF-8 so a split before a combining mark does not erase
        // adjacent user-visible Unicode. Every possible suffix is ASCII.
        let bytes = text.utf8
        let tail = bytes.suffix(marker.utf8.count - 1)
        for start in tail.indices where tail[start] == 65 || tail[start] == 97 {
            let suffix = tail[start...]
            guard suffix.allSatisfy({ $0 < 128 }) else { continue }
            let candidate = String(decoding: suffix, as: UTF8.self)
            guard marker.hasPrefix(candidate.uppercased()) else { continue }
            pending = candidate
            return String(decoding: bytes[..<start], as: UTF8.self)
        }
        return text
    }
}

/// In-memory, untrusted model suggestions. Only literal text blocks are
/// self-contained. All other payloads require a separate host resolver.
struct PresentationProposal: Sendable {
    struct Block: Sendable {
        let id: String
        let kind: String
        let fallback: String
        var text: String?
        var payload: ComponentJSON?
        var source: String?
    }

    let text: String
    let blocks: [Block]

    // A readable error is never a provider's plain-text answer. Only a real
    // plain reply is eligible for independent host-side attachment projection.
    let isPlainAnswer: Bool

    private init(text: String, blocks: [Block] = [], isPlainAnswer: Bool = false) {
        self.text = text
        self.blocks = blocks
        self.isPlainAnswer = isPlainAnswer
    }

    private static func resemblesUnframedProposal(_ answer: String) -> Bool {
        // The transport may report success even when the final token cuts
        // through the header, the first key, or an escaped JSON fragment.
        // Neither the brand name nor ordinary product names are reserved.
        if answer.matches(of: /(?i)AIDES-[a-z-]*/).contains(where: {
            PresentationOffer.marker.hasPrefix($0.output.uppercased())
        }) { return true }
        // Inspect complete objects, including fenced examples, only to
        // withhold protocol data. Never render the decoded value.
        if answer.contains("{") {
            var candidate = answer.trimmingCharacters(in: .whitespacesAndNewlines)[...]
            let fence = String(candidate.prefix(3))
            if (fence == "```" || fence == "~~~"), candidate.hasSuffix(fence),
               let newline = candidate.firstIndex(where: \.isNewline) {
                candidate = candidate[newline...].dropLast(3).drop(while: \.isWhitespace)
            }
            // The strict decoder requires an object root. An array needs
            // one inspection-only wrapper and one extra nesting level.
            let array = candidate.first == "["
            let bytes = array ? Data("{\"items\":\(candidate)}".utf8) : Data(candidate.utf8)
            if let data = try? ComponentJSONDocument.decode(
                bytes, path: "text", maxDepth: MessagePresentationLimits.maxDepth + (array ? 1 : 0)
            ) {
                return containsDisplayData(data, inspectStrings: true)
            }
        }
        return containsDisplayFragment(answer)
    }

    private static func containsDisplayFragment(_ answer: String) -> Bool {
        // Outside complete JSON, protect incomplete keys and leaked display
        // fields, not every object literal in a code sample.
        return answer.range(
            of: #"(?i)\{\s*(?:\\?"[^"\r\n]*(?:"\s*)?)?$|"(?:blocks|summary|payload|initialState|script|fileDrafts|points)\\?"\s*:"#,
            options: .regularExpression
        ) != nil
    }

    private static func containsDisplayData(_ value: ComponentJSON, inspectStrings: Bool) -> Bool {
        switch value {
        case .object(let fields):
            let keys = Set(fields.keys.map { $0.lowercased() })
            if keys.contains("kind"), !keys.isDisjoint(with: ["source", "points", "fallback"]) { return true }
            for (key, member) in fields {
                switch key.lowercased() {
                case "blocks" where member.arrayValue != nil,
                     "initialstate" where member.objectValue != nil || member.arrayValue != nil,
                     "filedrafts" where member.boolValue != nil,
                     "payload" where keys.contains("kind") && member.objectValue != nil:
                    return true
                case "script":
                    // A script-only fragment, canvas fields or executable
                    // syntax. A label in an unrelated record is ordinary data.
                    if let body = member.stringValue,
                       keys.count == 1 || !keys.isDisjoint(with: ["initialstate", "controls", "interaction"]) ||
                       body.contains(where: { "{}();=`".contains($0) }) { return true }
                default: break
                }
                if containsDisplayData(member, inspectStrings: inspectStrings) { return true }
            }
            return false
        case .array(let items): return items.contains { containsDisplayData($0, inspectStrings: inspectStrings) }
        case .string(let text) where inspectStrings && text.contains("{"):
            // Apply the same shape check to a quoted object, at most once.
            guard let object = try? ComponentJSONDocument.decode(
                Data(text.utf8), path: "text", maxDepth: MessagePresentationLimits.maxDepth
            ) else { return containsDisplayFragment(text) }
            return containsDisplayData(object, inspectStrings: false)
        default: return false
        }
    }

    fileprivate static func isBareDisplay(_ text: String) -> Bool {
        let line = text.drop(while: { $0.isWhitespace })
        return line.first == "{" && line.prefix(128).range(
            of: #"(?i)^\{\s*"(summary|blocks|initialState|script|payload)"\s*:"#,
            options: .regularExpression) != nil
    }

    static func parse(_ answer: String, offer: PresentationOffer?) -> Self {
        let invalid = Self(text: offer?.chinese == true
                           ? "无法显示这份回答。请重试或要求纯文字回答。"
                           : "This response could not be displayed. Try again or ask for plain text.")
        // Limit the candidate before inspecting nested data or tokenizing
        // prose. Ordinary replies have their own provider limits.
        if offer != nil, answer.utf8.count > MessagePresentationLimits.maxBytes { return invalid }
        let marker = PresentationOffer.marker
        guard answer.range(of: marker, options: .caseInsensitive) != nil else {
            // Some providers omit the negotiated first line. Never try to
            // repair a missing token by activating a bare object or code fence.
            guard let offer else { return Self(text: answer, isPlainAnswer: true) }
            guard !offer.containsNonce(answer), !resemblesUnframedProposal(answer) else { return invalid }
            // Plain text cannot bind a source or create a block. A token
            // shaped like a citation may itself be a literal in the answer.
            if offer.kinds.contains("canvas"), offer.hasInternalText(answer) ||
                CanvasAuthoringGuidance.echoesExample(summary: answer, scripts: [], revision: offer.canvasDraft) {
                return invalid
            }
            guard !answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return invalid }
            return Self(text: answer, isPlainAnswer: true)
        }
        guard let offer, !offer.kinds.isEmpty else { return invalid }
        let response = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let delimiter = response.firstIndex(where: { $0 == "\n" || $0 == "\r\n" }),
              response[..<delimiter] == offer.header else { return invalid }
        let body = response[response.index(after: delimiter)...]
        guard let document = try? ComponentJSONDocument.decode(
            Data(body.utf8), path: "presentation", maxDepth: MessagePresentationLimits.maxDepth
        ), let fields = document.objectValue,
              let summary = offer.plain(fields["summary"]),
              let items = fields["blocks"]?.arrayValue,
              (1...MessagePresentationLimits.maxBlocks).contains(items.count) else { return invalid }

        let drafts = offer.projectDrafts && (offer.kinds == ["code"] || fields["fileDrafts"] == .bool(true))
        guard fields.count == 2 || (drafts && fields.count == 3 && fields["fileDrafts"] == .bool(true)) else {
            return invalid
        }
        if offer.kinds.contains("canvas"), CanvasAuthoringGuidance.echoesExample(
            summary: summary,
            scripts: items.compactMap { $0["payload"]?["script"]?.stringValue },
            revision: offer.canvasDraft
        ) { return invalid }
        let blocks = items.enumerated().map { offset, item in
            offer.block(item, id: offer.blockID(offset + 1, draft: drafts))
        }
        if drafts, blocks.count > 16 || blocks.contains(where: { $0.kind != "code" }) { return invalid }
        if offer.canvasDraft, blocks.count != 1 || blocks.first?.kind != "canvas" { return invalid }
        return Self(text: summary, blocks: blocks)
    }

    /// The supplied resolver may only project already verified evidence or
    /// prepare a validated artifact. Do not execute operations while rendering.
    func materialize(_ resolve: (Block) -> MessageBlock? = { _ in nil }) -> MessagePresentation? {
        guard !blocks.isEmpty else { return nil }
        let result = blocks.map { block -> MessageBlock in
            if PresentationOffer.inline.contains(block.kind) {
                return MessageBlock(id: block.id, kind: block.kind, fallback: block.fallback,
                                    text: block.text, payload: block.payload)
            }
            if block.kind != "fallback", let verified = resolve(block) {
                if block.kind == "sum", let key = block.source, verified.kind == "markdown",
                   verified.id.hasPrefix("src1:\(key):"), verified.id.hasSuffix(":\(block.id)") { return verified }
                if block.kind == "weeklyReport", verified.kind == "file", verified.id == "weekly-report",
                   verified.artifact != nil { return verified }
                if verified.id == block.id, verified.kind == block.kind { return verified }
            }
            return MessageBlock(id: block.id, kind: "fallback", fallback: block.fallback)
        }
        return MessagePresentation(blocks: result).validated
    }
}

private extension PresentationOffer {
    func containsNonce(_ value: String) -> Bool {
        value.range(of: token.nonce, options: .caseInsensitive) != nil
    }

    // An edit includes exactly one inert reference, not an authorized
    // source. Its token still must not enter the new work or its fallback.
    var reservedTokens: Set<String> { canvasDraft ? ["R1"] : sources }

    func hasInternalText(_ value: ComponentJSON) -> Bool {
        switch value {
        case .string(let text): return hasInternalText(text)
        case .object(let fields): return fields.contains { hasInternalText($0.key) || hasInternalText($0.value) }
        case .array(let values): return values.contains(where: hasInternalText)
        default: return false
        }
    }

    func hasInternalText(_ value: String) -> Bool {
        if value.contains(Self.marker) || containsNonce(value) { return true }
        let tokens = reservedTokens
        guard !tokens.isEmpty else { return false }
        return value.utf8.split(whereSeparator: { !Self.tokenByte($0) }).contains {
            tokens.contains(String(decoding: $0, as: UTF8.self))
        }
    }

    /// Never derive the fallback from scripts, source handles or structured
    /// fields. Constrain prose separately from code that the user requested.
    func plain(_ value: ComponentJSON?) -> String? {
        guard let text = value?.stringValue, text.utf8.count <= 4_096,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !hasInternalText(text),
              !text.unicodeScalars.contains(where: { $0.value < 32 && $0 != "\n" }),
              text.range(of: #"(?i)\x60\x60\x60|~~~|[{}]|<[/!a-z]|\b(?:file|data|javascript):|/(?:users|home|private|tmp|etc|var|volumes)/|(?:^|\s)(?:~?/[^/\s]|[a-z]:\\)"#,
                         options: .regularExpression) == nil else { return nil }
        return text
    }

    func block(_ item: ComponentJSON, id: String) -> PresentationProposal.Block {
        let fallback = plain(item["fallback"])
        let unavailable = chinese ? "此内容暂时无法显示。" : "This content is unavailable."
        // A rejected reference must not leave invented measurements or
        // filenames behind as if the host itself had verified them.
        let safe = item["source"] == nil ? fallback : nil
        let rejected = PresentationProposal.Block(id: id, kind: "fallback", fallback: safe ?? unavailable)
        guard let fields = item.objectValue, let kind = fields["kind"]?.stringValue,
              kinds.contains(kind), fields["fallback"] == nil || fallback != nil else { return rejected }
        let keys = Set(fields.keys)
        let payload = fields["payload"]
        if let payload, hasInternalText(payload) { return rejected }
        let source = fields["source"]?.stringValue
        if fields["source"] != nil {
            guard let source, sources.contains(source) else { return rejected }
        }

        if Self.inline.contains(kind) {
            guard keys.isSubset(of: ["kind", "text", "fallback", "payload"]),
                  let text = fields["text"]?.stringValue,
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !hasInternalText(text) else { return rejected }
            if let payload {
                guard kind == "code", payload.objectValue?.count == 1,
                      let language = payload["language"]?.stringValue,
                      (1...32).contains(language.utf8.count),
                      language.utf8.allSatisfy({ Self.tokenByte($0) || [35, 43, 46].contains($0) }) else { return rejected }
            }
            let prose = kind == "markdown" ? plain(fields["text"]) : nil
            return .init(id: id, kind: kind, fallback: fallback ?? prose ?? unavailable,
                         text: text, payload: payload)
        }
        guard let fallback else { return rejected }
        if kind == "sum" {
            guard keys == ["kind", "source", "fallback", "payload"], source != nil,
                  payload?.objectValue?.count == 1, payload?["column"]?.stringValue != nil else { return rejected }
            return .init(id: id, kind: kind, fallback: unavailable, payload: payload, source: source)
        }
        if Self.referenced.contains(kind) || (kind == "table" && source != nil) {
            guard keys == ["kind", "source", "fallback"], source != nil else { return rejected }
            return .init(id: id, kind: kind, fallback: unavailable, source: source)
        }
        guard Self.structured.contains(kind),
              keys.isSubset(of: ["kind", "fallback", "payload", "source"]),
              kind != "table" || source == nil,
              kind != "canvas" || sources.isEmpty || source != nil,
              payload?.objectValue != nil else { return rejected }
        return .init(id: id, kind: kind, fallback: source == nil ? fallback : unavailable,
                     payload: payload, source: source)
    }
}
