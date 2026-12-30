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

    private static func text(_ value: CJ?, bytes: Int = 360, local: Bool) throws -> String {
        guard let string = value?.stringValue, string.utf8.count <= bytes,
              !string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !string.utf8.contains(0) else { throw Invalid() }
        try CloudBoundary.validate(string, local: local)
        return string
    }

    /// For identical checks on labelled sections the model can choose a
    /// closed task instead of generating words that could disclose its sibling.
    static let sectionCheck = "Check your section against all shared requirements. Show relevant calculations and totals, cite its exact evidence and flag missing inputs. Do not take any action."

    struct Assignment: Sendable {
        let goal: String
        let read: Lookup?
        let source: String?
    }

    static func spawn(_ output: String, local: Bool) throws -> [Assignment]? {
        let fields = try object(output)
        guard let value = fields["spawn"] else { return nil }
        guard fields.count == 1, let list = value.arrayValue, (1...SubagentProgress.maximumCount).contains(list.count)
        else { throw Invalid() }
        // A model cannot round a fractional page boundary into an approved
        // integer. Leave unrelated fields and ordinary lookups untouched.
        guard (try? ComponentJSONDocument.decode(Data(output.utf8), path: "spawn", maxDepth: 6,
                                                  unsignedNumberKeys: ["limit", "offset"])) != nil
        else { throw Invalid() }
        return try list.map { item in
            guard let fields = item.objectValue else { throw Invalid() }
            if fields.count == 2, fields["focus"] == .string("requirements"),
               let source = fields["source"]?.stringValue, source.wholeMatch(of: /I[1-9][0-9]?/) != nil {
                // Resolve the ordinal against immutable spans before accepting.
                return Assignment(goal: sectionCheck, read: nil, source: source)
            }
            let goal = try text(fields["goal"], local: local)
            if fields.count == 2, fields["source"] != nil {
                let source = try text(fields["source"], bytes: 16, local: local)
                return Assignment(goal: goal, read: nil, source: source)
            }
            guard fields.count == 3, let input = fields["input"] else { throw Invalid() }
            let handle = try text(fields["handle"], bytes: 16, local: local)
            if !local { try CloudBoundary.validate(json(input)) }
            let request = CJ.object(["op": .string("read_operation"), "handle": .string(handle), "input": input])
            let data = try JSONEncoder.sortedComponent(CJ.object(["requests": .array([request])]))
            let read = try Lookup.parse(String(decoding: data, as: UTF8.self))
            guard let first = read.first else { throw Invalid() }
            return Assignment(goal: goal, read: first, source: nil)
        }
    }

    enum Instruction {
        case wait, review, answer
        case cancel([Int])
        case follow([(Int, String)])
    }

    static func instruction(_ output: String, local: Bool) throws -> Instruction {
        // Validate before Double conversion can round an invalid ordinal into a valid one.
        let fields = try object(output, unsignedIntegersOnly: true)
        guard fields.count == 1 else { throw Invalid() }
        if fields["action"] == .string("wait") { return .wait }
        if fields["action"] == .string("review") { return .review }
        if fields["action"] == .string("answer") { return .answer }
        var seen = Set<Int>()
        func id(_ value: CJ?) throws -> Int {
            guard let n = value?.intValue, (1...SubagentProgress.maximumCount).contains(n),
                  seen.insert(n).inserted else { throw Invalid() }
            return n
        }
        if let list = fields["cancel"]?.arrayValue, !list.isEmpty { return .cancel(try list.map { try id($0) }) }
        if let list = fields["follow"]?.arrayValue, !list.isEmpty {
            return .follow(try list.map { item in
                guard item.objectValue?.count == 2 else { throw Invalid() }
                return try (id(item["id"]), text(item["goal"], local: local))
            })
        }
        throw Invalid()
    }

    struct Report: Encodable, Sendable {
        struct Quote: Encodable, Sendable {
            let citation: String
            let text: String
        }
        let report: String
        let quotes: [Quote]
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

    static func json(_ value: some Encodable) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }
}
