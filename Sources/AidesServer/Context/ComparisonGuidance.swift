import AidesCore
import Foundation

/// Fixed guidance for readers of originals. No task data enters the planner.
enum ComparisonGuidance {
    static let check = """
    Test each deciding requirement against the original. Recompute relevant figures.
    Prices and totals alone establish numerical fit only. Check feasibility, availability
    and any action taken against explicit source statements.
    """

    static let answer = check + """

    State confirmed facts and conflicts directly. Distinguish a failed condition from missing evidence.
    Name any decisive fact still to confirm and qualify recommendations that depend on it.
    Attribute past actions to the source. For a purely numerical question, stick to the figures.
    """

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
