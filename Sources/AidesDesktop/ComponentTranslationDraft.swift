import AidesCore
import Foundation

/// Private to a single native form. Never attach source or results to the
/// declarative page state, a reference, a dataset, or a conversation.
struct TranslationSegment: Identifiable, Equatable {
    let id: String
    let source: String
    var cell: [Int]? = nil
    var page: Int? = nil

    static func lines(_ body: String, page: Int? = nil) -> [Self] {
        var result = [Self]()
        let text = body.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let prefix = page.map { "p\($0)." } ?? "t"
        var fence: String?
        for (i, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            let start = line.drop(while: { $0 == " " || $0 == "\t" })
            if let marker = ["~~~","```"].first(where: { start.hasPrefix($0) }) {
                if fence == nil { fence = marker } else if fence == marker { fence = nil }
            } else if fence == nil, !String(line).trimmed.isEmpty {
                result.append(.init(id: prefix + String(i), source: String(line), page: page))
            }
        }
        return result
    }

    static func inspect(_ result: ComponentJSON, format: String, pages: [Int] = []) throws -> [Self] {
        let invalid = ServerError.invalidResponse
        switch format {
        case "text":
            guard let text = result["text"]?.stringValue else { throw invalid }
            return lines(text)
        case "pdf":
            guard result.flag("canCopy"), !pages.isEmpty,
                  result.items("pages").map({ $0["page"]?.intValue }) == pages.map(Optional.some) else { throw invalid }
            return try result.items("pages").flatMap { row in
                guard let text = row["text"]?.stringValue else { throw invalid }
                return lines(text, page: row["page"]?.intValue)
            }
        case "docx":
            guard let paragraphs = result["paragraphs"]?.arrayValue,
                  let tables = result["tables"]?.arrayValue else { throw invalid }
            var units = [Self]()
            for (i, row) in paragraphs.enumerated() {
                guard row.text("anchor") == "p\(i)", let text = row["text"]?.stringValue else { throw invalid }
                if !text.trimmed.isEmpty { units.append(.init(id:"p\(i)",source:text)) }
            }
            for (table, value) in tables.enumerated() {
                guard let rows = value["rows"]?.arrayValue else { throw invalid }
                for (r, row) in rows.enumerated() {
                    guard let cells = row.arrayValue else { throw invalid }
                    for (c, cell) in cells.enumerated() {
                        guard let text = cell.stringValue else { throw invalid }
                        if !text.trimmed.isEmpty {
                            units.append(.init(id:"c\(table).\(r).\(c)",source:text,cell:[table,r,c]))
                        }
                    }
                }
            }
            return units
        default: throw invalid
        }
    }
}

struct TranslationTerm: Identifiable {
    let id = UUID()
    var source = ""
    var target = ""
}

struct TranslationDraft {
    var model: UUID?
    var source = "auto"
    var target = ""
    var tone = "neutral"
    var limit = 1024
    var terms = [TranslationTerm]()
    var file: ComponentJSON?
    var pages = "1"
    var text = ""
    var segments = [TranslationSegment]()
    var selected = Set<String>()
    var selection: [TranslationSegment] { segments.filter { selected.contains($0.id) } }

    static func models(in app: AppState) -> [ModelProfile] {
        app.models.filter { ($0.kind.isLocal || $0.kind.needsAPIKey) && app.canUse($0, interactively:false) }
    }

    var format: String {
        let ext = ((file?.fieldName ?? "") as NSString).pathExtension.lowercased()
        return ext == "txt" ? "text" : ext
    }

    var pageNumbers: [Int]? {
        let fields = pages.split(separator:",",omittingEmptySubsequences:false)
        let values = fields.compactMap { Int(String($0).trimmed) }
        guard (1...100).contains(fields.count), Set(values).count == fields.count,
              values.allSatisfy({ (1...500).contains($0) }) else { return nil }
        return values
    }

    static func language(_ value: String) -> Bool {
        value.wholeMatch(of: /[a-z]{2,3}(-[A-Z][a-z]{3})?(-[A-Z]{2})?/) != nil &&
            Locale.LanguageCode.isoLanguageCodes.contains(.init(value.split(separator:"-").first.map(String.init) ?? ""))
    }

    func input(for units: [TranslationSegment], models: [ModelProfile]) -> ComponentJSON? {
        guard let chosen = models.first(where:{ $0.id == model }),
              source == "auto" || Self.language(source), Self.language(target),
              ["neutral","formal","casual"].contains(tone), (128...4096).contains(limit),
              terms.count <= 32, Set(terms.map(\.source)).count == terms.count,
              terms.flatMap({ [$0.source,$0.target] }).allSatisfy({
                  !$0.trimmed.isEmpty && $0.count <= 80 && $0.utf8.count <= 320 && !$0.contains(where:\.isNewline)
              }), (1...32).contains(units.count), Set(units.map(\.id)).count == units.count,
              units.allSatisfy({ !$0.source.contains(where:\.isNewline) && selected.contains($0.id) }),
              units.reduce(0,{ $0 + $1.source.utf8.count }) <= 12 << 10 else { return nil }
        var input: [String:ComponentJSON] = [
            "source":.string(source), "target":.string(target), "tone":.string(tone),
            "model":.string(chosen.id.uuidString), "destination":.string(chosen.kind.isLocal ? "local" : "cloud"),
            "maxOutputTokens":.number(Double(limit)), "selection":.array(units.map { .string($0.id) }),
            "glossary":.array(terms.map { .object(["source":.string($0.source),"target":.string($0.target)]) })
        ]
        if let file {
            guard file.text("kind") == "external", file.text("handle").utf8.count == 64,
                  ["pdf","text","docx"].contains(format) else { return nil }
            input["handle"] = file["handle"]
            input["format"] = .string(format)
        } else {
            // Leave blank lines in place so original IDs survive a partial retry.
            // Even the workspace host receives no unselected text.
            let lines = text.replacingOccurrences(of:"\r\n",with:"\n").replacingOccurrences(of:"\r",with:"\n")
                .split(separator:"\n",omittingEmptySubsequences:false)
            let ids = Set(units.map(\.id))
            let subset = lines.enumerated().map { ids.contains("t\($0.offset)") ? String($0.element) : "" }.joined(separator:"\n")
            guard subset.count <= 262_144, TranslationSegment.lines(subset) == units else { return nil }
            input["text"] = .string(subset)
        }
        return .object(input)
    }
}

struct TranslationResult {
    let units: [TranslationSegment]
    private(set) var detected = ""
    private(set) var failed = Set<String>()
    private(set) var usage = [(Int,Int)?]()
    var edits = [String:String]()
    var retry: [TranslationSegment] { units.filter { failed.contains($0.id) } }

    init(units: [TranslationSegment]) { self.units = units }

    mutating func merge(_ result: ComponentJSON, source: String, target: String) throws {
        let requested = usage.isEmpty ? units : retry
        let rows = result.items("items")
        let lang = result.text("source")
        guard !requested.isEmpty, TranslationDraft.language(lang), source == "auto" || source == lang,
              detected.isEmpty || detected == lang, result.text("target") == target,
              rows.map(\.fieldID) == requested.map(\.id),
              let input = result["inputTokens"]?.intValue, (0...131072).contains(input),
              let output = result["outputTokens"]?.intValue, (0...4096).contains(output),
              let reported = result["reported"]?.boolValue else { throw ServerError.invalidResponse }
        var merged = edits
        var missing = Set<String>()
        for (unit, row) in zip(requested,rows) {
            guard row.text("source") == unit.source, let value = row["text"]?.stringValue else {
                throw ServerError.invalidResponse
            }
            switch row.text("status") {
            case "failed" where value.isEmpty: missing.insert(unit.id)
            case "ok" where !value.trimmed.isEmpty: merged[unit.id] = value
            default: throw ServerError.invalidResponse
            }
        }
        edits = merged
        failed = missing
        detected = lang
        usage.append(reported ? (input,output) : nil)
    }

    var complete: Bool {
        !units.isEmpty && failed.isEmpty && units.allSatisfy { !(edits[$0.id] ?? "").trimmed.isEmpty }
    }

    /// No original document, hidden cells or external relationships are templates.
    /// Keep source coordinates for PDF and sparse tables. DOCX cells are a
    /// compact grid of the selected row/column coordinates, never their peers.
    var plain: String {
        units.compactMap { unit in
            edits[unit.id].map { (unit.page != nil || unit.cell != nil ? "[\(unit.id)] " : "") + $0 }
        }.joined(separator:"\n")
    }

    var blocks: [ComponentJSON] {
        var result = [ComponentJSON]()
        var tables = Set<Int>()
        for unit in units {
            if let index = unit.cell?.first {
                guard tables.insert(index).inserted else { continue }
                let cells = units.compactMap(\.cell).filter { $0[0] == index }
                let rows = Set(cells.map { $0[1] }).sorted()
                let columns = Set(cells.map { $0[2] }).sorted()
                let values: [ComponentJSON] = rows.map { r in
                    .array(columns.map { c in .string(edits["c\(index).\(r).\(c)"] ?? "") })
                }
                result.append(.object(["type":.string("table"),"rows":.array(values)]))
            } else if let value = edits[unit.id] {
                let label = unit.page == nil ? "" : "[\(unit.id)] "
                result.append(.object(["type":.string("paragraph"),"text":.string(label + value)]))
            }
        }
        return result
    }
}

/// Model choices never participate in a language-pack check or translation.
/// Keep the language pair together so validation and replies bind to the
/// same explicit selection, even if a field changes while awaiting a result.
struct TranslationLanguages: Equatable {
    enum Availability: String { case installed, supported, unsupported }
    let source: String
    let target: String

    init?(_ draft: TranslationDraft) {
        guard draft.source != draft.target, TranslationDraft.language(draft.source),
              TranslationDraft.language(draft.target) else { return nil }
        source = draft.source
        target = draft.target
    }

    var input: ComponentJSON { .object(["source": .string(source), "target": .string(target)]) }

    func request(_ draft: TranslationDraft) -> ComponentJSON? {
        let units = draft.selection
        guard Self(draft) == self, (1...32).contains(units.count),
              units.count == draft.selected.count,
              draft.file != nil || TranslationSegment.lines(draft.text) == draft.segments else { return nil }
        let text = units.map(\.source).joined(separator: "\n")
        guard text.utf8.count <= 12_288, !text.utf8.contains(0), !text.trimmed.isEmpty else { return nil }
        return input.updating("text", .string(text))
    }

    func status(_ reply: ComponentJSON) throws -> Availability {
        guard reply["source"] == input["source"], reply["target"] == input["target"],
              reply["engine"] == .string("apple"), let status = Availability(rawValue: reply.text("status"))
        else { throw ServerError.invalidResponse }
        return status
    }
}

extension TranslationResult {
    /// The framework translates one selection as a whole. It may change line
    /// breaks, so never infer a paragraph/translation mapping from its output.
    init(apple reply: ComponentJSON, languages: TranslationLanguages, draft: TranslationDraft) throws {
        guard try languages.status(reply) == .installed, let source = languages.request(draft)?["text"]?.stringValue,
              let text = reply["text"]?.stringValue, !text.trimmed.isEmpty, text.utf8.count <= 65_536
        else { throw ServerError.invalidResponse }
        let id = draft.selection.map(\.id).joined(separator: ", ")
        self.init(units: [.init(id: id, source: source)])
        detected = languages.source
        edits[id] = text
    }
}
