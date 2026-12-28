// Synthetic cases only. Mirror the role texts passed to the local template.
// Offsets and citation metadata are for the evaluator, never sent as input.
private struct FittedInput: Encodable {
    struct Entry: Encodable {
        let role: String
        let text: String
        var offset: Int?
    }
    struct Source: Encodable {
        let offset: Int?
        let role: String?
        let citation: String
        let label: String
        let kind: String
        let position: String
        let version: Int
        let truncated: Bool?
    }
    let messages: [Entry]
    let references: [Source]
    let omitted: [String]

    init(_ plan: ContextPlan, transcript: [Message]) throws {
        let context = plan.input
        let offsets = Dictionary(uniqueKeysWithValues: transcript.enumerated().map { ($1.id, $0) })
        var rows = [Entry(role: "system", text: context.applicationInstructions)]
        for item in try context.renderedHistory() {
            rows.append(Entry(role: item.role.rawValue, text: item.text,
                              offset: item.sourceMessageID.flatMap { offsets[$0] }))
        }
        rows.append(Entry(role: "user", text: try context.currentTextWithReferences()))
        messages = rows
        references = try plan.trace.sources.map { cite in
            let block = try #require(context.blocks.first { $0.citation == cite.id })
            let offset = offsets[cite.location.id]
            return Source(offset: offset, role: offset.map { transcript[$0].role.rawValue },
                          citation: cite.id, label: cite.label, kind: cite.kind.rawValue,
                          position: cite.location.position, version: cite.location.version,
                          truncated: offset.map { transcript[$0].text != block.text })
        }
        omitted = plan.trace.omissions
    }
}
