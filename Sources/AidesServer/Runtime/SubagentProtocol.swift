import AidesCore
import Foundation

/// Each channel has a separate grammar. Reports and coordination commands
/// never enter the ordinary operation interpreter.
enum SubagentProtocol {
    struct Invalid: Error {}

    static func object(_ text: String, unsignedIntegersOnly: Bool = false, byteLimit: Int = 4096) throws -> [String: CJ] {
        guard text.utf8.count <= byteLimit,
              let fields = try? ComponentJSONDocument.decode(Data(text.utf8), path: "agent", maxDepth: 6,
                                unsignedIntegersOnly: unsignedIntegersOnly).objectValue
        else { throw Invalid() }
        return fields
    }

    /// Check framing before either parser can collapse duplicate members.
    /// A structured request still needs the original per-channel checks.
    static func invalidChoiceEnvelope(_ text: String, documents: [String] = [], checkEach: Bool = false) -> Bool {
        guard text.utf8.count <= 4096,
              let fields = try? ComponentJSONDocument.decode(Data(text.utf8), path: "choice").objectValue
        else { return true }
        if checkEach, fields == ["action": .string(checkEachAction)] { return false }
        // A map of job objects is the wrong container for document
        // goals. No member is recovered as an assignment. Leave unknown
        // sources, mixed shapes and invalid goal text to strict rejection.
        if fields.count == 1, !documents.isEmpty, let entries = fields["spawn"]?.objectValue,
           !entries.isEmpty, entries.allSatisfy({ documents.contains($0.key) && $0.value.objectValue != nil }) {
            return true
        }
        return fields["action"] != nil && fields["requests"] == nil && fields["spawn"] == nil && fields["check"] == nil &&
            fields != ["action": .string("answer")]
    }

    private static func text(_ value: CJ?, bytes: Int = 360, local: Bool) throws -> String {
        guard let string = value?.stringValue, string.utf8.count <= bytes,
              !string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !string.utf8.contains(0) else { throw Invalid() }
        try CloudBoundary.validate(string, local: local)
        return string
    }

    /// Only a signed inline comparison can produce this assignment.
    static let sectionCheck = "Check your section against all shared requirements. Show relevant calculations and totals, cite its exact evidence and flag missing inputs. Do not take any action."

    /// Only the dedicated, argument-free check instruction owns this text.
    /// A custom goal with the same bytes remains model-authored.
    enum FixedGoal: String, Codable, Sendable {
        case checkDocument = "Check this document"
        case checkApprovedDocument = "Check this approved document"
    }

    struct Assignment: Sendable {
        let goal: String
        let read: Lookup?
        let source: String?
        var fixedGoal: FixedGoal?

        static func check(_ id: String, goal: FixedGoal) -> Self {
            Self(goal: goal.rawValue, read: nil, source: id, fixedGoal: goal)
        }
    }

    static let checkEachAction = "check_each_document"

    static func spawn(_ output: String, local: Bool, continuing: Bool = false,
                      documents: [String] = [], checkEach: Bool = false,
                      apiCheckEach: Bool = false) throws -> [Assignment]? {
        let fields = try object(output)
        // This action selects the entire displayed set. Never fill a missing
        // slot from the catalog, or infer the action from a partial proposal.
        if fields["action"] == .string(checkEachAction) {
            guard fields.count == 1, continuing, local ? checkEach : apiCheckEach, !documents.isEmpty,
                  documents == documents.indices.map({ "D\($0 + 1)" }) else { throw Invalid() }
            return documents.map { Assignment.check($0, goal: local ? .checkDocument : .checkApprovedDocument) }
        }
        // "check" explicitly requests the same single-source fact check
        // for each named document. No target or goal is taken from data.
        if let check = fields["check"] {
            guard local, continuing, fields.count == 1, let ids = check.arrayValue,
                  !ids.isEmpty, ids.count <= documents.count else { throw Invalid() }
            let menu = Set(documents)
            guard menu.count == documents.count else { throw Invalid() }
            var requested = Set<String>()
            for id in ids {
                guard let key = id.stringValue, key.wholeMatch(of: /D[1-9][0-9]*/) != nil,
                      menu.contains(key), requested.insert(key).inserted else { throw Invalid() }
            }
            // Use the published order even for a reversed or sparse subset.
            // Normal dispatch and restoration still validate every goal.
            return documents.filter(requested.contains).map { Assignment.check($0, goal: .checkDocument) }
        }
        guard let value = fields["spawn"] else { return nil }
        // This syntax belongs to the live, reviewed on-device document
        // menu. Decode the complete object before selecting any worker.
        // JSON member order cannot change a document's source ordinal.
        if let goals = value.objectValue {
            guard local, continuing, fields.count == 1, !goals.isEmpty,
                  goals.keys.allSatisfy({ documents.contains($0) && $0.wholeMatch(of: /D[1-9][0-9]*/) != nil }),
                  Set(documents).count == documents.count else { throw Invalid() }
            return try documents.filter { goals[$0] != nil }.map { key in
                Assignment(goal: try text(goals[key], local: true), read: nil, source: key)
            }
        }
        // Both formats have the same bounded, single JSON frame. Only the
        // original approval promised a fixed number of workers.
        guard fields.count == 1, let list = value.arrayValue, !list.isEmpty,
              continuing || list.count <= SubagentProgress.maximumCount
        else { throw Invalid() }
        // A model cannot round a fractional page boundary into an approved
        // integer. Leave unrelated fields and ordinary lookups untouched.
        guard (try? ComponentJSONDocument.decode(Data(output.utf8), path: "spawn", maxDepth: 6,
                                                  unsignedNumberKeys: ["limit", "offset"])) != nil
        else { throw Invalid() }
        return try list.map { item in
            guard let fields = item.objectValue else { throw Invalid() }
            let goal = try text(fields["goal"], local: local)
            if fields.count == 2, fields["source"] != nil {
                let source = try text(fields["source"], bytes: 16, local: local)
                guard source == "message" || source.wholeMatch(of: /D[1-9][0-9]*/) != nil else { throw Invalid() }
                return Assignment(goal: goal, read: nil, source: source)
            }
            guard fields.count == (fields["column"] == nil ? 3 : 4),
                  let input = fields["input"] else { throw Invalid() }
            let handle = try text(fields["handle"], bytes: 16, local: local)
            if !local { try CloudBoundary.validate(json(input)) }
            var parameters: [String: CJ] = ["op": .string("read_operation"), "handle": .string(handle), "input": input]
            if let column = fields["column"] {
                guard input["fields"] == nil else { throw Invalid() }
                parameters["column"] = .string(try text(column, bytes: 64, local: local))
            }
            let request = CJ.object(parameters)
            let data = try JSONEncoder.sortedComponent(CJ.object(["requests": .array([request])]))
            let read = try Lookup.parse(String(decoding: data, as: UTF8.self))
            guard let first = read.first else { throw Invalid() }
            return Assignment(goal: goal, read: first, source: nil)
        }
    }

    enum Instruction {
        case wait, review, answer, display
        case cancel([Int])
        case correct([Int])
        case follow([(Int, String)])
    }

    static func instruction(_ output: String, local: Bool, continuing: Bool = false,
                            documentDisplay: Bool = false) throws -> Instruction {
        // Validate before Double conversion can round an invalid ordinal into a valid one.
        let fields = try object(output, unsignedIntegersOnly: true)
        guard fields.count == 1 else { throw Invalid() }
        if local, continuing, documentDisplay, fields["action"] == .string("display") { return .display }
        if fields["action"] == .string("wait") { return .wait }
        if fields["action"] == .string("review") { return .review }
        if fields["action"] == .string("answer") { return .answer }
        var seen = Set<Int>()
        func id(_ value: CJ?) throws -> Int {
            // The coordinator resolves each positive ordinal against the
            // exact inbox it received, before applying any part of the set.
            guard let n = value?.intValue, n > 0, continuing || n <= SubagentProgress.maximumCount,
                  seen.insert(n).inserted else { throw Invalid() }
            return n
        }
        if let list = fields["cancel"]?.arrayValue, !list.isEmpty { return .cancel(try list.map { try id($0) }) }
        if continuing, let list = fields["correct"]?.arrayValue, !list.isEmpty {
            return .correct(try list.map { try id($0) })
        }
        if let list = fields["follow"]?.arrayValue, !list.isEmpty {
            return .follow(try list.map { item in
                guard item.objectValue?.count == 2 else { throw Invalid() }
                return try (id(item["id"]), text(item["goal"], local: local))
            })
        }
        throw Invalid()
    }

    struct Report: Codable, Equatable, Sendable {
        struct Quote: Codable, Equatable, Sendable {
            let citation: String
            let text: String

            static func == (lhs: Self, rhs: Self) -> Bool {
                lhs.citation == rhs.citation && lhs.text.utf8.elementsEqual(rhs.text.utf8)
            }
        }
        let report: String
        let quotes: [Quote]

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.quotes == rhs.quotes && lhs.report.utf8.elementsEqual(rhs.report.utf8)
        }
    }

    /// Only the literal and its origin can be verified here. Interpretation
    /// remains a suggestion to check against the parent's original evidence.
    static func report(_ output: String, sources: [(String, String)], local: Bool) throws -> Report {
        let fields = try object(output)
        guard fields.count == 2, let values = fields["quotes"]?.arrayValue, (1...3).contains(values.count)
        else { throw Invalid() }
        var seen = Set<String>()
        let quotes: [Report.Quote] = try values.map { value in
            let fragment = try text(value, bytes: 480, local: local)
            let data = Data(fragment.utf8)
            guard seen.insert(fragment).inserted,
                  let match = sources.first(where: { Data($0.1.utf8).range(of: data) != nil })
            else { throw Invalid() }
            return .init(citation: match.0, text: fragment)
        }
        return try Report(report: text(fields["report"], bytes: 1440, local: local), quotes: quotes)
    }

    #if DEBUG
    /// Observe only the outcome of a received worker call. The diagnostic
    /// pass is read-only and never supplies a report to the executor.
    @TaskLocal static var observeReport: (@Sendable (UUID, Int, Int, String) -> Void)?

    // Before any provider call exists, correlate by the host job identity.
    @TaskLocal static var observeValidation: (@Sendable (UUID, Int, Int, String) -> Void)?

    static func reportIssue(_ output: String, sources: [(String, String)], local: Bool) -> String? {
        do {
            _ = try report(output, sources: sources, local: local)
            return nil
        } catch is Invalid {
            // Explain the existing strict rejection, with no alternative
            // JSON decoder or partial extraction from model reasoning.
        } catch { return "protected" }
        guard output.utf8.count <= 4096 else { return "objectBytes" }
        let fields: [String: CJ]
        do {
            let root = try ComponentJSONDocument.decode(Data(output.utf8), path: "agent", maxDepth: 6)
            guard let object = root.objectValue else { return "objectType" }
            fields = object
        } catch let error as StorageError where error.errorDescription == "duplicate: agent" { return "duplicateKey" }
        catch let error as StorageError where error.errorDescription == "size: agent" { return "depth" }
        catch let error as StorageError where error.errorDescription == "object: agent" { return "objectType" }
        catch { return "invalidJSON" }
        guard fields.count == 2, fields["report"] != nil, fields["quotes"] != nil else { return "keys" }
        guard let quotes = fields["quotes"]?.arrayValue else { return "quoteArray" }
        guard (1...3).contains(quotes.count) else { return "quoteCount" }
        func issue(_ value: CJ?, field: String, limit: Int) -> String? {
            guard let value = value?.stringValue else { return field + "Type" }
            if value.utf8.count > limit { return field + "Bytes" }
            if value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return field + "Empty" }
            return value.utf8.contains(0) ? field + "NUL" : nil
        }
        var seen = Set<String>()
        for quote in quotes {
            if let reason = issue(quote, field: "quote", limit: 480) { return reason }
            guard let text = quote.stringValue, seen.insert(text).inserted else { return "duplicateQuote" }
            if !sources.contains(where: { Data($0.1.utf8).range(of: Data(text.utf8)) != nil }) { return "quoteMismatch" }
        }
        return issue(fields["report"], field: "report", limit: 1440) ?? "invalidReport"
    }
    #endif

    static func json(_ value: some Encodable) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }
}
