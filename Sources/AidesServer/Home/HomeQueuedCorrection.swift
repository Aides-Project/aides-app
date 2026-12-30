import AidesCore
import Foundation

/// Offline evaluation of an ambiguous correction against its direct parent.
/// These are untrusted statements of intent, never facts about execution.
/// They are not stored on a Home item, sent to peers or added to any Run.
struct HomeQueuedCorrection: Sendable {
    let version: String
    let original: String
    let queued: String

    var evidence: [String] {
        [
            "Original task waiting for the user: " + original,
            "Separate message queued behind it by the same user: " + queued
        ]
    }
}

extension ServerState {
    /// Call with verified queue receipts from homeBlockedQueue. Ambiguity,
    /// steering, private scopes and a different sender suppress comparison.
    func homeQueuedMessage(_ head: Run, queue: [RunFollowUp]) -> (id: UUID, version: String)? {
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

        // This proof establishes ordering and authorship, never the
        // meaning of a request. Do not run a model or promote the parent.
        guard let version = try? TaskBasis.fingerprint([head.id.uuidString, childID.uuidString,
                                                       addition.digest, original, queued]) else { return nil }
        return (addition.display.id, version)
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
        return (.conflict, citations)
    }

    private static func statement(about subject: String, in request: String) -> String? {
        // The model supplies a literal span. Do not infer its meaning,
        // resolve a reference or combine values across record lines.
        let matches = request.split(whereSeparator: \.isNewline).filter { contains(subject, in: String($0)) }
        guard matches.count == 1 else { return nil }
        let row = String(matches[0])
        guard let range = row.range(of: subject, options: [.literal, .caseInsensitive]),
              row[range.upperBound...].range(of: subject, options: [.literal, .caseInsensitive]) == nil else { return nil }
        return row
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
