import AidesCore
import AidesExecution
import Foundation

extension ContextTrace {
    // A standing instruction can leave an otherwise ordinary exchange
    // replayable locally. It does not replace the prerequisites of a copy.
    var tracksReplyCopies: Bool {
        !restricted || (localReplayRevision != nil && localMemory == nil && localHistory == nil &&
            !sources.isEmpty && sources.allSatisfy { $0.kind == .instruction })
    }
}

extension ServerState {
    // A shared word is not an attribution. Match a whole mixed identifier or
    // a substantive, verbatim clause. Never remove substrings from a message.
    private static func copiedValues(_ text: String, matching candidates: Set<String>? = nil) -> Set<String> {
        var result = Set<String>()
        let folded = text.lowercased()
        // Most unrelated paragraphs do not contain even a substring of
        // the short answer. Only whole matches below can create a link.
        if let candidates, candidates.count <= 4, !candidates.contains(where: { folded.contains($0) }) { return [] }
        if folded.utf8.contains(where: { (48...57).contains($0) }) {
            for part in folded.split(whereSeparator: { !$0.isASCII || (!$0.isLetter && !$0.isNumber && $0 != "-") })
            where (3...128).contains(part.utf8.count) && part.contains(where: \.isNumber) && part.contains(where: \.isLetter) {
                result.insert(String(part))
            }
        }
        for part in folded.split(whereSeparator: { $0.isNewline || ".,!?;:。，！？；：".contains($0) })
        where (16...512).contains(part.utf8.count) {
            let clause = part.trimmingCharacters(in: .whitespaces.union(.punctuationCharacters))
            if clause.count >= 6 && clause.unicodeScalars.allSatisfy(\.properties.isIdeographic) ||
                clause.count >= 16 && clause.split(whereSeparator: \.isWhitespace).count >= 3 {
                result.insert(clause)
            }
        }
        return result
    }

    // A bare repeat has no independently supplied subject. Bind the
    // reply to the actual last pair, including paraphrases. Other short
    // answers need both a field match and a whole value in that pair.
    private static func repeatsLabel(_ answer: String, question: String, user: String) -> Bool {
        guard question.utf8.count <= 256, !isAcknowledgement(answer),
              RecallPolicy.direct(question) == question else { return false }
        let edges = CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)
        let ask = question.trimmingCharacters(in: edges).lowercased()
        if ask.wholeMatch(of: /(?:请)?(?:再)?(?:复述|重复)(?:一下|一遍)?|(?:please )?repeat(?: it| that)?/) != nil {
            return true
        }
        guard answer.utf8.count <= 128, user.utf8.count <= 512, !TaskContext.startsScope(question),
              question.contains(where: { "?？".contains($0) }), !user.contains(where: { "?？".contains($0) }),
              RecallPolicy.direct(user) == user else { return false }
        let statement = answer.trimmingCharacters(in: edges)
        let field = statement.matches(of: /[是叫为:：]|(?i:\bis\s+)/).last
        let value = statement[(field?.range.upperBound ?? statement.startIndex)...].trimmingCharacters(in: edges)
        let words = value.split(separator: " ")
        guard (2...16).contains(value.count), (1...2).contains(words.count), words.allSatisfy({ $0.allSatisfy(\.isLetter) }),
              !ask.contains(value.lowercased()), user.contains(value) else { return false }
        var shared = [String]()
        _ = HistoryQuery(ask).score(user, matches: &shared)
        guard shared.count >= 2 else { return false }
        return user.split(whereSeparator: { $0.isNewline || ".,!?;，。！？；".contains($0) }).contains { part in
            let clause = part.trimmingCharacters(in: edges)
            guard clause.hasSuffix(value) else { return false }
            return value.unicodeScalars.allSatisfy(\.properties.isIdeographic) ||
                clause.dropLast(value.count).last.map { !$0.isLetter || $0.unicodeScalars.first?.properties.isIdeographic == true } != false
        }
    }

    // Only actual final input counts. A user who supplies the value afresh
    // is an independent source. Follow the nearest retained pair per value;
    // a copy of a copy is checked through that pair at replay time.
    mutating func recordEchoes(of task: UUID, question: String, answer: String, history: [ModelMessage],
                               trace: inout ContextTrace) {
        guard var pin = context.requests[task] else { return }
        var pending = Self.copiedValues(answer)
        if !pending.isEmpty { pending.subtract(Self.copiedValues(question, matching: pending)) }
        var origins = [UUID]()
        for i in history.indices.dropFirst().reversed() where history[i].role == .assistant {
            if pending.isEmpty && i != history.count - 1 { break }
            let user = history[i-1], reply = history[i]
            guard user.role == .user, let id = reply.sourceMessageID, let parent = context.requests[id],
                  parent.origin == user.sourceMessageID, parent.scope.chatID == pin.scope.chatID else { continue }
            let count = pending.count
            pending.subtract(Self.copiedValues(user.text, matching: pending))
            if !pending.isEmpty { pending.subtract(Self.copiedValues(reply.text, matching: pending)) }
            if pending.count < count || (i == history.count - 1 &&
                Self.repeatsLabel(answer, question: question, user: user.text)) {
                origins.append(id)
                if origins.count > 8 { break }
            }
        }
        guard !origins.isEmpty else { return }
        guard let digest = echoDigest(for: pin, parents: origins) else {
            // A wide or unverifiable combination cannot be represented as
            // a smaller, individually revocable set of sources.
            trace.restricted = true
            trace.localReplayRevision = nil
            return
        }
        pin.echoOrigins = origins
        pin.echoDigest = digest
        context.requests[task] = pin
    }

    private func echoDigest(for pin: ContextRequest, parents: [UUID]) -> String? {
        guard (1...8).contains(parents.count) else { return nil }
        var key = pin.taskID.uuidString
        for id in parents {
            guard let parent = context.requests[id], parent.scope.chatID == pin.scope.chatID,
                  let trace = context.traces[id], trace.tracksReplyCopies,
                  let end = trace.completedAtRevision, end <= pin.historyEnd,
                  includesOriginal(parent.origin, through: pin.cutoff) else { return nil }
            key += "\(id):\(parent.origin):\(end)"
        }
        return LocalImport.digest(Data(key.utf8))
    }

    // ChatHistory checks parents in its existing forward pass. An individual
    // workspace read has no pass to reuse, so walk only its sparse edges.
    func permitsEcho(_ task: UUID, replayed: [UUID: Int]? = nil) -> Bool {
        guard let pin = context.requests[task], pin.echoOrigins != nil || pin.echoDigest != nil else { return true }
        var queue = [pin]
        var seen = Set<UUID>()
        while let current = queue.popLast() {
            guard let parents = current.echoOrigins, let digest = current.echoDigest,
                  digest == echoDigest(for: current, parents: parents) else { return false }
            for id in parents {
                if let replayed {
                    guard replayed[id] != nil else { return false }
                } else if seen.insert(id).inserted, let prior = context.requests[id],
                          prior.echoOrigins != nil || prior.echoDigest != nil {
                    queue.append(prior)
                }
            }
        }
        return true
    }
}
