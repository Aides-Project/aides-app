import AidesCore
import Foundation

/// Only one unstarted correction can be compared to its direct parent.
/// These are untrusted statements of intent, never facts about execution.
/// They are not stored on a Home item, sent to peers or added to any Run.
struct HomeQueuedCorrection: Sendable {
    let version: String
    let original: String
    let queued: String

    /// In a long keyed list the later request may name one exact row.
    /// Point back to that line in the same untrusted record. Never drop
    /// surrounding constraints or turn the row into an independent source.
    private var selectedRow: (key: String, text: String)? {
        // Only search a short correction for a single matching row. A
        // second long list stays intact without a quadratic cross-check.
        guard original.utf8.count > 2_048, queued.utf8.count <= 2_048,
              original.contains(where: { $0.isNewline }) else { return nil }
        var result: (String, String)?
        for line in original.split(whereSeparator: { $0.isNewline }) {
            guard line.utf8.count <= 256, let split = line.firstIndex(where: { $0 == ":" || $0 == "：" }) else { continue }
            let key = line[..<split].trimmingCharacters(in: .whitespaces)
            guard (2...48).contains(key.count), key.contains(where: { $0.isNumber }),
                  Self.contains(key, in: queued) else { continue }
            guard result == nil else { return nil }
            result = (key, String(line))
        }
        return result
    }

    var evidence: [String] {
        let focus = selectedRow.map { "\nThe named row in that same request reads: " + $0.text } ?? ""
        return [
            "The original task is waiting for the user. Its unchanged request was: " + original + focus,
            "The same user queued this separate message behind that task. It has not changed the original: " + queued
        ]
    }
}

extension ServerState {
    /// Call with verified queue receipts from homeBlockedQueue. Ambiguity,
    /// steering, private scopes and a different sender suppress comparison.
    func homeQueuedCorrection(_ head: Run, queue: [RunFollowUp]) -> HomeQueuedCorrection? {
        guard queue.count == 1, let addition = queue.first, let childID = addition.display.queuedTaskID,
              !homeTaskPaused(head.id), !homeTaskPaused(childID),
              let request = context.requests[head.id], request.deviceID == addition.deviceID,
              request.steering.sequence == 0, request.origin == addition.display.originMessageID,
              request.attemptID == addition.display.attemptID, request.attemptID != nil,
              context.traces[head.id]?.restricted != true, context.traces[childID]?.restricted != true,
              let offset = homeRunOffset(childID), let chat = app.chats.first(where: { $0.id == head.chatID }),
              let parent = homeFactScope(head, in: chat), let child = homeFactScope(runs[offset], in: chat),
              parent.inputIndex < child.inputIndex else { return nil }
        let queued = chat.messages[child.inputIndex].text
        let original = chat.messages[parent.inputIndex].text
        guard queued == addition.display.text, queued != original, original.utf8.count <= 32_000,
              queued.utf8.count <= 16_000 else { return nil }

        // A request to correct something warrants a check, not an assertion
        // of conflict. Ordinary new questions and later steps cost no tokens.
        let text = queued.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let cues = ["correction:", "correction ", "actually,", "instead of ", "change the previous ",
                    "replace the previous ", "do not use ", "don't use ", "更正", "纠正", "改一下", "刚才说错",
                    "上一条", "上一个任务", "前面说错", "不要用", "应该改成"]
        guard cues.contains(where: text.hasPrefix),
              let version = try? TaskBasis.fingerprint([head.id.uuidString, childID.uuidString, addition.digest,
                                                        original, queued]) else { return nil }
        return HomeQueuedCorrection(version: version, original: original, queued: queued)
    }
}

extension HomeQueuedCorrection {
    /// Verify the exact subject and both incompatible values, not just two
    /// model-supplied record numbers. Never put the extracted spans on a card.
    func verify(_ text: String, citations: [String]) -> (reason: HomeAssessment.Reason, references: [String]) {
        let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if line == "No" { return (.quiet, []) }
        if line == "Unknown" { return (.insufficientEvidence, []) }
        let fields = line.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
        guard citations.count == 2, fields.count == 3, line.utf8.count <= 256,
              !line.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              fields.allSatisfy({ !$0.isEmpty && $0.count <= 48 && $0.contains { $0.isLetter || $0.isNumber } })
        else { return (.invalid, []) }
        let (subject, old, new) = (fields[0], fields[1], fields[2])
        guard subject.count >= 2, ![old, new].contains(subject),
              !old.localizedCaseInsensitiveContains(new), !new.localizedCaseInsensitiveContains(old),
              let prior = Self.statement(about: subject, in: original),
              let later = Self.statement(about: subject, in: queued),
              Self.contains(old, in: prior), Self.contains(new, in: later),
              !Self.contains(new, in: prior) else { return (.insufficientEvidence, []) }
        if let key = selectedRow?.key, !Self.contains(key, in: subject) { return (.insufficientEvidence, []) }
        return (.conflict, citations)
    }

    private static func statement(about subject: String, in request: String) -> String? {
        // Require a single shared subject. Never combine a key from one
        // reservation with a value from another row of the same request.
        guard let match = request.range(of: subject, options: [.literal, .caseInsensitive]),
              request[match.upperBound...].range(of: subject, options: [.literal, .caseInsensitive]) == nil,
              contains(subject, in: request) else { return nil }
        let before = request[..<match.lowerBound].suffix(112)
        let after = request[match.upperBound...].prefix(112)
        let boundary: (Character) -> Bool = { $0.isNewline || "。？！!?".contains($0) }
        let start = before.lastIndex(where: boundary).map { before.index(after: $0) } ?? before.startIndex
        let end = after.firstIndex(where: boundary) ?? after.endIndex
        let clause = String(request[start..<end])
        guard !clause.contains(where: { "“”‘’「」『』\"`".contains($0) }) else { return nil }
        return clause
    }

    private static func contains(_ value: String, in statement: String) -> Bool {
        guard let range = statement.range(of: value, options: [.literal, .caseInsensitive]) else { return false }
        func partial(_ a: Character?, _ b: Character?) -> Bool {
            guard let a, let b else { return false }
            return a.isNumber && b.isNumber || a.isASCII && b.isASCII && a.isLetter && b.isLetter
        }
        return !partial(statement[..<range.lowerBound].last, value.first)
            && !partial(value.last, statement[range.upperBound...].first)
    }
}
