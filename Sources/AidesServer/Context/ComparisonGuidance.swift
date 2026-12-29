import AidesCore
import AidesExecution
import Foundation

/// Fixed guidance for readers of originals. No task data enters the planner.
enum ComparisonGuidance {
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
                      purpose: ContextPurpose) throws -> ModelContext {
        func build(_ text: String) -> ModelContext {
            ModelContext(applicationInstructions: text, currentMessage: message)
                .including(blocks, localOnly: model.kind.isLocal, removalOrder: [])
        }
        let budget = ContextBudget(model: model, purpose: purpose)
        func fits(_ input: ModelContext) throws -> Bool {
            if purpose == .lookup { return try SubagentDispatch.fits(input, model: model) }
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

    /// Ordinary drafts have no signed comparison purpose. Use a positive
    /// request outside both originals. Ambiguity keeps the usual reply.
    /// This hint cannot enable tools, change the input or start a check.
    static func requested(in message: String) -> Bool {
        guard message.utf8.count <= 32_768 else { return false }
        let request = /比较|对比|对照|推荐|哪家|哪[一二两]?[份种项个]|选谁|是否符合|\b(?:compar(?:e|ing|ison)|which|recommend|choose|prefer)\b/
        guard message.contains(request.ignoresCase()) else { return false }
        let layout = ComparisonLayout.sections(message)
        guard layout.evidence.count == 2, layout.evidence.lowerBound == 1 else { return false }
        let lead = RecallPolicy.direct(layout.parts[0]).lowercased()
        let transform = /翻译|译成|翻成|照录|抄写|原样|逐字|改写|润色|\b(?:translat\w*|transcrib\w*|copy|verbatim|repeat|rewrite)\b/
        let declined = /(?:不用|不要|无需|别|勿)(?:再)?(?:对比|比较|推荐)|\b(?:no|never|not|don['’]t) (?:compar\w*|recommend)\b/
        return lead.contains(request) && !lead.contains(transform) && !lead.contains(declined)
    }
}
