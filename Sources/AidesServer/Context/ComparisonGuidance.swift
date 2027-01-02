import AidesCore
import AidesExecution
import Foundation

/// Fixed guidance for readers of originals. No task data enters the planner.
enum ComparisonGuidance {
    /// The smallest projection includes every check's terminal state, even
    /// when neither the report nor its complete set of offsets fits.
    struct Check {
        let source: String
        let status: SubagentProgress.Stage
        let reason: SubagentProgress.Failure?

        var line: String {
            source + " " + status.rawValue + (reason.map { " " + $0.rawValue } ?? "")
        }

        static func omittedReports(_ checks: [Self]) -> ContextBlock {
            .init(.progress, citation: "checks",
                  label: "Reports and quote positions omitted for space. Both originals retained.",
                  text: checks.map(\.line).joined(separator: "\n"))
        }

        // This is the longest terminal record, including its reason. The
        // preflight value is never transmitted, persisted or counted as work.
        static func longest(_ source: String) -> Self {
            .init(source: source, status: .failed, reason: .missingSource)
        }
    }

    static let check = """
    Test each deciding requirement. Recompute from the original, applying terms the user states
    outside it for this comparison, even briefly. Attribute changes to the user. A definite revision
    replaces the old term. If a stated change conflicts and its effect is unclear, compute both ways.
    Keep hypotheticals conditional. Questions and hearsay do not amend terms. For questions about
    the original wording, use it alone.
    Prices and totals alone establish numerical fit only. Check feasibility, availability
    and any action taken against explicit source statements.
    """

    static let answer = check + """

    State confirmed facts and conflicts directly. If uncertain terms change the choice, show both
    results and the choice under each. Distinguish a failed condition from missing evidence.
    Name any decisive fact still to confirm and qualify recommendations that depend on it.
    Attribute past actions to the source. For a purely numerical question, stick to the figures.
    """

    static let recheck = """
    Recheck both originals yourself. Recompute with all user terms you received,
    even if a report omitted a term or used the old figures.
    """

    // Keep the original, terms and host record intact on small windows.
    // Only fixed instructions have a shorter form. Keep the check and
    // answer within their pre-revision budgets (223 and 503 ASCII bytes).
    private static let briefCheck = """
    Check each need. Recompute with stated user terms. Credit user edits. If unclear, test both ways.
    Keep assumptions conditional. Questions and hearsay do not amend terms. Price alone proves neither availability nor action.
    """

    static let briefAnswer = briefCheck + """

    Use originals for wording. Require explicit evidence of feasibility, availability and actions.
    Distinguish failure from missing evidence. State decisive gaps. If terms are unclear, show both
    results and choices. Attribute past actions. For pure math give figures.
    """

    /// For fixed comparison phases only. Sealing and revalidation use the
    /// same byte-for-byte projections and the same dispatch limits.
    static func input(_ rules: String, message: ModelMessage, blocks: [ContextBlock], model: ModelProfile,
                      purpose: ContextPurpose, reviewedPair: Bool = false) throws -> ModelContext {
        func build(_ text: String) -> ModelContext {
            ModelContext(applicationInstructions: text, currentMessage: message)
                .including(blocks, localOnly: model.kind.isLocal, removalOrder: [])
        }
        let budget = ContextBudget(model: model, purpose: purpose)
        func fits(_ input: ModelContext) throws -> Bool {
            if purpose == .lookup {
                return try SubagentDispatch.fits(input, model: model, reviewedPair: reviewedPair)
            }
            return budget.accommodates(input)
        }
        let full = build(rules)
        if try fits(full) { return full }
        let brief = build(rules.replacingOccurrences(of: answer, with: briefAnswer)
            .replacingOccurrences(of: check, with: briefCheck)
            .replacingOccurrences(of: recheck, with: "Recompute from both originals and all user terms even if reports disagree."))
        guard try fits(brief) else { throw ModelExecutionError.inputLimit }
        return brief
    }
}
