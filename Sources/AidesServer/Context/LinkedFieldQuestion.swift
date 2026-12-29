import Foundation

extension TitleReadIntent {
    // One record declaration followed by one direct question. A noun
    // phrase alone is not a command. The projection cannot supply the
    // table or an alternative title. Parsing never edits the user's text.
    static func linkedField(_ parts: [String], interrogative: Bool) -> Self? {
        guard (2...3).contains(parts.count) else { return nil }
        let head = parts[0]
        var predicate = parts[1]
        let hasAction: Bool
        if parts.count == 3 {
            // This imperative can supply an action, but no operand.
            guard parts[2].wholeMatch(of: /(?:请|帮我|替我|麻烦)?(?:现在)?(?:查查|看看|查一下|查下|核对一下|读一下)|(?:please )?(?:check|look it up|read it)(?: for me)?/.ignoresCase()) != nil else { return nil }
            hasAction = true
        } else {
            hasAction = false
        }
        func name(_ token: Substring) -> String? {
            let operand = token.trimmingCharacters(in:.whitespaces)
            guard let value = literal(operand[...]),
                  value != operand || operand.wholeMatch(of:/[A-Z][a-zA-Z0-9_-]{0,119}/) != nil else { return nil }
            return value
        }
        // A short declaration about a record is usable only together
        // with an independent request to read its value. A quoted
        // command, prior decision, ownership filter or update is not.
        if let proposal = head.wholeMatch(of: /(?:please )?(?:look up|find|check) (.+?) in ([a-z_-]+)/.ignoresCase()),
           let title = name(proposal.1), parts.count == 2,
           let projection = predicate.wholeMatch(of: /(?:give me|show me|tell me|report|read|check) its ([a-z_]+)/.ignoresCase()) {
            return .init(source:.named([String(proposal.2)],kind:nil),title:title,column:projection.1.lowercased())
        }
        var record: Self
        if let declarative = head.wholeMatch(of: /(?:the|my) ([a-z_-]+) is (?:called|named|titled) (.+)/.ignoresCase()),
           let title = name(declarative.2) {
            record = .init(source:.collection(declarative.1.lowercased()),title:title)
        } else if let mention = head.wholeMatch(of: /(?:这[项条篇个])?(\p{Han}{1,24}?)(?:名叫|名为|的名字是|的标题是|叫做|叫)\s*(.+)/),
           let title = name(mention.2) {
            record = .init(source:.localized(String(mention.1)),title:title)
        } else if let mention = head.wholeMatch(of: /(?:(?:我说的是|有[个项篇条]|(?:请|麻烦|帮我)?(?:查查|查看|查一下|看看|找出))\s*)?(?:名为|名叫|叫|题为|标题为)\s*(.+?)\s*的(\p{Han}{1,24})/),
                  let title = name(mention.1) {
            record = .init(source:.localized(String(mention.2)),title:title)
        } else if let mention = head.wholeMatch(of: /(?:请|帮我|麻烦)?(?:在|从|到)?\s*([\p{Han}A-Za-z]+?)(?:列表|清单)?(?:里|中)?\s*(?:查找|查询|查看|查|找)(?:一下|下)?\s*(.+)/),
                  let title = name(mention.2) {
            let noun = String(mention.1)
            record = .init(source:noun.contains(/\p{Han}/) ? .localized(noun) : .named([noun],kind:nil),title:title)
        } else if let mention = head.wholeMatch(of: /(?:there(?: is|['’]s)|(?:please )?(?:check|find|look up)(?: on)?|(?:can|could) you (?:check|look up)(?: on)?) (?:the|a|an|my) ([a-z_-]{1,48}) (?:called|named|titled|entitled) (.+)/.ignoresCase()),
                  let title = name(mention.2) {
            record = .init(source:.collection(mention.1.lowercased()),title:title)
        } else { return nil }

        // Only take an explicit field of this record. Questions about
        // other entities, edits, filters, conditions and time intervals
        // leave the complete instruction unresolved.
        if hasAction {
            predicate = predicate.replacing(/(?:我)?(?:忘了|记不清了|不记得了)$/, with:"")
        }
        if let field = predicate.wholeMatch(of: /(?:(?:请|能|能否|麻烦)?(?:帮我|替我)?(?:查|查查|查看|查到|核对|读取|读|看)(?:一下|下)?|(?:只|仅)(?:需|要)?(?:回答|回|告诉我|显示|说))?(?:(?:它|这[条项个])的)?(?:现在的|当前的?)?(\p{Han}{1,12}?)(?:就行|即可|呢|吗|吧)?/),
           let key = outputField(field.1),
           hasAction || interrogative || predicate.hasSuffix("是什么") ||
           predicate.contains(/^(?:请|能|能否|麻烦|帮我|替我|查|看|读|核对|只|仅)/) {
            record.column = key
        } else if let field = predicate.wholeMatch(of: /(?:(?:(?:can|could|would) you |please )?(?:get|look up|tell me|read|check|give me|show me|retrieve)|what(?: is|['’]s)|just|only) its (?:current |saved )?([a-z_]+)(?: for me| will do)?/.ignoresCase()) {
            if predicate.contains(/^(?:just|only)\b/.ignoresCase()),
               !head.contains(/\b(?:check|find|look up)\b/.ignoresCase()) { return nil }
            record.column = field.1.lowercased()
        } else { return nil }
        return record
    }
}
