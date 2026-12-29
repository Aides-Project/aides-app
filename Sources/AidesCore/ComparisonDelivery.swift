import CryptoKit
import Foundation

/// No draft text, excluded paragraphs or draft offsets belong on the wire.
/// The host binds this choice, route and source versions to one run.
package struct ComparisonDelivery: Equatable, Sendable, Codable {
    package enum Mode: String, Codable, Sendable { case home, inline }
    package enum Role: Sendable { case planning, first, second, answer }
    package enum Audience: String, Codable, Sendable, CaseIterable {
        case withheld, main, firstAndMain, secondAndMain, checksAndMain

        func allows(_ role: Role) -> Bool {
            switch role {
            case .planning: false
            case .answer: self != .withheld
            case .first: self == .firstAndMain || self == .checksAndMain
            case .second: self == .secondAndMain || self == .checksAndMain
            }
        }
    }

    package struct Condition: Equatable, Sendable, Codable {
        package let text: String
        package let audience: Audience
    }

    package let version: Int
    /// A required version prevents an older host from mistaking an
    /// explicitly assigned pair for permission to decide for itself.
    package var separateChecks: Bool { version == 3 }
    package let mode: Mode
    package let conditions: [Condition]
    /// Home reopens the two signed locations, never a client copy.
    package let originals: [String]
    private let sourceDigests: [String]

    fileprivate init(mode: Mode, conditions: [Condition], originals: [String], separateChecks: Bool) {
        self.version = separateChecks ? 3 : 2
        self.mode = mode
        self.conditions = conditions
        self.originals = mode == .inline ? originals : []
        self.sourceDigests = originals.map(Self.digest)
    }

    private static func digest(_ value: String) -> String {
        Data(SHA256.hash(data: Data(value.utf8))).base64EncodedString()
    }

    /// No heading, preview or free text is passed to planning. A worker
    /// is identified by its original, never by scheduling order.
    package func question(for role: Role) -> String {
        let ids = mode == .home ? ["S1", "S2"] : ["I1", "I2"]
        let focus: String
        switch role {
        case .planning:
            if separateChecks {
                return "Read-only comparison of two approved originals \(ids[0]) and \(ids[1]). Separate checks were requested."
            }
            return "Read-only comparison of two approved originals \(ids[0]) and \(ids[1]). Decide whether independent checks would help."
        case .first: focus = "Check \(ids[0]) independently."
        case .second: focus = "Check \(ids[1]) independently."
        case .answer: focus = "Compare \(ids[0]) and \(ids[1]) against the approved requirements."
        }
        var pieces = [focus]
        pieces += conditions.compactMap { $0.audience.allows(role) ? $0.text : nil }
        if mode == .inline, originals.count == 2 {
            for index in 0..<2 where role == .answer || role == (index == 0 ? .first : .second) {
                pieces.append("[\(ids[index])]\n" + originals[index])
            }
        }
        return pieces.joined(separator: "\n")
    }

    /// This does not authorize a model, route, lookup, source or retry.
    package func isValid(question: String, originals sources: [String], mode expected: Mode) -> Bool {
        guard (version == 2 || version == 3), mode == expected, sources.count == 2,
              sources.allSatisfy(Self.validText), !sources[0].utf8.elementsEqual(sources[1].utf8),
              sourceDigests == sources.map(Self.digest),
              !sources.contains(where: { ModelInputAudience.isRestricted($0, planning: false) }),
              mode == .home ? originals.isEmpty : originals.elementsEqual(sources, by: { $0.utf8.elementsEqual($1.utf8) }),
              conditions.count <= 48,
              conditions.allSatisfy({ $0.audience != .withheld && Self.validText($0.text) }),
              question.utf8.count <= 32_768, question.utf8.elementsEqual(self.question(for: .answer).utf8)
        else { return false }
        let inputs = conditions.map(\.text) + [question, self.question(for: .first), self.question(for: .second)]
        return inputs.allSatisfy { !ModelInputAudience.isRestricted($0, planning: false) && !ComparisonIntent.declined($0) }
    }

    private static func validText(_ text: String) -> Bool {
        !text.utf8.contains(0) && text.utf8.count <= 32_768 &&
            !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

/// Local editing state only. A detected pair proposes source boundaries.
/// Neither the parser nor an earlier selection makes a sharing decision.
package struct ComparisonDraft: Equatable, Sendable {
    package enum Block: Sendable { case recipient, delegation }
    package let mode: ComparisonDelivery.Mode
    package let question: String
    package let originals: [String]
    package let slots: [String]
    package var choices: [ComparisonDelivery.Audience?]
    package let block: Block?
    /// Local decision only. It cannot be encoded into a request or grant.
    package let requiresWithholding: Bool
    package var separateChecks = false

    package init(question: String, originals: [String], mode: ComparisonDelivery.Mode) {
        self.question = question
        self.originals = originals
        self.mode = mode
        slots = Self.paragraphs(question)
        choices = Array(repeating: nil, count: slots.count)
        let excluded = ModelInputAudience.isRestricted(question, planning: false)
        // Home reopens the sources independently. Don't let a question
        // or an unmatched quotation in the other source mask a direct veto.
        let restrictedSource = originals.contains { ModelInputAudience.isRestricted($0, planning: false) }
        requiresWithholding = !restrictedSource && excluded && ComparisonSupplement.permitsOriginalsOnly(
            question: question, slots: slots, originals: originals)
        if restrictedSource || (excluded && !requiresWithholding) {
            block = .recipient
        } else if !requiresWithholding && ComparisonIntent.declined(question) {
            block = .delegation
        } else { block = nil }
    }

    package static func inline(_ original: String) -> Self? {
        let layout = ComparisonLayout.sections(original)
        guard layout.evidence.count == 2 else { return nil }
        let lead = layout.parts.indices.filter { !layout.evidence.contains($0) }
            .map { layout.parts[$0] }.joined(separator: "\n")
        return Self(question: lead, originals: Array(layout.parts[layout.evidence]), mode: .inline)
    }

    package var hasWithheld: Bool { choices.contains(.withheld) }

    /// Local ordinal numbers for reviewing a complete choice. A withheld
    /// part never changes the number shown beside any other part. The same
    /// predicate builds the model input. Ordinals stay off the wire.
    package func partNumbers(for role: ComparisonDelivery.Role?) -> [Int] {
        guard block == nil, choices.count == slots.count, !choices.contains(nil),
              !requiresWithholding || choices.allSatisfy({ $0 == .withheld }) else { return [] }
        return choices.indices.compactMap { index in
            guard let choice = choices[index] else { return nil }
            let included = role.map { choice.allows($0) } ?? (choice == .withheld)
            return included ? index + 1 : nil
        }
    }

    package mutating func shareAll() { choices = Array(repeating: .checksAndMain, count: slots.count) }
    package mutating func withholdAll() { choices = Array(repeating: .withheld, count: slots.count) }

    package var delivery: ComparisonDelivery? {
        guard block == nil, choices.count == slots.count, !choices.contains(nil),
              !requiresWithholding || choices.allSatisfy({ $0 == .withheld }) else { return nil }
        let selected: [ComparisonDelivery.Condition] = zip(slots, choices).compactMap { text, choice in
            guard let choice, choice != .withheld else { return nil }
            return .init(text: text, audience: choice)
        }
        let value = ComparisonDelivery(mode: mode, conditions: selected, originals: originals, separateChecks: separateChecks)
        return value.isValid(question: value.question(for: .answer), originals: originals, mode: mode) ? value : nil
    }

    /// Bound the number of controls, retaining the entire rest as one slot.
    /// Splits are presentation only. Keep a quoted passage or a decimal whole.
    private static func paragraphs(_ text: String) -> [String] {
        var sections = [String]()
        var start = text.startIndex
        let protected = (try? NSRegularExpression(pattern: CloudDeliveryRestriction.quotedMaterialPattern))?
            .matches(in: text, range: NSRange(text.startIndex..., in: text))
            .compactMap { Range($0.range, in: text) } ?? []
        var position = 0
        for index in text.indices {
            while position < protected.count && protected[position].upperBound <= index { position += 1 }
            if position < protected.count && protected[position].contains(index) { continue }
            let next = text.index(after: index)
            let boundary = text[index] == "." && (next == text.endIndex || text[next].isWhitespace)
            guard boundary || text[index].isNewline || "。！？!?；;".contains(text[index]) else { continue }
            let part = text[start..<next].trimmingCharacters(in: .whitespacesAndNewlines)
            if !part.isEmpty { sections.append(part) }
            start = next
            if sections.count == 47 { break }
        }
        let last = text[start...].trimmingCharacters(in: .whitespacesAndNewlines)
        if !last.isEmpty { sections.append(last) }
        return sections
    }
}
