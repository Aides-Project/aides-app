import Foundation

extension SubagentMessage {
    /// When two separate sources have the same requested check, a word in
    /// that check can also occur in only one source. Never send a disputed
    /// goal. For parallel, explicitly labelled sections only, the host can
    /// discard the entire set of free-text goals and use its own assignment.
    /// The original disclosure guard runs again at admission and dispatch.
    func initialAssignments(_ jobs: [SubagentProtocol.Assignment]) throws -> [SubagentProtocol.Assignment] {
        guard jobs.count >= 2, jobs.allSatisfy({ $0.read == nil && $0.source?.hasPrefix("I") == true }),
              !jobs.allSatisfy({ allows(goal: $0.goal, source: $0.source) }) else { return jobs }

        // No invented IDs, mixed tools, duplicate selectors, or changes to
        // the source chosen by the planner. A correction never enters here.
        var seen = Set<String>()
        let scopes = try jobs.map { job -> (id: String, prefix: String, suffix: String) in
            guard let id = job.source, seen.insert(id).inserted,
                  !job.goal.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
                  let body = try quoteSources(id).first, body.0 == id,
                  let end = body.1.firstIndex(where: { ":：,，\r\n".contains($0) }) else {
                throw SubagentProtocol.Invalid()
            }
            let heading = body.1[..<end].trimmingCharacters(in: .whitespaces)
            guard heading.wholeMatch(of: /[\p{L}\p{N}][\p{L}\p{N} _-]{1,47}/) != nil else {
                throw SubagentProtocol.Invalid()
            }
            let parts = job.goal.components(separatedBy: heading)
            guard parts.count == 2 else { throw SubagentProtocol.Invalid() }
            return (id, parts[0] + heading, parts[1])
        }
        // Require a shared instruction directly after the source name.
        // All nonshared parts must already pass the strict guard. Never take
        // a shared number, code, or structured value as evidence of scope.
        let common = scopes.dropFirst().reduce(scopes[0].suffix) { $0.commonPrefix(with: $1.suffix, options: .literal) }
        guard common.filter(\.isLetter).count >= 4,
              common.wholeMatch(of: /[\p{Ll}\p{Lo} ,，、。.-]+/) != nil,
              !common.contains(where: \.isNumber) else { throw SubagentProtocol.Invalid() }
        let check = "Verify this section independently. Show the calculations and effective totals. Check each shared requirement, identify shortfalls or gaps, and quote the evidence. Take no action."
        return try scopes.map { scope in
            let rest = String(scope.suffix.dropFirst(common.count))
            guard allows(goal: scope.prefix + rest, source: scope.id), allows(goal: check, source: scope.id)
            else { throw SubagentProtocol.Invalid() }
            return SubagentProtocol.Assignment(goal: check, read: nil, source: scope.id)
        }
    }
}
