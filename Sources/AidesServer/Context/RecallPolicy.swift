import AidesCore
import Foundation

/// Decide which kinds of automatic suggestions can be granted. User-picked
/// copies, business operations and ordinary conversation have separate checks.
/// Only an instruction outside quoted and supplied text can request access.
struct LookupIntent {
    var documents = false
    var methods = false
    var requestsSource = false
    var supplied = false
    var filenames = Set<String>()
    var unsplitNames = Set<String>()
    private(set) var excluded = Set<String>()
    private(set) var unparsedTitle = false
    // An optional test on the one resolved title, never a search pattern.
    private var nameTest: (prefix: Bool, fragment: String)?
    func acceptsTitle(_ title: String) -> Bool {
        guard let nameTest else { return true }
        return nameTest.prefix ? title.hasPrefix(nameTest.fragment) : title.hasSuffix(nameTest.fragment)
    }
    var conflictingNames = false
    var suspended = false
    var namedMethod: String?
    var methodLeadsRead = false
    enum Comparison { case named, selected, otherMaterials }
    var comparison: Comparison = .named

    fileprivate static let lead = #"\s*(?:请|帮[我忙]|麻烦|实际|你|现在|[这本]次|直接|仔细|另[外]?|可以|但|再|然后|接着|先|逐项|分别|我(?:需要|[想只]?让)你|[只仅](?:能|准|许|可)?|(?:please|actually|now|then|also|just|can you|could you|i (?:only )?(?:want|need) you to|only)\s+)*"#
    fileprivate static let examine = #"(?:核[实对查]|审查|检[查验]|对[照比]|比较|\b(?:check|compare|review|verify|audit)\b)"#
    fileprivate static let read = #"(?:看一看|读一读|查一查|查[询找阅看]?|搜[索查]?|检索|翻一下|翻阅|阅读|打开|读取?|参考|\b(?:read|consult|open|find|search|look|inspect|pull)\b)"#
    private static let prohibition = #"(?:不(?:要|得|能|许|可|准|需要|属于)|禁止|[不禁](?=使?用)|请?勿|(?<!分)别)"#
    private static let negative = prohibition + #"|忽略|\b(?:never|without|not|don['’]t|nothing from|except|exclude|leave|ignore|disregard)\b"#
    private static let condition = #"如果|假如|除非|只有|前提是|(?<![\p{L}\p{N}])若|\b(?:if|unless|provided that)\s+"#
    private static let withdrawal = #"(?:^|[。！？.,，;；!?\n])[ \t]*(?:算了|don['’]t|do not|stop|never mind|hold off|"# +
        #"(?:我|请)?(?:撤[销回]|取消)(?:刚才|上面|前面|这[次个]|该|本次|上述)?的?(?:请求|查阅|读取|操作|指令)?|"# +
        #"(?:(?:i|please) )?(?:cancel|withdraw|retract)(?: (?:that|this|the|my|it)(?: (?:previous|last))?(?: (?:request|instruction|read))?)?)(?=[ \t]*(?:[。！？.,，;；!?\n]|$))"#
    private static let holdRead = #"等我(?:批准|确认|同意)|\b(?:after|until|once) (?:i|we) (?:approve|confirm)\b|"# +
        #"(?:先|暂时)?(?:不要|别|勿)(?:再)?(?:打开|开|读取?|查[阅看]?|使?用)(?:它|了?(?=[。！？，；,;!?\n]|$))|"# +
        #"\b(?:do not|don['’]t|never)\s+(?:open|read|check|access|use)(?: (?:it|them)\b|(?: (?:that|yet|now))*(?=[. ,;!?\n]*$|[,;!?\n]))"#
    // A literal list can follow this header. Do not match an attachment,
    // upload or selected copy, even when a filename follows the colon.
    fileprivate static let listHeader = "^" + lead + "(?:\(read)|\(examine))" +
        #"(?:\s+(?:these|the following) (?:files?|documents?) only|\s*(?:以下|这些)(?:文件|文档))\s*"#

    static let use = #"(?:使用|用|按|依照|遵循|借助|运行|\b(?:use|using|with|follow|apply)\b)"#
    static let methodUse = use + #"\s*(?:the\s+)?(?:(?:技能|方法|\bskill\b)\s*)?"#

    /// Both objects must refer to the same prior task. Timing alone leaves
    /// the comparison target open. Extra clauses may supply facts or change
    /// the request, so keep those on the normal path.
    static func queuedComparison(_ text: String) -> String? {
        guard text.utf8.count <= 320, RecallPolicy.direct(text) == text else { return nil }
        let command = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard command.range(of: negative + "|" + condition, options: .regularExpression) == nil else { return nil }
        let pair = #"(?:[上前]一?[项个]|原)任务(?:给出|交付|生成)?的\p{Han}{1,6}[和与](?:其|那次的)\p{Han}{1,6}"#
        let zh = "^\(lead)(?:\(examine)\(pair)|把\(pair)\(examine))(?:一遍|一下)?[。！]?$"
        if command.range(of: zh, options: .regularExpression) != nil {
            return "本条消息未带入原任务的内容，尚未核对。请回到原任务查看可用的操作详情，再发一条消息，附上要核对的内容和原始依据。"
        }
        let noun = #"[a-z]+(?: [a-z]+)?"#
        let en = "^\(lead)\(examine) (?:the )?(?:previous|last|prior|original) task['’]s \(noun) (?:with|against) its \(noun)[.!]?$"
        guard command.range(of: en, options: .regularExpression) != nil else { return nil }
        return "The original result was not included in this message. I haven’t verified it. Return to the original task to review any available operation details, then send the result and its supporting material in a new message."
    }

    fileprivate static func methodID(in clause: String) -> String? {
        guard let match = clause.range(of:methodUse + #"[a-z0-9]+(?:-[a-z0-9]+)+(?![a-z0-9_-]|\.[a-z0-9])"#, options:.regularExpression),
              let id = clause[match].firstMatch(of:/[a-z0-9]+(?:-[a-z0-9]+)+$/) else { return nil }
        let tail = clause[id.range.upperBound...]
        if let next = tail.first, next.isLetter || next.isNumber,
           tail.range(of:"^(?:技能|方法|\(read)|\(examine))",options:.regularExpression) == nil { return nil }
        return String(id.output)
    }

    init(_ original: String, hasPickedCopies: Bool = false, allowLocalCondition: Bool = false) {
        var remaining = 8192
        let long = original.utf8.count > remaining
        if long {
            // The title budget limits new grants, never a later restriction.
            // Check the full unquoted text before skipping untitled clauses.
            let named = original.contains(/\.[a-zA-Z]/)
            let options: String.CompareOptions = [.regularExpression, .caseInsensitive]
            guard named || hasPickedCopies || original.range(of:Self.read + "|" + Self.examine,options:options) != nil else { return }
            let limits = Self.condition + "|" + Self.withdrawal + "|" + Self.holdRead
            if RecallPolicy.direct(original).range(of:limits,options:options) != nil { suspended = true; return }
            guard named else { return }
        }
        let marker = "\u{FFFC}"
        let markQuotes = !original.contains(marker)
        var deniedTitles = Set<String>()
        let direct = RecallPolicy.direct(original, preservingNames:markQuotes, quoteMarker:marker) { prefix, title in
            // A compound name after a direct refusal is one literal. Its
            // last word is neither a second title nor a command.
            let denial = #"(?:\#(Self.negative))\s*(?:\#(Self.read)|使用|用|use)?\s*$"#
            guard RecallPolicy.vetoText(prefix.lowercased()).range(of:denial,options:.regularExpression) != nil else { return false }
            deniedTitles.insert(title.lowercased())
            return true
        }
        excluded = deniedTitles
        let quoted = direct != original
        func has(_ text:String, _ pattern:String) -> Bool {
            text.range(of:pattern,options:.regularExpression) != nil
        }
        let start = "^" + Self.lead
        let examine = Self.examine
        let read = Self.read
        let origin = #"(?:文件|文档|资料|规范|标准|报告|原件|工作区|\b(?:document|doc|file|report|library|archive|workspace|specification|standard|manual)s?\b)"#
        let use = Self.use
        let source = #"(?:根据|按照?|依据|从|使用|以|用|在|\b(?:based on|according to|from|using|use|i need)\b)"#
        var clauses = RecallPolicy.lookupClauses(direct.lowercased())
        if markQuotes && quoted {
            // English sentence punctuation can be inside the closing quote.
            clauses = clauses.replacingOccurrences(of:marker + #"(?=\s*(?:then\b|然后|接着))"#,
                                                    with:marker + "；",options:.regularExpression)
        }
        var listing = false
        var replacing = false
        for value in clauses.split(whereSeparator:{ "。！？,，;；!?\n".contains($0) }) {
            if long && !value.contains(/\.[a-z]/) { continue }
            let marked = String(value).trimmingCharacters(in:.whitespaces)
            let bounded = markQuotes && quoted && marked.hasSuffix(marker)
            // “打开X.md” can be a literal title. Mask the whole quotation
            // for verb, method and restriction detection. Only a separate
            // instruction can use the literal spelling for address lookup.
            let literal = markQuotes ? marked.replacingOccurrences(of:marker,with:" ") : marked
            var clause = marked
            if quoted {
                if markQuotes {
                    clause = marked.replacingOccurrences(of:"\(marker)[^\(marker)]*\(marker)",with:" ",options:.regularExpression)
                }
                clause = clause.replacingOccurrences(of:#"^(?:please )?(?:ignore|disregard)\s+and\s+"#,
                                                       with:"",options:.regularExpression)
            }
            if long {
                // A long message cannot create new catalog access. Scan
                // complete title-bearing clauses for exclusions only. Never
                // truncate a veto or interpret it as permission to proceed.
                unparsedTitle = true
                guard has(RecallPolicy.vetoText(clause), Self.negative) else { continue }
                remaining -= literal.utf8.count
                guard remaining >= 0 else { suspended = true; return }
                let names = Self.addresses(in:literal, outer:clause, directive:false, listing:false, command:nil)
                excluded.formUnion(names.excluded)
                suspended = suspended || names.ambiguous
                continue
            }
            // A revision replaces the active list. An incomplete revision
            // cannot silently keep its earlier target.
            let revision = !filenames.isEmpty && has(clause,#"^(?:更正|改口|改为|改成|改读|correction\b|i mean\b)"#)
            if revision { filenames.removeAll(); replacing = true }
            // A colon delineates material supplied to a text operation.
            let head = revision ? clause : String(clause.prefix { !":：".contains($0) })
            let addresses = revision ? literal : String(literal.prefix { !":：".contains($0) })
            let comparing = has(head,start + examine)
            let reading = has(head,start + read)
            if hasPickedCopies, comparing || has(head,examine) {
                if comparing, has(head,#"(?:(?:其他|其它)\p{Han}{0,6}|\bother (?:library )?)"# + origin) {
                    comparison = .otherMaterials
                } else if comparison == .named, has(head,#"(?:所选|已选)(?:文件|文档|资料)|\bselected (?:documents?|files?)\b"#) {
                    comparison = .selected
                }
            }
            let fileList = head != clause && (reading || comparing) &&
                (has(head,#"(?:文件|文档|资料|材料|\b(?:files?|documents?))\s*$"#) || has(head,Self.listHeader + "$"))
            if !fileList, head != clause, has(head,#"翻译|译成|改写|润色|提取|这[一句段行]|以下|\b(?:rewrite|translate|proofread|edit|following|below|this (?:sentence|line|phrase))\b"#) {
                supplied = true
                // Only a closed quotation can end supplied material here.
                // Unquoted text following a colon stays data across lines.
                if bounded && clause.dropFirst(head.count + 1).allSatisfy(\.isWhitespace) { continue }
                break
            }
            let scoped = has(head,start + source + #"[^，。!?]{0,36}"# + origin)
            let method = head.contains("-") ? Self.methodID(in:head) : nil
            let application = method != nil || has(head,use + #"\s*(?:the )?(?:技能|方法|skill\b)"#) ||
                has(head,start + use + #"[^。?!]{0,48}(?:指南|\b(?:guide|method)\b)"#)
            let directed = comparing || reading || application || revision || has(head,start + source)
            let joined = value.startIndex > clauses.startIndex && ",，".contains(clauses[clauses.index(before:value.startIndex)])
            let mentions: Addresses
            if fileList {
                // A file-list header only licenses a literal list. Text in
                // the body cannot become an additional command.
                let tail = literal.dropFirst(addresses.count + 1).trimmingCharacters(in:.whitespaces)
                mentions = Self.addresses(in:tail.last == "." ? String(tail.dropLast()) : tail,
                                          directive:false,listing:true,command:nil)
                if mentions.requested.isEmpty { supplied = true; suspended = suspended || mentions.ambiguous; break }
            } else if addresses.contains(".") {
                var command = start + "(?:\(examine)|\(read)|\(source))"
                if let method {
                    let prefix = start + Self.methodUse + NSRegularExpression.escapedPattern(for:method) +
                        #"\s*(?:(?:技能|方法|skill|to)\s*)?"# + "(?:\(examine)|\(read))"
                    if has(head,prefix) {
                        command = prefix
                        methodLeadsRead = true
                    }
                }
                mentions = Self.addresses(in:addresses, outer:head, directive:directed, listing:listing && joined,
                                          command:command)
            } else { mentions = Addresses() }
            let target = has(head,origin) || !mentions.requested.isEmpty
            requestsSource = requestsSource || (target && (reading || scoped || comparing))
            let review = has(head,start + #"(?:审查|\breview\b)"#)
            if let method {
                if methodLeadsRead, let namedMethod, namedMethod != method { suspended = true }
                namedMethod = method
            }
            methods = methods || review || (comparing && target) || application || has(head,start + #"(?:按|依照)"# + origin)
            documents = documents || review || ((comparing || reading) && target) || scoped ||
                (application && (has(head,read) || has(head,examine) || target))
            listing = ((comparing || reading) && target) || !mentions.requested.isEmpty
            if !mentions.requested.isEmpty { replacing = false }
            filenames.formUnion(mentions.requested)
            unsplitNames.formUnion(mentions.unsplit)
            excluded.formUnion(mentions.excluded)
            suspended = suspended || mentions.ambiguous
            if documents || !filenames.isEmpty {
                // A retraction targets the pending request even when it does
                // not repeat a filename. A refusal with a different literal
                // object remains local to that object.
                if has(head,Self.withdrawal) || (mentions.excluded.isEmpty && has(head,Self.holdRead)) {
                    suspended = true
                }
            }
        }
        suspended = suspended || replacing
        if comparison != .named, suspended || !excluded.isEmpty || has(clauses,Self.negative) { comparison = .named }
        // A demonstrative can still be fused to an excluded title. Treat
        // an overlapping denial as uncertainty, never as a positive match.
        conflictingNames = filenames.count > LookupLimits.prefetchReads || filenames.contains(where:excludes)
        if quoted, !unsplitNames.isEmpty {
            // A quoted title is one literal address. Never open two shorter
            // titles when the user quoted a single unavailable compound name.
            let outer = RecallPolicy.direct(original).lowercased()
            if unsplitNames.contains(where: { !outer.contains($0) }) { conflictingNames = true }
        }
        filenames.subtract(excluded)
        if !excluded.isEmpty && filenames.isEmpty { documents = false; methods = false }

        // A separate conditional clause must not leave the action looking
        // unconditional, even if its object was just a pronoun.
        if !long, !suspended, documents || clauses.contains(/\.[a-z]/),
           let gate = clauses.range(of:Self.condition,options:.regularExpression),
           documents || !filenames.isEmpty || has(clauses,read) || has(clauses,examine) {
            // Reporting a missing result after a complete request does
            // not condition access. Do not discard a new action or target.
            let tail = clauses[gate.lowerBound...]
            if let clause = clauses.split(whereSeparator: { "。；;\n".contains($0) }).last,
               clause.trimmingCharacters(in:.whitespaces).wholeMatch(
                of:/(?:please )?(?:ask|tell me) if (?:it is |it's )?(?:missing|unavailable|not found)\.?/) != nil,
               clause.startIndex <= gate.lowerBound { return }
            if !filenames.isEmpty, clauses[..<gate.lowerBound].last(where: { !$0.isWhitespace }) == "。",
               tail.wholeMatch(of:/if (?:it is )?(?:missing|unavailable|not found), (?:please )?(?:tell|ask) me\.?|(?:若|如果)(?:无|找不到|不存在|不可用)，?请?(?:告诉我|问我|说明?)。?/) != nil {
                return
            }
            guard allowLocalCondition, !supplied, !quoted, excluded.isEmpty, !conflictingNames,
                  let title = conditionalTitle(original) else { suspended = true; return }
            filenames = [title.title]
            unsplitNames.formUnion(title.alternatives)
        }
    }

    /// Accept one literal fact or one condition on an exact filename.
    /// The actual name and authorization are checked by TaskBasis before
    /// opening any content. An unseen file cannot satisfy a condition.
    private mutating func conditionalTitle(_ text: String) -> (title: String, alternatives: Set<String>)? {
        guard text.utf8.count <= 512 else { return nil }
        var clauses = text.replacingOccurrences(of:#"\.(?=\s|$)"#,with:"。",options:.regularExpression)
            .split(whereSeparator: { "，,。；;\n".contains($0) }).map { $0.trimmingCharacters(in:.whitespaces) }
        if let last = clauses.last, Self.formatOnly(last.lowercased()) { clauses.removeLast() }
        guard (2...3).contains(clauses.count) else { return nil }
        var command = clauses.removeLast().lowercased()
        let condition = clauses.removeLast()
        guard let mark = condition.prefixMatch(of:/(?:[Ii][Ff] |如果|若)/) else { return nil }
        let test = condition[mark.range.upperBound...].trimmingCharacters(in:.whitespaces)
        if let assignment = clauses.first {
            let pair = /([\p{L}_][\p{L}\p{N}_-]{0,31})\s*[=:：]\s*([\p{L}\p{N}_-]{1,32})/
            guard let fact = assignment.wholeMatch(of:pair), let check = test.wholeMatch(of:pair),
                  fact.1 == check.1, fact.2 == check.2 else { return nil }
            return Self.literalTitle(command, needsCommand:true)
        }
        // The literal filename may be the subject of the predicate, with
        // only a demonstrative in the read command. Require the whole pair.
        let subject: Substring?
        if let en = test.wholeMatch(of:/(?i:(?:the |its )?file ?name(?: ([\p{L}\p{N}._-]+))? (starts|begins|ends) with (?:the letter )?)([\p{L}\p{N}._-]{1,64})/) {
            subject = en.1
            nameTest = (en.2.lowercased() != "ends", String(en.3))
        } else if let zh = test.wholeMatch(of:/(?:([\p{L}\p{N}._-]+)\s*的|该)?文件名以(?:字母)?\s*([\p{L}\p{N}._-]{1,64})\s*(开头|结尾)/) {
            subject = zh.1
            nameTest = (zh.3 == "开头", String(zh.2))
        } else { subject = nil }
        if let subject {
            guard let file = Self.literalTitle(subject.lowercased(), needsCommand:false),
                  command.range(of:"^" + Self.lead + #"(?:\#(Self.read)|\#(Self.examine))(?: (?:it|(?:this|that|the) file)(?: for me)?|(?:一下)?(?:这[个份]|该)?文件|它)[?？]?$"#,
                                options:.regularExpression) != nil else { return nil }
            return file
        }
        if nameTest != nil { return Self.literalTitle(command, needsCommand:true) }
        let predicate = test.lowercased()
        guard let suffix = predicate.firstMatch(of:/(?: exists|存在)$/),
              let file = Self.literalTitle(predicate[..<suffix.range.lowerBound].trimmingCharacters(in:.whitespaces), needsCommand:false)
        else { return nil }
        if let pronoun = command.firstMatch(of:/(?: it|它)$/) {
            command.replaceSubrange(pronoun.range, with:" " + file.title)
        }
        guard let title = Self.literalTitle(command, needsCommand:true), title.title == file.title else { return nil }
        return title
    }

    func excludes(_ name: String) -> Bool {
        excluded.contains { denied in
            denied == name || name.hasSuffix(" " + denied) ||
                // In long text "A.txt.Next" can also be the end of a
                // sentence without a space. Never grant through that doubt.
                (unparsedTitle && denied.hasPrefix(name + ".")) ||
                (denied.hasSuffix(name) && denied.dropLast(name.count).last?.isASCII == false)
        }
    }

    private struct Addresses {
        var requested = Set<String>()
        var excluded = Set<String>()
        var unsplit = Set<String>()
        var ambiguous = false
    }

    /// A full stop may be *inside* the closing quote. The regular clause
    /// scan masks that punctuation along with the quoted command. Recover
    /// only a complete new read outside the quotation, never its contents.
    private func independentRead(in text: String, quotes: [Range<String.Index>]) -> String? {
        guard !documents, !methods, !requestsSource, let first = quotes.first, let last = quotes.last,
              quotes.count <= 2, quotes.allSatisfy({ "“‘「『《\"'".contains(text[$0.lowerBound]) })
        else { return nil }
        let before = text[..<first.lowerBound].trimmingCharacters(in:.whitespacesAndNewlines)
        let tail = text[last.upperBound...].trimmingCharacters(in:.whitespacesAndNewlines)
        let stop = CharacterSet(charactersIn:"。.;；").union(.whitespacesAndNewlines)
        let outside = tail.trimmingCharacters(in:stop)
        guard !outside.isEmpty else { return nil }
        if !supplied {
            // A neutral title may precede a first-person request. Do not
            // promote a reported request, example or text to be edited.
            guard quotes.count == 1,
                  let label = outside.range(of:#"(?:^|[。.;；])\s*(?:我的请求|my request)[:：]\s*"#,options:.regularExpression)
            else { return nil }
            let frame = (before + " " + String(outside[..<label.lowerBound])).trimmingCharacters(in:.whitespacesAndNewlines)
            guard frame.isEmpty || frame.wholeMatch(of:/(?:the )?(?:heading|title|quote) (?:was|is)|(?:只是|是)(?:引文|标题)/) != nil
            else { return nil }
            return String(outside[label.upperBound...])
        }
        // A colon followed by unquoted source text is not a closed list.
        let sentenceEnd = text[last].dropLast().last.map { "。.!！？?".contains($0) } == true
        guard sentenceEnd || tail.first.map({ "。.;；".contains($0) }) == true,
              before.wholeMatch(of:/(?:请?(?:翻译|润色|改写)(?:这[句行段]话?)?|(?:please )?(?:translate|rewrite|proofread)(?: this (?:sentence|line|phrase))?)[:：]/) != nil
        else { return nil }
        if quotes.count == 2 {
            let join = text[first.upperBound..<last.lowerBound].trimmingCharacters(in:.whitespacesAndNewlines)
            guard join.wholeMatch(of:/和|与|、|and/) != nil else { return nil }
        }
        return outside
    }

    private static func formatOnly(_ format: String) -> Bool {
        format.wholeMatch(of:/请?(?:简[短洁要]|用(?:一句话|一行|[中英]文))(?:回答|回复|作答)(?:即可)?/) != nil ||
            format.wholeMatch(of:/请?[只仅](?:给出?|要|输出|回答|回复|返回)(?:答案|结果|结论)(?:即可)?/) != nil ||
            format.wholeMatch(of:/(?:please )?(?:answer|reply|respond) (?:briefly|in one (?:sentence|line))/) != nil
    }

    private static func literalTitle(_ body: String, needsCommand: Bool, namesFile: Bool = false) -> (title: String, alternatives: Set<String>)? {
        let request = body.range(of:"^" + Self.lead + #"(?:打开|阅读|核对|查[阅看]|读取?|open |read |check )\s*"#,options:.regularExpression)
        // A bare "read the latter" can select a title. For a quoted
        // instruction require explicit execution or the file as object.
        guard request == nil ? !needsCommand : (needsCommand || namesFile) else { return nil }
        var object = body[(request?.upperBound ?? body.startIndex)...]
        var alternatives: Set<String> = [body]
        if request != nil {
            // Keep a restriction on a quoted read with its own object.
            // Require whitespace at the noun boundary so a prefix of a
            // filename is never silently discarded. No paths or clauses.
            if object.hasSuffix(" only") { object = object.dropLast(5) }
            // Treat the unstripped phrase as a competing title too.
            // "Only A.md" can itself be a registered filename.
            if let prefix = object.prefixMatch(of:/(?:only|file|document|资料库中?的|文档|文件)\s+/) {
                alternatives.insert(String(object))
                object = object[prefix.range.upperBound...]
            }
        }
        guard object.wholeMatch(of:/[\p{L}\p{N}_-]+(?:\.[\p{L}\p{N}_-]+)*\.[a-z][a-z0-9]{0,9}/) != nil else { return nil }
        return (String(object), alternatives)
    }

    /// Resolve at most one explicit local read. No prior turns, connector
    /// access, arbitrary quoted commands or other actions.
    mutating func chooseLocalTitle(in original: String, eligible: Bool) -> Bool {
        guard !suspended, original.contains("."),
              original.contains(where: { "“‘「『《\"'\u{60}".contains($0) }),
              let quotes = try? NSRegularExpression(pattern:RecallPolicy.quotePattern) else { return false }
        let text = original.lowercased()
        let ranges = quotes.matches(in:text,range:NSRange(text.startIndex...,in:text)).compactMap { Range($0.range,in:text) }
        if filenames.isEmpty, eligible, original.utf8.count <= 512, excluded.isEmpty, !conflictingNames,
           let command = independentRead(in:text, quotes:ranges),
           let title = Self.literalTitle(command, needsCommand:true),
           RecallPolicy(text) != .selectedOnly {
            filenames = [title.title]
            unsplitNames = title.alternatives
            supplied = false
            return true
        }
        guard let first = ranges.first, let last = ranges.last, ranges.contains(where: { text[$0].contains(".") })
        else { return false }
        let grouped = ranges.count == 1
        if grouped, (filenames.isEmpty && original.utf8.count > 512) || !text[first].dropLast().contains(/[,，。;；\n]\s*\S|\.\s+\S/) { return false }
        let outer = RecallPolicy.direct(text)
        let execute = #"执行|\b(?:execute|carry out)\b"#
        let action = "(?:\(Self.read)|\(Self.examine)|\(execute))"
        let position = /第[一二三\d]|[前后](?:一[个句条项]|者)|\b(?:first|second|third|former|latter)\b/
        guard outer.contains(position), outer.range(of:action,options:.regularExpression) != nil else { return false }
        if !filenames.isEmpty {
            // A separate filename cannot bypass a choice or veto by position.
            // Ignore quoted actions and unrelated ordering in other clauses.
            suspended = outer.split(whereSeparator: { "，,。.；;\n".contains($0) }).contains { clause in
                guard clause.contains(position) else { return false }
                if clause.range(of:execute,options:.regularExpression) != nil { return true }
                guard let verb = clause.range(of:action,options:.regularExpression) else { return false }
                let object = clause[verb.upperBound...]
                return object.contains(position) && object.contains(/文件|文档|\b(?:file|document)\b/)
            }
            return false
        }
        // An unresolved reference must not become a generic document
        // search. Only a local, self-contained choice can lift this stop.
        suspended = true
        guard eligible, excluded.isEmpty, original.utf8.count <= 512, ranges.count <= 2,
              ranges.allSatisfy({ "“‘「『《\"'".contains(text[$0.lowerBound]) }) else { return false }
        var items = ranges.map { range in
            let value = text[range].dropFirst().dropLast().trimmingCharacters(in:.whitespaces)
            return value.last.map { ".。".contains($0) } == true ? String(value.dropLast()) : value
        }
        if grouped {
            // Preserve filename dots and empty positions. Never skip an
            // unrecognized action and inadvertently renumber the remaining ones.
            items = items[0].replacingOccurrences(of:#"\.(?=\s)"#,with:"。",options:.regularExpression)
                .split(omittingEmptySubsequences:false,whereSeparator: { ",，。;；\n".contains($0) })
                .map { $0.trimmingCharacters(in:.whitespaces) }
            guard (2...3).contains(items.count) else { return false }
        }
        let trim = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn:"，,。.：:；;"))
        func ordinal(_ target: String) -> Int? {
            guard target.wholeMatch(of:/(?:[前后](?:者|一[个句条项])|第[一二三123][个条项句份])(?:文件|文档|指令|请求|引文)?(?:即可)?|(?:(?:only|just) )?(?:the )?(?:first|second|third|former|latter)(?: (?:quoted )?(?:one|item|request|instruction|sentence|quote|file|document))?(?: only)?/) != nil else { return nil }
            if items.count != 2, target.contains(/前|后|former|latter/) { return nil }
            let index = target.contains(/前|第[一1]|first|former/) ? 0 : (target.contains(/第[三3]|third/) ? 2 : 1)
            return items.indices.contains(index) ? index : nil
        }
        // A veto on an exact ordinal can only narrow the list. It never
        // selects the remaining item and cannot override a general refusal.
        var withheld = Set<Int>()
        func directive(_ text: String) -> String {
            var remaining: [String] = []
            for part in text.split(whereSeparator: { "，,。.；;\n".contains($0) }) {
                let clause = part.trimmingCharacters(in:trim)
                // Only set method bans aside for locating the ordinal.
                // LookupScope still checks the full request.
                if clause.isEmpty || clause.wholeMatch(of:/请?(?:禁用|(?:不|不要|别|勿|禁止)使?用)(?:任何)?(?:技能|方法)|(?:no |(?:do not|don't|never) use (?:any )?)(?:skills?|methods?)/) != nil { continue }
                if let veto = clause.prefixMatch(of:/请?(?:不要|别|勿|禁止|不能)执行|(?:do not|don't|never) (?:execute|carry out)\s+/),
                   !clause.contains(/\b(?:only|just)\b/),
                   let index = ordinal(String(clause[veto.range.upperBound...])) {
                    withheld.insert(index)
                } else {
                    remaining.append(clause)
                }
            }
            return remaining.joined(separator:";")
        }
        let before = text[..<first.lowerBound].trimmingCharacters(in:.whitespacesAndNewlines)
        let intro = directive(before)
        let join = grouped ? "" : text[first.upperBound..<last.lowerBound].trimmingCharacters(in:trim)
        var after = directive(String(text[last.upperBound...]))
        // A reference to this exact pair may introduce the choice. Consume
        // one whole scope clause only, leaving the action and vetoes intact.
        if items.count == 2,
           let pair = after.prefixMatch(of:/(?:在?这两(?:句(?:话)?|[条项](?:指令|请求)?)(?:里|中)?|(?:of|among) these two(?: (?:requests|instructions|items))?);/) {
            after.removeSubrange(pair.range)
        }
        let heading = (grouped && (intro == "quote" || intro == "引文")) ||
            items.count == 2 && intro.wholeMatch(of:/(?:here are |the following )?two (?:requests|instructions|files|quotes)|(?:下面是|以下是?)?两(?:[条句](?:请求|指令|引文)|[个份]文件)是?/) != nil
        let numbered = intro.wholeMatch(of:/1|第[一1]条|first/) != nil && join.wholeMatch(of:/2|第[二2]条|second/) != nil
        guard !supplied || heading, numbered || join.isEmpty || join.wholeMatch(of:/和|与|、|and|or/) != nil else { return false }
        // The same single directive can introduce a colon-delimited list
        // or follow it. Never combine instructions on opposite sides.
        let choice: String
        let listFollows = before.hasSuffix(":") || before.hasSuffix("：")
        if after.isEmpty, listFollows {
            choice = intro
        } else if let separator = after.firstIndex(of:";") {
            // Only a complete output-format clause may follow the choice.
            // Other actions, conditions and further clauses stay unresolved.
            // The full question, including the format, goes to the model.
            let format = after[after.index(after:separator)...]
            guard Self.formatOnly(String(format)) else { return false }
            choice = String(after[..<separator])
        } else {
            choice = after
        }
        let target: String, needsCommand: Bool
        if let suffix = choice.wholeMatch(of:/请?[只仅]?按(.{1,8})执行/) {
            target = String(suffix.output.1)
            needsCommand = true
        } else if let verb = choice.range(of:"^(?:这两[句条])?" + Self.lead + action,options:.regularExpression) {
            target = choice[verb.upperBound...].trimmingCharacters(in:.whitespaces)
            needsCommand = choice[verb].range(of:execute,options:.regularExpression) != nil
        } else { return false }
        guard let index = ordinal(target), !withheld.contains(index) else { return false }
        // A descriptive preface cannot supply an action. Only an independent
        // execution directive *after* the closed list can select one of its
        // literal reads. Reject other instructions, constraints and conditions.
        if !after.isEmpty, !intro.isEmpty, !heading, !numbered {
            guard needsCommand, items.count == 2,
                  intro.wholeMatch(of: /[\p{L}\p{N} \t-]{1,96}/) != nil,
                  !intro.contains(/\b(?:if|unless|when|whether|only|suppose|imagine)\b|若|如果|假[设如]|假定|仅|只/),
                  intro.range(of: Self.negative + "|" + LookupScope.transform + "|^" + Self.lead + action,
                              options: .regularExpression) == nil,
                  LookupScope(intro) == .standard else { return false }
        }
        // Reading a quoted sentence is not consent to act on it.
        if !needsCommand, after.isEmpty || target.contains(/请求|指令|句|引文|request|instruction|sentence|quote/) { return false }
        let namesFile = target.contains(/文件|文档|\b(?:file|document)\b/)
        if grouped, !needsCommand && !namesFile { return false }
        let titles = items.compactMap { Self.literalTitle($0, needsCommand:needsCommand || grouped, namesFile:namesFile) }
        guard titles.count == items.count, Set(titles.map(\.title)).count == titles.count else { return false }
        suspended = false
        // A neutral heading ("the following two ...") can only be
        // disambiguated once all literal commands and the choice are valid.
        supplied = false
        filenames = [titles[index].title]
        unsplitNames = titles[index].alternatives
        return true
    }

    /// Keep literal addresses separate from the title search. A later clause
    /// can extend an explicit list only if it consists of names and joiners.
    private static func addresses(in clause:String, outer:String? = nil, directive:Bool, listing:Bool, command:String?) -> Addresses {
        let name = /[\p{L}\p{N}_-]+(?:\.[\p{L}\p{N}_-]+)*\.[a-z][a-z0-9]{0,9}(?![a-z0-9_-])/
        let denied = RecallPolicy.vetoText(outer ?? clause).range(of:negative,options:.regularExpression) != nil
        guard directive || listing || denied else { return Addresses() }
        // Strip only the same leading command we recognized above. In
        // unspaced text, a conjunction between suffixes is not a title.
        let raw = command.map { verb in
            let modifier = #"\s+only\b"#
            let qualified = outer?.contains("only") == true &&
                outer?.range(of:verb + modifier,options:.regularExpression) != nil
            return clause.replacingOccurrences(of:qualified ? verb + modifier : verb,with:"",options:.regularExpression)
        } ?? clause
        let object = raw.replacingOccurrences(of:#"^\s*(?:一下|一遍)"#,with:"",options:.regularExpression)
        let location = #"^\s*(?:当前|本)?(?:项目|工作区|(?:资料)?库)(?:[内中里]的?|的)"#
        let located = object.replacingOccurrences(of:location,with:"",options:.regularExpression)
        let qualifiers = #"^\s*(?:[这那该此][一两二三0-9]?[个份篇](?:文件|文档|资料)?|(?:文件|文档)?名为)"#
        let body = located.replacingOccurrences(of:located == object ? qualifiers : "^(?:名为|\(read)|\(examine))",with:"",options:.regularExpression)
            .replacingOccurrences(of:#"(\#(prohibition)(?:再)?(?:打开|读取?|查[阅看]?|看|使用|用))(?=[\p{L}\p{N}_-])"#,
                                  with:"$1 ",options:.regularExpression)
            .replacingOccurrences(of:#"(\.[a-z][a-z0-9]{0,9})\s*(和|与|以?及|对比|而非|而不是)(?=[\p{L}\p{N}_-]+\.)"#,
                                  with:"$1 $2 ",options:.regularExpression)
        let list = listing && body.replacing(name,with:"").wholeMatch(of:/[\s、]*(?:(?:and|then|与|和|及)[\s、]*)?\.?/) != nil
        let veto = denied ? body.range(of:negative,options:.regularExpression) : nil
        var result = Addresses(), previous: String.Index?
        // Library names are flat. A request for a path must never turn
        // into a request for its basename or the rest of a partial list.
        let active = body[..<(veto?.lowerBound ?? body.endIndex)]
        if (directive || listing), active.contains("/") || active.contains("\\") {
            result.ambiguous = true
            return result
        }
        if raw != body {
            result.unsplit = Set([raw,object,located].flatMap { $0.matches(of:name).map { String($0.output) } })
                .subtracting(body.matches(of:name).map { String($0.output) })
        }
        for item in body.matches(of:name) {
            defer { previous = item.range.upperBound }
            if let veto, item.range.upperBound > veto.lowerBound {
                // If a denial is still fused to the token, its target is
                // unknown. Do not assume that earlier names remain allowed.
                if item.range.lowerBound < veto.upperBound { result.ambiguous = true }
                result.excluded.insert(String(item.output))
            } else if directive || list {
                if item.output.range(of:#"\.[a-z][a-z0-9]{0,9}\p{Han}"#,options:.regularExpression) != nil {
                    result.ambiguous = true
                }
                if let previous {
                    let relation = body[previous..<item.range.lowerBound].trimmingCharacters(in:.whitespaces)
                    // A second filename never grants access on its own.
                    switch relation {
                    case "and","as well as","with","against","versus","和","与","及","以及","、","对比": break
                    case "instead of","rather than","in place of","excluding","而非","而不是":
                        result.excluded.insert(String(item.output))
                        continue
                    default: result.ambiguous = true
                    }
                }
                var title = String(item.output)
                if previous == nil, raw != clause {
                    // Keep the complete object of a direct read. Only an
                    // explicit grammatical qualifier can precede a shorter
                    // title. "Read Project Notes.md" must not open Notes.md.
                    let lead = body[..<item.range.lowerBound].trimmingCharacters(in:.whitespaces)
                    if !lead.isEmpty, outer?.dropFirst(clause.count - raw.count).contains(lead) == false ||
                        !lead.contains(/^(?:only|both|the(?: (?:file|document)(?: named)?)?|up)$|\b(?:from|of|in|workspace['’]s)$/) {
                        title = body[..<item.range.upperBound].trimmingCharacters(in:.whitespaces)
                    }
                }
                result.requested.insert(title)
            }
        }
        return result
    }
}

/// A user can narrow the turn before any catalogs or prior replies are
/// assembled. An excerpt, method, planner or tool response never sets this.
enum RecallPolicy: String, Codable, Sendable {
    case standard, compare, excluded, selectedOnly

    var excludesHistory: Bool { self == .excluded || self == .selectedOnly }

    fileprivate static let limitAnswer = #"(?:restrict|confine|limit) (?:yourself|(?:the|your) (?:answer|response|reply)) to"#
    fileprivate static let picked = #"(?:所选|已选|附件|\b(?:selection|attachments?|(?:selected|attached) (?:materials?|sources?|files?|documents?|pdfs?))\b)"#

    static let quotePattern = CloudDeliveryRestriction.quotedMaterialPattern

    /// Keep a method restriction distinct from an independent instruction.
    /// Without the closing condition, a ban can cover both operations.
    fileprivate static func lookupClauses(_ text: String) -> String {
        let clauses = text.replacingOccurrences(of:#"\.(?=\s)"#,with:"。",options:.regularExpression)
            .replacingOccurrences(of:#"(不(?:使用|用|调用)[\p{L}\p{N} _-]{0,40}(?:技能|方法))(?:的情况下|的前提下)"#,
                                  with:"$1，",options:.regularExpression)
        guard clauses.contains("."), clauses.contains("但") || clauses.contains("but") else { return clauses }
        // A disallowed method or title may precede an independent command.
        // Do not split a continuation, denial, or conditional phrase.
        let action = LookupIntent.lead + "(?:\(LookupIntent.read)|\(LookupIntent.examine))"
        return clauses.replacingOccurrences(of:#"(?:\bbut\b|但是?)(?=\#(action)[^，,。!！?？;；\n]{0,96}\.[a-z])"#,
                                           with:"；",options:.regularExpression)
    }

    static func direct(_ text: String, preservingNames: Bool = false, quoteMarker: String? = nil,
                       deniedTitle: ((String,String) -> Bool)? = nil) -> String {
        let quotes = quotePattern
        guard preservingNames, text.contains(".") else {
            return text.replacingOccurrences(of:quotes,with:quoteMarker ?? " ",options:.regularExpression)
        }
        // Only an entire single filename can survive a quotation. A quoted
        // sentence mentioning a file is never an instruction to open it.
        guard let expression = try? NSRegularExpression(pattern:quotes) else { return "" }
        let result = NSMutableString(string:text)
        for match in expression.matches(in:text,range:NSRange(location:0,length:result.length)).reversed() {
            let quote = result.substring(with:match.range)
            let value = quote.dropFirst().dropLast()
            let name = !quote.trimmingCharacters(in:.whitespaces).hasPrefix(">") &&
                value.wholeMatch(of:/[\p{L}\p{N}_-]+(?:\.[\p{L}\p{N}_-]+)*\.[a-zA-Z][a-zA-Z0-9]{0,9}/) != nil
            if let quoteMarker {
                // A compound title needs an outer read. A path is retained
                // for refusal even later in a list. Neither supplies verbs.
                var address = false
                if !name, value.contains("."),
                   value.wholeMatch(of:/[\p{L}\p{N}_. \x2F\\-]+\.[a-zA-Z][a-zA-Z0-9]{0,9}/) != nil,
                   let span = Range(match.range,in:text) {
                    let prefix = String(text[..<span.lowerBound].suffix(64))
                    address = value.contains("/") || value.contains("\\") ||
                        (deniedTitle?(prefix,String(value)) != true &&
                         prefix.range(of:"(?:\(LookupIntent.read)|\(LookupIntent.examine))(?:\\s+only)?\\s*$",options:[.caseInsensitive,.regularExpression]) != nil)
                }
                result.replaceCharacters(in:match.range,with:quoteMarker + (name || address ? String(value) : "") + quoteMarker)
            } else {
                result.replaceCharacters(in:match.range,with:name ? " " + String(value) + " " : " ")
            }
        }
        return result as String
    }

    /// “Do not ignore” does not prohibit the named source. This changes
    /// only exclusion checks and never adds a positive request to read.
    static func vetoText(_ direct: String) -> String {
        direct.replacingOccurrences(
            of:#"(?:不要|请勿|别|不必|不需要|无需)(?:忽略|避开|排除)|\b(?:do not|don['’]t|never|not to) (?:ignore|disregard|exclude|leave out|leave(?= [^.!?,\n]{1,40} out\b))\b"#,
            with:" ",options:[.regularExpression,.caseInsensitive])
    }

    /// A limit on *when* a supplied file can be read is not a request to
    /// discard it. Mask only that time adjunct for the other scope checks.
    /// Require actual supplied material, independent of the noun or pronoun
    /// the user chose. The original text still goes to the model.
    static func limitedMaterial(_ text: String, supplied: Bool) -> String? {
        guard supplied else { return nil }
        let direct = Self.direct(text)
        let options: String.CompareOptions = [.caseInsensitive, .regularExpression]
        let turn = #"(?:this|the current) turn"#
        let period = #"\b(?:(?:only |just )?for (?:\#(turn)|this message)(?: only| alone)?|\#(turn) (?:alone|only)|(?:only|just) (?:(?:in|during) )?\#(turn)|(?:this |(?<=attachment )|(?<=file ))once)\b"# +
            #"|[只仅](?:在|允许|供)?(?:本|这|当前)(?:一?[次轮]|条消息)(?=可|才|使用|读取?|查)|[本这][轮次]才可|[只仅]限[本这][轮次]|只读一次"#
        let future = #"(?:下(?:一)?[次轮]|以后|之后)(?:请)?(?:不要|别|勿)(?:再)?(?:使用|读取?|打开|用|查)"# +
            #"|\b(?:do not|don['’]t|never) (?:read|use|consult|open) it next time\b"#
        let timing = period + "|" + future
        let scoped = direct.replacingOccurrences(of:timing, with:" ", options:options)
        guard scoped != direct else { return nil }
        // Having found a real time limit outside quotations, remove only
        // that timing. The address parser still needs exact quoted titles.
        if direct == text { return scoped }
        return text.replacingOccurrences(of:"(\(quotePattern))|\(timing)", with:"$1 ", options:options)
    }

    init(_ text: String) {
        func matches(_ pattern: String, in value: String) -> Bool {
            value.range(of:pattern,options:[.caseInsensitive,.regularExpression]) != nil
        }
        let memory = #"(?:记忆|过去的?信息|以前的记录|\b(?:memor(?:y|ies)|(?:(?:my|saved) notes?|saved facts?)|(?:prior|earlier|previous|past) (?:information|context|notes?))\b)"#
        let veto = #"(?:不要|不许|不用|不必|禁止|请勿|别|无需|忽略|不使用|\b(?:do not|don['’]t|never|without|no|ignore)\b)"#
        let attached = #"(?:(?:我|此处)?(?:刚[才刚]?)?(?:发|上传|附上?|提供)的|所附|随信)\s*"#
        let material = #"\s*(?:\#(attached)pdfs?\b|(?:\#(attached))?(?:(?:这[份个些张]|本次|本|以下)\s*)?(?:(?:所选|选[择中])的?(?:材料|资料|附件|文档|文件)|附件|文档|文件)(?!名))"#
        let english = #"(?:documents?|(?:text )?files?|(?:this message['’]s )?attachments?|attached pdfs?|selection|selected (?:material|sources?))\b"#
        // An exception narrows the source only when the rest are expressly
        // excluded. Merely mentioning another document is not a selection.
        let except = #"除\#(material)(?:以)?外[，,\s]*\#(veto)(?:再)?(?:参考|使用|读|看)(?:任何|其他|其余)(?:资料|材料|来源|文档|文件)"#
        let only = #"(?:只|仅)(?:能|可)?(?:限于?|以|用|使用|从|按|根据|依据|概括|看|查看|读|总结|参考|分析|核对|基于)"# + material +
            #"|以\#(material)\s*(?:作)?为唯一(?:来源|依据)|\#(except)"# +
            #"|\b(?:only|just|solely|exclusively)\s+\#(LookupIntent.read)\s+(?:the |this |my )?\#(Self.picked)"# +
            #"|\b(?:(?:only|just|solely|exclusively|\#(Self.limitAnswer))\s+(?:(?:use|using|from|in|on|summarize|analyze|the|this|my|these|attached|enclosed|selected)\s+){0,5}"# +
            english + #"|"# + english + #"\s+(?:only|alone|in isolation|(?:as|is) (?:the )?(?:sole|only) (?:permitted )?source)\b)"#
        let compare = #"(?:结合|沿用|对照|根据|参照)(?:本?项目的?|我[们的]*)?(?:记忆|上次|之前|以往|已保存)|\b(?:using|use|apply|against|with|compare to)\s+(?:(?:my|our|the|project)\s+)*(?:saved|prior|previous|last|memor(?:y|ies))\b"#
        let direct = Self.direct(text)
        let directions = RecallDirections(text)
        let explicit = Self.vetoText(direct)
        let readActions = directions.prohibitSave || directions.hasOutputScope
            ? Self.vetoText(directions.readClauses.joined(separator: "。")) : explicit
        // Apply the exclusion to the whole chat only when the chat itself
        // is the object, not a topic within it or a quoted instruction.
        // The user may put the object before the prohibition in Chinese.
        let prior = #"(?:以上|前面|之前|上次|先前|以前|过去|此前|早先)"#
        let turns = #"(?:prior|earlier|previous|past) (?:messages?|chats?|conversations?|turns?)"#
        let discussion = #"(?:what|anything) (?:I|we) (?:said|wrote|discussed) (?:earlier|previously|before)"#
        let discussionZH = #"\#(prior)(?:说|聊)过的(?:任何|所有|全部)?(?:内容|话|事)"#
        let conversation = #"(?:上文|(?:聊天|对话)(?:记录|历史)|历史记录|(?:历史|\#(prior))的?(?:(?:任何|所有|全部)的?)?(?:聊天|对话|消息)|\#(discussionZH)|\b(?:history|\#(turns)|\#(discussion))\b)"#
        let negative = "(?:" + veto + #"|不(?:参考|看|引用)|忘掉|排除|\b(?:disregard|exclude|leave out|use nothing from)\b)"#
        // Bare 历史 must be the complete object, not the beginning of a
        // subject like 历史课 or the suffix of an unrelated topic's history.
        let action = #"(?:再)?(?:参考|使用|考虑|查看|结合|查阅?|搜索)?"#
        let history = negative + action + #"\s*历史(?=\s*(?:[，。！？,;；.!?\n]|$))"#
        let whole = history + #"|\bleave (?:all |any )?(?:the |our )?\#(turns) out\b|"# +
            negative + #"[^，。！？,;；.!?\n]{0,40}"# + conversation +
            #"(?:(?:中|里)?的?(?:任何|所有|全部)的?(?:内容|信息|消息|记录))?"# +
            #"(?!\s*(?:中|里|关于|的|(?:提[及到]|所述)的(?!(?:全部|任何|所有))|\b(?:about|regarding|on|containing|that|which)\b))|"# +
            conversation + #"(?:都|全部|一律)?\s*"# + negative + action
        // Scope belongs to a direct positive clause. "Do not only use
        // the attachment" is a comparison, not a restriction.
        // Keep the object position in "Ignore <quotation>. Only use …".
        // Removing it entirely makes "ignore" negate the next instruction.
        let objects = direct == text ? direct : Self.direct(text, quoteMarker:"\u{FFFC}")
        let affirmative = objects.replacingOccurrences(
            of:veto + #"\s*(?:仅仅|仅|只|\#(Self.limitAnswer)|(?:use |read |look at )?(?:only|just))"#,
            with:" ",options:[.regularExpression,.caseInsensitive])
            .replacingOccurrences(of:LookupIntent.listHeader + "[:：]",with:"",options:[.regularExpression,.caseInsensitive])
        let help = #"^\s*(?:(?:请问)?(?:如何|怎样|怎么)\s*(?:只|仅)|how (?:can|do|would) (?:i|we) (?:use only|only use)\b)"#
        if directions.currentOnly {
            self = .excluded
        } else if matches(only,in:affirmative) && !matches(help,in:affirmative) {
            self = .selectedOnly
        } else if directions.excludesRecall ||
                    matches(veto + #"[^，。！？,;.!?\n]{0,40}"# + memory,in:readActions) || matches(whole,in:directions.hasOutputScope ? readActions : explicit) {
            self = .excluded
        } else if direct.utf8.count <= 2048, matches(compare,in:direct) {
            self = .compare
        } else if direct != text && matches(memory,in:text) && !matches(memory,in:direct) {
            self = .excluded
        } else {
            self = .standard
        }
    }
}

/// User constraints narrow the frozen turn. An explicitly selected method
/// is static guidance, so a ban on tool execution does not itself remove it.
enum LookupScope: String, Codable, Sendable {
    // Only a complete, standalone prohibition on editing can be set
    // aside when checking whether a separate read has been requested.
    static func onlyForbidsWrites(_ clause: String) -> Bool {
        clause.trimmingCharacters(in: .whitespacesAndNewlines).wholeMatch(of:
            /(?:please )?(?:no (?:writes?|edits?)|(?:do not|don't|never) (?:write|edit|modify|change)(?: (?:any |the )?records?)?)|请?(?:不要|别|禁止|勿)(?:修改|写入|更改)(?:任何)?(?:记录)?/) != nil
    }

    case standard, noMethods, noDiscovery, noDocuments, noTools, noToolsOrMethods, messageOnly, namedDocument, namedPair, namedList

    var named: Bool { self == .namedDocument || self == .namedPair || self == .namedList }
    var canDiscover: Bool { self == .standard || self == .noMethods || named }
    var permitsMethod: Bool { self != .noMethods && self != .noToolsOrMethods && self != .messageOnly && self != .namedDocument }

    /// A named file selection can narrow an existing local document grant.
    /// Never pick a file by eliminating the ones a user prohibited.
    static func fileSubject(_ text: String) -> String? {
        let direct = RecallPolicy.direct(text).lowercased()
        let pattern = #"(?:^|[，,。；;!！?？\n]|\.\s+)\s*(?:请|please )?(?:(?:只|仅)(?:查看|读取?|打开)|(?:only (?:read|open)|(?:read|open) only) (?:the )?)\s*"#
        // "Read only the attached file" is not the title of a library copy.
        guard let start = direct.range(of:pattern,options:.regularExpression),
              RecallPolicy(text) != .selectedOnly else { return nil }
        let subject = direct[start.upperBound...].prefix { !"，,。；;!！?？\n".contains($0) }
        return String(subject.prefix(128)).components(separatedBy:". ")[0].trimmingCharacters(in:.whitespaces)
    }

    private static let veto = #"(?:禁[止用]|不(?:允许|要|可|准|得|使用|用|调用|必|希望|需要|是让)|没有让|请勿|(?<!分)别|无需|\b(?:do not|don['’]t|never|without|no)\b)\s*"#
    private static let supplied = #"(?:当前|这|本|下|以[下上])(?:一?段|一?条|一?句|一?行)?(?:文字|文本|段落|内容|消息|话|记录)|本段|\b(?:this|these|current|following|below) (?:message|information|facts?|passage|text|line)|\b(?:text|passage|line) (?:below|above|i (?:am )?past)"#
    fileprivate static let transform = #"润色|译|解释|改写|原文|\b(?:rewrite|summarize|edit|translate|rephrase|quote)\b"#

    // A past translation can be the requested fact. Require evidence of
    // a past act or choice outside the quoted title, not merely a language
    // or output format. A negative statement establishes no such choice.
    private static func priorTranslation(_ clause: String) -> Bool {
        guard !clause.contains(/没|未曾?|不曾|\b(?:not|didn['’]t|wasn['’]t)\b/) else { return false }
        let pastSpeaker = clause.contains(/(?:我们?|你)(?:当时|之前|先前|曾经?|上次)|(?:当时|之前|先前|上次)(?:我们?|你)/)
        if pastSpeaker && clause.contains(/(?:怎么|如何)翻译/) ||
            clause.contains(/(?:我们?|你).{0,16}译(?:成|作)了|\bdid (?:we|i|you) translate\b/) { return true }
        guard clause.contains(/译名|译法|译文|\btranslations?\b/),
              !clause.contains(/翻译|译成|改写|\b(?:translate|rewrite|edit)\b/) else { return false }
        return pastSpeaker ||
            clause.contains(/(?:我们?|你|当时|之前|最初|最后).{0,16}(?:选|定|采用|建议|用|提)(?:过|了|的)/) ||
            clause.contains(/\b(?:did (?:we|i|you)|(?:we|i|you) (?:had|previously|originally)|(?:my|our|your) (?:original|earlier|previous) translations?)\b/)
    }

    /// A quoted title can identify an earlier passage. Require that source
    /// in the directive itself, never in a quotation or a pasted payload.
    static func priorTextClause(in original: String) -> String? {
        let marker = "\u{FFFC}"
        guard original.utf8.count <= 2048, !original.contains(marker) else { return nil }
        let direct = RecallPolicy.direct(original, quoteMarker:marker)
        guard direct.contains(marker), !direct.contains(where:{ ":：".contains($0) }) else { return nil }
        let prior = #"上(?:一?[轮段句]|一?条(?:消息|回复))|(?:刚才|前面|之前|上次|先前|最初)的?(?:那?一?[段条句轮]|对话|消息|回复)"# +
            #"|\b(?:last|previous|earlier|prior|first) (?:message|turn|reply|paragraph|passage|line)\b"#
        let clauses = RecallPolicy.lookupClauses(direct.lowercased())
        for part in clauses.split(whereSeparator:{ "。！？,，;；!?\n".contains($0) }) {
            guard part.contains(marker) else { continue }
            let clause = part.replacingOccurrences(of:marker,with:" ")
            guard clause.range(of:veto,options:.regularExpression) == nil else { continue }
            let earlierPassage = clause.range(of:prior,options:.regularExpression) != nil &&
                clause.range(of:transform,options:.regularExpression) != nil
            // A bare topic followed by a comma can introduce the question.
            // Do not join independent sentences or a quoted instruction.
            var question = clause
            if part.endIndex < clauses.endIndex, ",，".contains(clauses[part.endIndex]),
               ["", "for", "about", "regarding", "关于", "至于"].contains(clause.trimmingCharacters(in:.whitespaces)) {
                let tail = clauses[part.endIndex...].dropFirst().prefix { !"。！？,，;；!?\n".contains($0) }
                guard !tail.contains(marker), tail.range(of:veto,options:.regularExpression) == nil,
                      tail.range(of:supplied,options:.regularExpression) == nil else { continue }
                question = String(tail)
            }
            guard earlierPassage || priorTranslation(question) else { continue }
            // “This passage” can belong to the previous turn. Keep any
            // independent reference to the current input restrictive.
            let source = clause.replacingOccurrences(of:#"的这(?:一?[段句行])(?:文字|文本|内容|话)"#,
                with:"",options:.regularExpression)
            if source.range(of:supplied,options:.regularExpression) == nil { return clause }
        }
        return nil
    }

    // A separately reviewed pair cannot discover more material. In a
    // shared condition "use X only when doing Y", only qualifies the
    // activity. Never suppress a second limit, a veto or a source choice.
    private static func limitsUseOfCondition(_ clause: String, limited: String) -> Bool {
        let text = clause.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let purpose = text.wholeMatch(of:
            /(?:please )?(?:use|apply) this (?:line|passage|text) (?:only|solely) (?:when|while) ([a-z]{2,30}ing [\p{L}\p{N} -]{1,96})\.?/),
            purpose.1.range(of: limited, options: .regularExpression) == nil,
            purpose.1.range(of: supplied, options: .regularExpression) == nil,
            !purpose.1.contains(/\b(?:alone|sole|exclusively|just|except|without|ignore|disregard|exclude|instead|but|unless|nor|not|no)\b/)
        else { return false }
        return true
    }

    init(_ original: String, limitedToNames: Bool = false, selectedMethod: Bool = false, selectedOnly: Bool = false,
         timeLimitedMaterial: Bool = false, hasMaterial: Bool = false, attachmentsOnly: Bool = false,
         explicitListRead: Bool = false, inlineComparison: Bool = false, reviewedPair: Bool = false,
         reviewedChat: Bool = false) {
        let limits = RecallDirections(original)
        if limits.currentOnly { self = .messageOnly; return }
        let direct = RecallPolicy.direct(original)
        let text = direct.lowercased()
        let veto = Self.veto
        // The user can put the source before or after its restriction.
        // Keep the two close: asking for "only a number" is an output format.
        let current = #"(?:this|(?:the|my) (?:current|present)) (?:message|prompt|turn|request|question)\b(?!['’]s\b)"#
        let here = #"(?:下文|我?(?:发的?|这|本|当前这?)(?:一?[条轮]|则)?的?纯?(?:消息|信息|输入|请求|提问|提供|内容|文本|文字))"#
        let exclusive = #"(?:[只仅](?:用|以|凭|使用|根据|依据|按|看|基于)|单凭|限(?:定|制)?[在于])\s*\#(here)|\#(here)(?:是|作?为)唯一(?:依据|来源)"# +
            #"|\b(?:only|just|solely|strictly|exclusively|nothing but|\#(RecallPolicy.limitAnswer)) (?:what i (?:wrote|said) )?(?:(?:use|using|from|in|on|within) )?\#(current)"# +
            #"|\b\#(current) (?:alone|only|(?:as|is) (?:the |your )?(?:sole|only) source)\b"#
        let rejectsLimit = #"(?:\#(veto)|\b(?:did not|didn['’]t) (?:ask|tell) you to )"# +
            #"(?:只|仅|单凭|限[制定]|\#(RecallPolicy.limitAnswer)|(?:(?:use|read|rely|depend|base \w+) )?(?:only|solely|exclusively|just|on \#(current) alone|\#(current) alone))"#
        let lookup = #"(?:查[询找阅看]?|核对|对照|检索|搜索|打开|读取?|访问|\b(?:look(?:ing)?|search(?:ing)?|check(?:ing)?|verif(?:y|ying)|consult(?:ing)?|open(?:ing)?|read(?:ing)?|pull|inspect|access(?:ing)?)\b)"#
        let use = #"(?:使用|用|调(?:用)?|执行|\b(?:us(?:e|ing)|call(?:ing)?|invok(?:e|ing)|run(?:ning)?)\b)"#
        let copies = #"(?:文件|文档|材料|附件|\b(?:files?|documents?|attachments?)\b)"#
        let assets = #"(?:资料库|知识库|\blibrary\b|\#(copies))"#
        let method = #"(?:技能|方法|\b(?:skills?|methods?)\b)"#
        let tools = #"(?:工具|组件|\b(?:tools?|components?)\b)"#
        func has(_ s: String, _ pattern: String) -> Bool {
            s.range(of:pattern,options:.regularExpression) != nil
        }
        // Separate what the user supplies from positive instructions to
        // consult another source. A question mark in quoted input is inert.
        let limited = #"(?:只|仅|按本|根据本|\b(?:only|solely|strictly|\#(RecallPolicy.limitAnswer)|nothing else)\b)"#
        // A request to reason from names alone restricts the whole reply.
        // Merely describing one other name as an example does not.
        let namesOnly = #"(?:只|仅)(?:按|看|用|凭|依据|根据|以|使用)(?:这些|现有的?)?(?:文件|文档)名|\b(?:(?:use|using|from|on) (?:only |solely )?(?:the |these )?file ?names?|file ?names? only)\b"#
        let quoted = !limitedToNames && direct != original
        // A noun in two proven section labels is not a command to quote.
        // Only the transformation tests consult this view. All exclusions,
        // reads and other restrictions still see the entire outer text.
        var actions = inlineComparison && quoted && text.contains(/\bquote\b/) &&
            SubagentMessage(original).hasQuoteHeadings(in: direct)
            ? text.replacing(/\bquote\b/, with: " ") : text
        if reviewedChat, quoted, !has(text, veto), !original.contains("\u{fffc}") {
            // The signed chat reader has no workspace search, write or other
            // tool capabilities. Only disambiguate nouns in the transformation
            // test. The actual source vetoes below see the unmodified text.
            let marked = RecallPolicy.direct(original, quoteMarker: "\u{fffc}").lowercased()
            let location = #"(\x{FFFC}\s*(?:里|中|内)(?:我们?|你)?(?:当时|之前|曾经?)?(?:发(?:过|送)?|写(?:过)?|说(?:过)?|留(?:下)?)?的)\s*原文"#
            actions = marked.replacingOccurrences(of: location, with: "$1", options: .regularExpression)
            // A separately requested citation after a question about a named
            // conversation refers to that source. It does not transform the
            // title itself. Keep every actual exclusion and inline passage.
            let address = #"\b(?:from|in)\s+(?:(?:the|our|my)\s+)?(?:chat|conversation)\s+\x{FFFC}"#
            if has(marked, address), marked.filter({ $0 == "\u{fffc}" }).count == 1 {
                let citation = #"([?？]\s*)(?:please\s+)?quote\s+(?:the|that)\s+(?:original\s+)?(?:record|source|message|passage|exchange)\s*[.!]?\s*\z"#
                actions = actions.replacingOccurrences(of: citation, with: "$1", options: .regularExpression)
            }
            // Describing where quoted material occurs does not ask for a
            // transformation. Require an independent, unquoted instruction
            // pointing to the already selected records.
            let selected = #"(?:根据|参考|核对|查阅|使用|依据)[^，。！？；\n]{0,12}(?:确认|选中|选择|[所已]选|勾选)[^，。！？；\n]{0,24}(?:聊天|记录|对话|问答)"#
            if has(marked, selected) {
                actions = actions.replacingOccurrences(of: #"在引文(?=中|里|内)"#, with: "在", options: .regularExpression)
            }
        }
        if reviewedChat, quoted, !original.contains("\u{fffc}") {
            // Only title labels, no passage supplied for transformation.
            // Resolve the object of "quote" and negated requests for an
            // explanation in the transformation view alone. The entire
            // original still goes through every scope and transfer veto.
            let marked = RecallPolicy.direct(original, quoteMarker: "\u{fffc}").lowercased()
            let labels = #"\x{FFFC}\s*(?:聊天|对话|项目|领域|(?:chat|conversation|project|area)\b)"#
            let outside = marked.replacingOccurrences(of: labels, with: " ", options: .regularExpression)
            if !outside.contains("\u{fffc}") {
                if has(marked, #"\x{FFFC}\s*(?:聊天|对话)"#) {
                    let format = #"(?:不要|请勿|无需)(?:附带|附上|添加|包含|给出)(?:(?:前后|相邻)(?:的)?(?:消息|发言|对话)(?:和|或|及))?解释(?=[。！？；\n]|$)"#
                    actions = actions.replacingOccurrences(of: format, with: " ", options: .regularExpression)
                }
                if has(marked, #"\b(?:in|from)\s+(?:(?:the|my|our)\s+)?\x{FFFC}\s+(?:chat|conversation)\b"#) {
                    let quoteSource = #"^\s*(?:please\s+)?quote\s+(?:my|the|our)\s+(?:(?:entire|whole|full)\s+)?(?:message|answer|question|reply|record)\b"#
                    actions = actions.replacingOccurrences(of: quoteSource, with: " ", options: .regularExpression)
                }
            }
        }
        let quotedTask = quoted && (has(actions,Self.transform) || actions.contains(/\btranslations?\b/))
        let past = quotedTask && !hasMaterial ? Self.priorTextClause(in:original) : nil
        var read = false, files = false, methods = false, toolsOff = false
        var vetoedSource = false, excludesOtherDocuments = false
        var passiveAccess = false
        var clauses = RecallPolicy.lookupClauses(text)
        if limitedToNames, has(clauses,method) {
            // “This message only bans skills” limits the method, not the
            // evidence. Remove only that subject, keeping all prohibitions
            // and any independent source restriction for the usual checks.
            let subject = #"(?:按?[本这]条消息(?:的?要求)?[仅只]?|(?:for|on) \#(current) only,?\s+|\#(current) only (?=(?:bans?|disables?)\b))"#
            let restriction = #"(?:\#(veto)|\b(?:bans?|disables?)\b)[\p{L}\p{N} _-]{0,36}\#(method)"#
            let scoped = clauses.replacingOccurrences(of:#"(^|[，,。；;!！?？\n])\s*\#(subject)(?=\#(restriction))"#,
                                                       with:"$1",options:.regularExpression)
            methods = scoped != clauses
            clauses = scoped
        }
        for part in clauses.split(whereSeparator:{ "。！？,，;；!?\n".contains($0) }) {
            // Every directive below requires at least one letter. Avoid a full
            // set of pattern matches per numeric cell, without skipping the
            // surrounding text or limiting how far into the message we look.
            guard part.unicodeScalars.contains(where: { $0.properties.isAlphabetic }) else { continue }
            let clause = String(part)
            // A time limit alone never grants access. A current denial
            // must still conflict with sending the supplied file.
            if hasMaterial, !has(clause,rejectsLimit) {
                let denied = #"(?:忽略|\b(?:ignore|disregard)\b|\#(veto)(?:\#(lookup)|\#(use)|看)?)\s*"#
                let scope = #"(?:(?:the |any |this |my )?(?:attached |uploaded |selected )?|随附|所附|所选的?|任何|本次上传的)"#
                let direct = RecallPolicy.vetoText(clause)
                let supplied = #"(?:所附|随附|(?:(?:the|this|my) )?(?:attached|uploaded)\b|(?:it|them|this|that|它)[. ]*$)"#
                if has(direct, denied + scope + copies) || (timeLimitedMaterial && has(direct, denied + supplied)) {
                    self = .messageOnly
                    return
                }
            }
            // In “use only the attachment to explain this sentence”, the
            // sentence is the object of the question, not its only source.
            if has(clause, exclusive) || (has(clause,limited) &&
                (has(clause,namesOnly) || (clause != past && has(clause,Self.supplied) &&
                 RecallPolicy(clause) != .selectedOnly &&
                 !(reviewedPair && !quoted && Self.limitsUseOfCondition(clause, limited: limited))))),
               !has(clause,rejectsLimit) {
                self = .messageOnly
                return
            }
            // A prohibition applies to its object, not to a quoted example
            // or an unrelated directive in the next clause.
            if let stop = clause.range(of:veto,options:.regularExpression) {
                if direct == original, RecallDirections.negatesObjection(clause) {
                    passiveAccess = true
                    continue
                }
                let object = String(clause[stop.upperBound...].prefix(60))
                if !has(RecallPolicy.vetoText(clause),veto) { continue }
                // The prohibited action is making this message exclusive,
                // not using the independent evidence explicitly requested.
                if clause.wholeMatch(of: /\s*(?:请)?(?:别|不要|请勿)(?:把|将)(?:这|本)一?条(?:消息)?(?:当作|作为|视为)(?:你|你的)?(?:唯一的?)(?:资料|依据|来源)\s*/) != nil { continue }
                // “Read A but never read B” has a separate literal object.
                // Keep the veto intact for pronouns and general prohibitions.
                // TaskBasis still requires distinct, uniquely resolved titles.
                if limitedToNames {
                    let lead = String(clause[..<stop.lowerBound])
                    if has(lead,lookup), has(lead,#"(?:\bbut|但是?)\s*$"#),
                       has(String(clause[stop.upperBound...]), #"^\#(lookup)\s*[\p{L}\p{N}_-]+\.[a-z][a-z0-9]{0,9}\.?\s*$"#) {
                        read = true
                    }
                }
                // “If you have no record…” requires a verified premise. It
                // does not prohibit a search. Retain any independent veto.
                if clause[stop].trimmingCharacters(in:.whitespaces) == "no",
                   has(String(clause[..<stop.lowerBound]),#"\bif\b.*\bhave\s+$"#),
                   has(object,#"^record\b"#), !has(object,veto) { continue }
                if has(object,#"^(?:只|仅|(?:use )?only\b)"#) { continue }
                if has(object,tools) { toolsOff = true }
                // A prohibited method may be addressed by its ID alone.
                // Its name is not a request to load it for the comparison.
                let methodID = LookupIntent.methodID(in:String(clause[stop.lowerBound...]))
                if has(object,method) || methodID != nil {
                    methods = true
                    // In a directed file request, "file search" can modify
                    // "skill". Require the entire object to name just that
                    // method. A conjunction, qualifier or separate veto stays
                    // subject to the normal document restrictions below.
                    if limitedToNames, clause[stop.upperBound...].count <= 60 {
                        let subject = object.replacingOccurrences(of:#"^\#(use)\s*(?:(?:the|a|any) )?|[. ]+$"#,
                                                                  with:"",options:.regularExpression)
                        let descriptor = #"(?:\#(assets)|\#(lookup)|资料|记录|\blookup\b)"#
                        if subject == methodID ||
                            has(subject,#"^(?:\#(descriptor)[ -]?){1,2}的?\#(method)$"#) { continue }
                    }
                }
                if !quoted, !hasMaterial, Self.onlyForbidsWrites(clause),
                   text.contains(/\bshow(?: me)? (?:the )?first \S+ (?:rows|entries|records|samples) (?:of|from|in)\s+\S/) { continue }
                if !has(object,#"记忆|\b(?:memory|memories|notes?)\b"#),
                   has(object,lookup) || (has(object,assets) && has(object,#"其他|其它|别的|\bother\b"#)) ||
                    has(object,#"资料|记录|聊天|\b(?:find|chats?|conversations?|records?)\b"#) { vetoedSource = true }
                let other = (limitedToNames || hasMaterial) && has(object,assets) &&
                    has(object,#"其他|其它|别的|\bother\b"#)
                let library = attachmentsOnly && has(object,#"资料库|知识库|\blibrary\b"#) && !has(object,copies)
                if has(object,assets) && (has(object,lookup) || has(object,use) || object.hasPrefix("去")) &&
                    !other && !library {
                    files = true
                }
                if !limitedToNames, other || library { excludesOtherDocuments = true }
                if has(object,lookup) && has(object,#"(?:任何(?:东西)?|\banything\b)"#) { toolsOff = true }
            } else if has(clause,lookup) || (has(clause,use) && has(clause,"(?:\(assets)|\(method)|\(tools))")) {
                read = true
            }
        }
        let asksEarlier = has(text,#"(?:这次|本次|这个|本)(?:对话|聊天)|\b(?:in|from) (?:this|our) (?:conversation|chat)\b"#)
        // Do not turn a conflict with “only this passage” into discovery.
        if read, let past, has(past,limited), has(past,Self.supplied) { self = .messageOnly }
        else if toolsOff && methods { self = .noToolsOrMethods }
        else if toolsOff { self = .noTools }
        else if excludesOtherDocuments && !files {
            // Preserve the explicit selection but never allow a lookup
            // setting to bring the other files back through discovery.
            self = methods ? .noToolsOrMethods : .noDiscovery
        }
        else if !read && vetoedSource && !methods && (selectedMethod || has(text,#"指南|方法|\b(?:guide|method)\b"#)) {
            self = .noTools
        }
        else if !files && !methods && !limitedToNames, direct != original || vetoedSource,
                selectedOnly || timeLimitedMaterial || RecallPolicy(original) == .selectedOnly {
            // A quotation or an exclusion of other sources must not turn
            // the one permitted attachment into a conflicting source.
            self = .noDiscovery
        }
        else if !read && vetoedSource && limits.requestsIndependentSource &&
                    !quotedTask && !hasMaterial && !limitedToNames && !selectedOnly && !selectedMethod &&
                    !has(text,#"^\s*(?:假设|假如|想象|imagine\b|suppose\b)|\bas plain text\b"#) {
            // The user directed us to consult an already eligible source.
            // Keep the ban on all discovery, methods and tools. Do not
            // convert a veto on the other source into isolation from both.
            self = .noToolsOrMethods
        }
        else if !read && vetoedSource && asksEarlier { self = .noDocuments }
        else if !read && (vetoedSource || has(text,#"^\s*(?:假设|假如|想象|imagine\b|suppose\b)|\bas plain text\b"#)) {
            self = .messageOnly
        }
        else if !read, quotedTask, !explicitListRead {
            if hasMaterial && has(text,RecallPolicy.picked) { self = .noDiscovery }
            else { self = past != nil ? .noToolsOrMethods : .messageOnly }
        }
        // The statement allows using the already available conversation.
        // It is not an independent request to discover new material.
        else if !read && passiveAccess { self = .noToolsOrMethods }
        else if files { self = .noDocuments }
        else if methods { self = .noMethods }
        else if has(text,#"^\s*(?:如何|怎么|怎样|how (?:can|do|would) (?:i|we) )\s*"# + use + ".{0,14}(?:" + method + "|" + tools + ")") ||
            (direct != original && !read && !limitedToNames && !explicitListRead &&
                has(actions,#"\b(?:translate|rephrase|paraphrase|example|repeat|quote)\b|翻译|复述|示例|引文"#)) {
            self = .noDiscovery
        } else { self = .standard }
    }
}
