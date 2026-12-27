import Foundation

/// Decide which kinds of automatic suggestions can be granted. User-picked
/// copies, business operations and ordinary conversation have separate checks.
/// Only an instruction outside quoted and supplied text can request access.
struct LookupIntent {
    var documents = false
    var methods = false
    var supplied = false

    init(_ original: String) {
        guard original.utf8.count <= 8192 else { return }
        let direct = RecallPolicy.direct(original).lowercased()
        func has(_ text:String, _ pattern:String) -> Bool {
            text.range(of:pattern,options:.regularExpression) != nil
        }
        let start = #"^\s*(?:(?:请|帮我|麻烦|实际|你|现在|但|再|然后|我需要你)|(?:please|actually|now|then|also|can you|could you|i want you to|i need you to)\s+)*"#
        let examine = #"(?:核[实对]|审查|对[照比]|比较|\b(?:check|compare|review|verify|audit)\b)"#
        let read = #"(?:查[询找阅看]?|搜[索查]?|检索|打开|读取?|参考|\b(?:read|consult|open|find|search|look up|inspect)\b)"#
        let origin = #"(?:文件|文档|资料|规范|标准|报告|原件|工作区|\b(?:document|file|report|library|archive|workspace|specification|manual)s?\b)"#
        let use = #"(?:用|使用|按|依照|遵循|借助|\b(?:use|using|with|follow|apply)\b)"#
        let source = #"(?:根据|按照?|依据|从|使用|用|\b(?:based on|according to|from|using|use)\b)"#
        let clauses = direct.replacingOccurrences(of:#"\.(?=\s)"#,with:"。",options:.regularExpression)
        for value in clauses.split(whereSeparator:{ "。！？,，;；!?\n".contains($0) }) {
            let clause = String(value).trimmingCharacters(in:.whitespaces)
            // A colon delineates material supplied to a text operation.
            let head = String(clause.prefix { !":：".contains($0) })
            if head != clause, has(head,#"翻译|译成|改写|润色|提取|这[一句段]|以下|\b(?:rewrite|translate|proofread|edit|following|below)\b"#) {
                supplied = true
                break
            }
            let comparing = has(head,start + examine)
            let scoped = has(head,start + source + #"[^，。!?]{0,36}"# + origin)
            let application = has(head,use + #"\s*(?:the )?(?:技能|方法|skill\b|[a-z0-9]+(?:-[a-z0-9]+)+\b)"#)
            methods = methods || comparing || application || has(head,start + #"(?:按|依照)"# + origin)
            documents = documents || comparing || has(head,start + read) || scoped ||
                (application && (has(head,read) || has(head,examine) || has(head,origin)))
        }
    }
}

/// A user can narrow the turn before any catalogs or prior replies are
/// assembled. An excerpt, method, planner or tool response never sets this.
enum RecallPolicy: String, Codable, Sendable {
    case standard, compare, excluded, selectedOnly

    var excludesHistory: Bool { self == .excluded || self == .selectedOnly }

    static func direct(_ text: String) -> String {
        let quotes = #"(?m)^\s*>[^\n]*|“[^”]*”|‘[^’]*’|「[^」]*」|『[^』]*』|"[^"]*"|(?<![A-Za-z])'(?:[^']|(?<=[A-Za-z])'(?=[A-Za-z]))*'|\x60[^\x60]*\x60"#
        return text.replacingOccurrences(of:quotes,with:" ",options:.regularExpression)
    }

    init(_ text: String) {
        func matches(_ pattern: String, in value: String) -> Bool {
            value.range(of:pattern,options:[.caseInsensitive,.regularExpression]) != nil
        }
        let subject = #"(?:记忆|过去的?信息|以前的记录|历史记录|\b(?:memor(?:y|ies)|(?:(?:my|saved) notes?|saved facts?)|(?:prior|previous) (?:information|context|notes?)|history)\b)"#
        let veto = #"(?:不要|不许|不用|不必|禁止|请勿|别|无需|忽略|不使用|\b(?:do not|don['’]t|never|without|no|ignore)\b)"#
        let material = #"\s*(?:(?:这[份个些张]|本次|本|我发的|以下)\s*)?(?:(?:所选|选[择中])的?(?:材料|资料|附件|文档|文件)|附件|文档|文件)"#
        let english = #"(?:documents?|files?|attachments?|selection|selected (?:material|sources?))\b"#
        let only = #"(?:只|仅)(?:能|可)?(?:限于?|以|用|使用|按|根据|依据|概括|看|查看|读|总结|参考|分析|核对|基于)"# + material +
            #"|以"# + material + #"\s*(?:作)?为唯一(?:来源|依据)|\b(?:(?:only|just|solely|exclusively)\s+(?:(?:use|using|from|in|on|summarize|analyze|the|this|my|these|attached|selected)\s+){0,5}"# +
            english + #"|"# + english + #"\s+(?:only|alone|in isolation|as (?:the )?(?:sole|only) source)\b)"#
        let compare = #"(?:结合|沿用|对照|根据|参照)(?:本?项目的?|我[们的]*)?(?:记忆|上次|之前|以往|已保存)|\b(?:using|use|apply|against|with|compare to)\s+(?:(?:my|our|the|project)\s+)*(?:saved|prior|previous|last|memor(?:y|ies))\b"#
        let direct = Self.direct(text)
        // Scope belongs to a direct positive clause. "Do not only use
        // the attachment" is a comparison, not a restriction.
        let affirmative = direct.replacingOccurrences(
            of:veto + #"\s*(?:仅仅|仅|只|(?:use |read |look at )?(?:only|just))"#,
            with:" ",options:[.regularExpression,.caseInsensitive])
        let help = #"^\s*(?:(?:请问)?(?:如何|怎样|怎么)\s*(?:只|仅)|how (?:can|do|would) (?:i|we) (?:use only|only use)\b)"#
        if matches(only,in:affirmative) && !matches(help,in:affirmative) {
            self = .selectedOnly
        } else if matches(veto + #"[^，。！？,;.!?\n]{0,40}"# + subject,in:direct) {
            self = .excluded
        } else if direct.utf8.count <= 2048, matches(compare,in:direct) {
            self = .compare
        } else if direct != text && matches(subject,in:text) && !matches(subject,in:direct) {
            self = .excluded
        } else {
            self = .standard
        }
    }
}

/// User constraints narrow the frozen turn. An explicitly selected method
/// is static guidance, so a ban on tool execution does not itself remove it.
enum LookupScope: String, Codable, Sendable {
    case standard, noMethods, noDiscovery, noDocuments, noTools, noToolsOrMethods, messageOnly, namedDocument

    var canDiscover: Bool { self == .standard || self == .noMethods || self == .namedDocument }
    var permitsMethod: Bool { self != .noMethods && self != .noToolsOrMethods && self != .messageOnly && self != .namedDocument }

    /// A named file selection can narrow an existing local document grant.
    /// Never pick a file by eliminating the ones a user prohibited.
    static func fileSubject(_ text: String) -> String? {
        let direct = RecallPolicy.direct(text).lowercased()
        let pattern = #"(?:^|[，,。；;!！?？\n]|\.\s+)\s*(?:请|please )?(?:(?:只|仅)(?:查看|读取?|打开)|(?:only (?:read|open)|(?:read|open) only) (?:the )?)\s*"#
        guard let start = direct.range(of:pattern,options:.regularExpression) else { return nil }
        let subject = direct[start.upperBound...].prefix { !"，,。；;!！?？\n".contains($0) }
        return String(subject.prefix(128)).components(separatedBy:". ")[0].trimmingCharacters(in:.whitespaces)
    }

    init(_ original: String) {
        let direct = RecallPolicy.direct(original)
        let text = direct.lowercased()
        let veto = #"(?:禁止|不(?:允许|要|可|准|得|用|必|希望|需要|是让)|没有让|请勿|别|无需|\b(?:do not|don['’]t|never|without|no)\b)\s*"#
        let exclusive = #"(?:只|仅)(?:用|以|使用|根据|按|看|基于)我?(?:发的?|这|本)(?:一?条|则)(?:消息|信息|提供|内容)|\b(?:use only|only use|based (?:solely|only) on|using only) (?:this|the current) message\b"#
        let lookup = #"(?:查[询找阅看]?|核对|对照|检索|搜索|打开|读取?|访问|\b(?:look(?:ing)?|search(?:ing)?|check(?:ing)?|verif(?:y|ying)|consult(?:ing)?|open(?:ing)?|read(?:ing)?|access(?:ing)?)\b)"#
        let use = #"(?:使用|用|调(?:用)?|执行|\b(?:us(?:e|ing)|call(?:ing)?|invok(?:e|ing)|run(?:ning)?)\b)"#
        let assets = #"(?:资料库|知识库|文件|文档|材料|附件|\b(?:library|files?|documents?|attachments?)\b)"#
        let method = #"(?:技能|\bskills?\b)"#
        let tools = #"(?:工具|组件|\b(?:tools?|components?)\b)"#
        func has(_ s: String, _ pattern: String) -> Bool {
            s.range(of:pattern,options:.regularExpression) != nil
        }
        // Separate what the user supplies from positive instructions to
        // consult another source. A question mark in quoted input is inert.
        let supplied = #"(?:当前|这|本|下|以[下上])(?:一?段|一?条|一?句)?(?:文字|文本|段落|内容|消息|话)|本段|\b(?:this|these|current|following|below) (?:message|information|facts?|passage|text|line)|\b(?:text|passage|line) (?:below|above|i (?:am )?past)"#
        let limited = #"(?:只|仅|按本|根据本|\b(?:only|solely|strictly|restrict yourself to|nothing else)\b)"#
        var read = false, files = false, methods = false, toolsOff = false
        var vetoedSource = false
        let clauses = text.replacingOccurrences(of:#"\.(?=\s)"#,with:"。",options:.regularExpression)
        for part in clauses.split(whereSeparator:{ "。！？,，;；!?\n".contains($0) }) {
            let clause = String(part)
            if has(clause, exclusive) || (has(clause,supplied) && has(clause,limited)),
               !has(clause,veto + #"(?:只|仅|use only|only use)"#) {
                self = .messageOnly
                return
            }
            // A prohibition applies to its object, not to a quoted example
            // or an unrelated directive in the next clause.
            if let stop = clause.range(of:veto,options:.regularExpression) {
                let object = String(clause[stop.upperBound...].prefix(60))
                if has(object,#"^(?:只|仅|(?:use )?only\b)"#) { continue }
                if has(object,tools) { toolsOff = true }
                if has(object,method) { methods = true }
                if !has(object,#"记忆|\b(?:memory|memories|notes?)\b"#),
                   has(object,lookup) || (has(object,assets) && has(object,#"其他|其它|别的|\bother\b"#)) ||
                    has(object,#"资料|记录|聊天|\b(?:find|chats?|conversations?|records?)\b"#) { vetoedSource = true }
                if has(object,assets) && (has(object,lookup) || has(object,use) || object.hasPrefix("去")) {
                    files = true
                }
                if has(object,lookup) && has(object,#"(?:任何(?:东西)?|\banything\b)"#) { toolsOff = true }
            } else if has(clause,lookup) || (has(clause,use) && has(clause,"(?:\(assets)|\(method)|\(tools))")) {
                read = true
            }
        }
        if toolsOff && methods { self = .noToolsOrMethods }
        else if toolsOff { self = .noTools }
        else if !read && (vetoedSource || has(text,#"^\s*(?:假设|假如|想象|imagine\b|suppose\b)|\bas plain text\b"#) ||
            (direct != original && has(text,#"润色|译|解释|改写|原文|\b(?:rewrite|summarize|edit|translate|rephrase|quote)\b"#))) {
            self = .messageOnly
        }
        else if files { self = .noDocuments }
        else if methods { self = .noMethods }
        else if has(text,#"^\s*(?:如何|怎么|怎样|how (?:can|do|would) (?:i|we) )\s*"# + use + ".{0,14}(?:" + method + "|" + tools + ")") ||
            (direct != original && !read &&
                has(text,#"\b(?:translate|rephrase|paraphrase|example|repeat|quote)\b|翻译|复述|示例|引文"#)) {
            self = .noDiscovery
        } else { self = .standard }
    }
}
