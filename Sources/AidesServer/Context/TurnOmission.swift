import AidesCore
import Foundation

/// A negative address on the current request only. Count original user
/// exchanges, never ranked hits, eligible pairs or the model's rolling tail.
/// An address can remove data but can never make a source eligible.
struct TurnOmission {
    private var ordinals = Set<Int>()
    private var last = false
    private var ambiguous = false
    private var topic: String?
    private var everyLiteralTurn = false
    var needsTopic: Bool { topic != nil && !ambiguous }

    private static let forwarding = #"(?:转发|转给|发给|发送|传给|传入|传至|传递|上传|外发|传(?!播))"#
    private static let veto = #"(?:忽略|跳过|排除|略过|撇开|不(?:用|采纳|计入|考虑|参考|引用|看|算|使用|\#(forwarding))"# +
            #"|(?:请勿|不要|禁止|别)(?:再)?(?:用|看|读(?:取)?|引用|参考|采纳|考虑|使用|依据|根据|计入|包含|\#(forwarding)|把(?=.{1,64}\#(forwarding)))"# +
            #"|\b(?:ignore|exclude|omit|skip|disregard|without|leave out|(?:do not|don['’]t|never) (?:use|read|include|send|forward|share|pass along|rely on|refer to|consider|count|cite|look at))\b)"#
    /// 别 is not a prohibition inside a leading adverb modifying an
    /// affirmative reference. Keep the verb, the address and every other
    /// clause. In particular a noun ending in 分 can precede a real 别.
    private static func addressedText(_ text: String, marker: String? = nil) -> String {
        let direct = RecallPolicy.vetoText(RecallPolicy.direct(text, quoteMarker: marker))
        guard direct.contains("特别") || direct.contains("分别") else { return direct }
        return direct.replacingOccurrences(
            of: #"(?m)(^|[。！？.!?；;,，])([ \t]*(?:本次|这次|这回)?(?:请|麻烦你?)?)(?:特别|分别)(?=(?:参考|引用)[ \t]*第)"#,
            with: "$1$2", options:.regularExpression)
    }

    static func hasNegativeScope(_ text: String) -> Bool {
        addressedText(text).range(of: veto, options: [.regularExpression, .caseInsensitive]) != nil
    }

    static let cloudRangeNotice = "Nothing was sent to the cloud. Specify which turns to exclude, or remove previous sources and use only this message."

    static let boundedRangeNotice = "Nothing was sent to the cloud. Use only this message, or revise the request and select the exact turns to include."

    static let localProcessingNotice = "Select a local model to process this message."

    // In ordinary chat the full question goes to the parent, including
    // when no child is started. A child projection cannot hide an input
    // from that first call. A job assignment alone limits work, not access.
    static let audienceNotice = "The main model receives the whole question. Remove material meant only for a particular reviewer or excluded from planning before sending."

    static func needsCloudRangeReview(_ text: String, prior: ArraySlice<Message>, messageOnly: Bool = false) -> Bool {
        cloudIssue(text, prior: prior, messageOnly: messageOnly) != nil
    }

    enum Audience {
        // Home checks its independently signed comparison grant at review
        // and again at dispatch. It permits a direct, planner-free variant.
        case separatelyReviewed, ordinary, directAnswer
    }

    /// Hiding history cannot satisfy a restriction on processing the draft
    /// itself. Decide on the user's outer instructions before inspecting a
    /// history address, even for an explicitly approved message-only send.
    static func cloudIssue(_ text: String, prior: ArraySlice<Message>, messageOnly: Bool = false,
                           audience: Audience = .separatelyReviewed, reviewedMessageOnly: Bool = false) -> String? {
        if CloudDeliveryRestriction.applies(to: text) { return localProcessingNotice }
        let outer = addressedText(text,marker:"\u{fffc}").lowercased()
        if !messageOnly, Self.unresolvedTopic(outer) { return cloudRangeNotice }
        let unresolved = unresolvedTransfer(text, outer: outer, prior: prior, messageOnly: messageOnly)
        if audience != .separatelyReviewed,
           ModelInputAudience.isRestricted(text, planning: audience != .directAnswer) {
            // The generic model recipient is also the addressee of a
            // history veto. Only a direct answer with a demonstrably
            // excluded input can discharge that veto. Never alter text
            // submitted to the other checks or to the model.
            guard audience == .directAnswer, !prior.isEmpty, !unresolved,
                  directExclusion(text, prior: prior, messageOnly: messageOnly && reviewedMessageOnly) else { return audienceNotice }
        }
        return unresolved ? cloudRangeNotice : nil
    }

    // A subject is not a stable address. A second exchange may correct
    // the first without naming it again, so matching a word in the first
    // cannot authorize the remaining messages. Ask for turn numbers.
    private static func unresolvedTopic(_ outer: String) -> Bool {
        guard outer.contains(/\b(?:messages|exchanges|turns|history|log|parts?|passages?|sections?)\b|消息|对话|聊天|问答|记录|轮次|几轮/) else { return false }
        for part in outer.split(whereSeparator: { ".!?。！？;；\n".contains($0) }) {
            let sentence = String(part)
            guard !explicitOutputLimit(sentence), !outputOnly(sentence),
                  sentence.range(of:veto,options:.regularExpression) != nil else { continue }
            if sentence.contains(/\b(?:messages|turns|exchanges|history|log|parts?|passages?|sections?) (?:about|regarding|concerning|related to|on the subject of)\b|(?:之前|此前|以前|前面|先前|过去|聊天|对话|上文|前文).{0,14}(?:有关|相关|关于|涉及|聊到|提及|提到).{1,96}(?:消息|问答|记录|轮次|几轮|对话)/) {
                return true
            }
        }
        return false
    }

    // Only a resolved explicit ordinal can remove a turn without
    // severing the rest of the normal, already eligible recent window.
    var numbered: Bool { !ambiguous && !ordinals.isEmpty && topic == nil && !last }

    private static func directExclusion(_ text: String, prior: ArraySlice<Message>, messageOnly: Bool) -> Bool {
        let excluded = TurnOmission(text)?.resolve(prior)
        guard text.range(of: RecallPolicy.quotePattern, options: .regularExpression) == nil else { return false }
        var removed = false
        var kept = [String]()
        for part in text.lowercased().split(whereSeparator: { "。.!！?？;；\n".contains($0) }) {
            let clause = String(part).trimmingCharacters(in: .whitespaces)
            if let excluded, let addressed = TurnOmission(clause)?.resolve(prior),
               !addressed.isEmpty, addressed.isSubset(of: excluded),
               clause.wholeMatch(of: /(?:please )?(?:do not|don['’]t|never) (?:send|forward|pass) (?:turn|exchange|message) #?[0-9]+ to the (?:cloud )?(?:model|provider)/) != nil ||
               clause.wholeMatch(of: /(?:请)?(?:不要|别|禁止)(?:把|将)第[0-9一二三四五六七八九十]+(?:轮|回合|条消息)(?:传给|发给|交给)(?:云端?)?模型/) != nil {
                removed = true
                continue
            }
            // On a reviewed, history-free answer only, a field exclusion
            // scoped to the provider input cannot introduce history. Keep
            // any literal, current-draft reference or named role protected.
            if messageOnly,
               text.wholeMatch(of: /[\p{L} ]{1,160}[.!?。！？]\s*[\p{L} ]{1,160}[.!?。！？]?/) != nil,
               let field = clause.wholeMatch(of: /(?:please )?(?:keep|leave) ([a-z]+(?: [a-z]+){0,3}) out of the (?:input|prompt) to the cloud (?:provider|model)/)?.1,
               !field.contains(/\b(?:it|this|these|here|draft|current|text|question|message|assistant|planner|worker|reviewer|agent)\b/),
               text.lowercased().ranges(of: String(field)).count == 1 {
                removed = true
                continue
            }
            kept.append(clause)
        }
        return removed && !kept.isEmpty && !ModelInputAudience.isRestricted(kept.joined(separator: ". "), planning: false)
    }

    /// Validate a numbered exclusion against the original conversation.
    /// Never ask a recipient to identify a passage it was forbidden to see.
    private static func unresolvedTransfer(_ text: String, outer: String, prior: ArraySlice<Message>, messageOnly: Bool) -> Bool {
        let receiver = #"(?:云端|云上|云服务|模型|订阅端|接收方|\b(?:cloud|model|chatgpt|openai|provider)\b)"#
        let passage = #"(?:[那这该某上前]一?(?:小?段|部分|轮|组问答|条消息)|片段|对话记录|聊天记录|\b(?:passage|paragraph|section|excerpt|part|segment|conversation|history|exchange|turn|(?:earlier|previous|that) messages?)\b)"#
        let negative = #"(?:请勿|不要|禁止|不许|不准|不得|别|不能|不可|不再|不想|不)"#
        let noDelivery = #"(?:\#(negative)(?:再)?(?:(?:把|将)[^。！？；\n]{1,256}?)?(?:\#(forwarding)|(?:向|往)?外发|发过去|发到|发出|给(?=\s*\#(receiver)))|\b(?:do not|don['’]t|never|must not|should not|shouldn['’]t)\s+(?:even\s+)?(?:send|forward|share|pass|upload|transmit)\b|\b(?:must|should)\s+not\s+be\s+(?:sent|forwarded|shared|uploaded|transmitted)\b)"#
        let noAccess = #"(?:\#(negative)(?:让|允许)|\b(?:(?:do not|don['’]t|never)\s+(?:let|allow|want|include(?=[^.!?\n]*\b(?:model input|prompt|request to|cloud)\b))|send no)\b)"#
        // Either direction can withhold material: the sender must keep it
        // away from a recipient, or the recipient must not receive it.
        let deniedRecipient = #"\b(?:keep|leave)\b[^.!?;\n]+?\b(?:off|away from|hidden from)\s+(?:(?:the|this|our|your)\s+)?\#(receiver)|\#(receiver)(?:\s+model)?\s+(?:does not|doesn['’]t|must not|should not|won['’]t|cannot|can['’]t)\s+(?:get|receive|see|access)\b"#
        let subtraction = #"(?:排除|剔除|去掉|移除|删去|去除|\b(?:omit|exclude|leave\b.+\bout|remove)\b)"#
        let localOnly = #"(?:(?:只(?:能)?(?:保留|留|放|保存)|(?:必须|需要|都)留)在(?:本机|本地|这台)|\b(?:(?:must|should|needs? to|has to) (?:stay|remain|be kept)|(?:keep|leave) [^.!?;\n]+?)\s+(?:local(?:ly)?(?=\s*(?:$|[,;.!?。！？]))|on (?:my|this) (?:mac|computer|device))\b)"#
        // A request can be the grammatical object of a restriction, rather
        // than the recipient of a sending verb. Distinguish a model input
        // from a restriction on the answer or on contacting another person.
        let withheldInput = #"(?:\#(receiver)[^，。！？,;；\n]{0,40}(?:输入|请求|内容|提示)[^，。！？,;；\n]{0,24}(?:\#(negative)\s*(?:带|附|包含|加|放|写)|略过|跳过)|\b(?:keep|leave)\b[^.!?;\n]*\bout of (?:the |this |your )?(?:request|input|prompt)\b|\b(?:without|not)\s+(?:giving|granting)\b[^.!?;\n]{1,64}\baccess\b)"#
        // A quote can name a topic, never impose a restriction by itself.
        guard outer.range(of: receiver, options: .regularExpression) != nil ||
              outer.range(of: passage, options: .regularExpression) != nil ||
              outer.range(of: localOnly, options: .regularExpression) != nil else { return false }
        for piece in outer.split(whereSeparator: { "。.!！?？;；\n".contains($0) }) {
            // A permission to transmit one set and an instruction to redact
            // the answer can share a sentence. Only discard a whole,
            // independently scoped output instruction; never its neighbours.
            let clause = inputScope(String(piece))
            func has(_ pattern: String) -> Bool {
                clause.range(of: pattern, options: .regularExpression) != nil
            }
            // "This message only" removes history, but not a literal in
            // the draft. A quote can be the object of an outer veto. A
            // quoted veto by itself has been removed by direct() above.
            // "Cloud" as a modifier of a cost is not a model recipient.
            // This complete pricing statement cannot swallow a qualifier,
            // exclusion or transfer in another clause.
            if clause.trimmingCharacters(in: .whitespaces).wholeMatch(of:
                /(?:the |both |these )?(?:bids?|quotes?|offers?|prices?|estimates?) (?:both )?excludes? (?:the )?cloud (?:costs?|fees?|charges?)/) != nil {
                continue
            }
            let destination = has(receiver)
            // A model may be the actor doing the arithmetic. Only discount
            // the subtraction itself, never a transfer ban or an exclusion
            // of a model from processing the data.
            let excludesInput = clause.range(of: subtraction, options: .regularExpression).map { verb in
                let predicate = clause[verb.lowerBound...]
                return predicate.range(of: receiver, options: .regularExpression) != nil ||
                    !ModelInputAudience.excludesFromArithmeticOnly(predicate)
            } ?? false
            let denial = has(noDelivery) || has(noAccess) || has(deniedRecipient) ||
                excludesInput || has(withheldInput)
            if (destination && denial || has(localOnly)) &&
                clause.contains(/\u{fffc}|\b(?:this|current) (?:message|draft|text)\b|本条|这条消息|这段原文/) {
                return true
            }
            if messageOnly && !denial { continue }
            if !messageOnly && (has(localOnly) || has(#"(?:应当|必须|需要|只|都)?留在(?:本机|这台设备|本地)(?:[，。,.；;]|$)"#)) { return true }
            if !messageOnly && has(deniedRecipient) { return true }
            // Permission for a set minus an exception is not permission
            // for the whole set. A topic cannot certify which messages,
            // replies or derived sources would have to be removed.
            if !messageOnly, has(#"\b(?:except(?:ing)?|other than|apart from|excluding|but not)\b|除了|除[^，,；;\n]{1,128}(?:以外|之外)|除外"#),
               destination || (has(passage) && has(#"\b(?:send|share|forward|upload|pass|submit|provide)\b|交给|\#(forwarding)"#)) {
                return true
            }
            let transfer = clause.range(of: noDelivery, options: .regularExpression)
            guard (transfer != nil && (destination || has(passage))) ||
                  (destination && (has(noAccess) || excludesInput || has(withheldInput))) else { continue }
            // Inspect only the explicitly denied original and its answer,
            // never search unrelated history for possible secret words.
            let requested = TurnOmission(clause)?.resolve(prior)
            if let requested {
                for i in prior.indices where requested.contains(prior[i].id) {
                    for original in prior[i...].prefix(2) where !original.text.isEmpty {
                        if text.contains(original.text) { return true }
                    }
                }
            }
            if messageOnly { continue }
            // A compound veto cannot be discharged by locating some
            // other, numbered exchange in the same message.
            if let transfer, clause[transfer.upperBound...].range(of: noDelivery, options: .regularExpression) != nil {
                return true
            }
            guard !clause.contains(/段|部分|\b(?:section|part|paragraph|passage|excerpt|segment)\b/),
                  let requested,
                  let excluded = TurnOmission(text)?.resolve(prior),
                  requested.isSubset(of: excluded) else { return true }
        }
        return false
    }

    private static func inputScope(_ sentence: String) -> String {
        // Keep adversative clauses joined when checking recipient and
        // subtraction. Otherwise a comma can make the object invisible.
        let parts = sentence.replacingOccurrences(of: #"\bbut\b(?!\s+not\b)|但(?:是)?|\band\b(?=\s+(?:leave|exclude|omit|remove)\b)"#,
            with: ",", options: .regularExpression).split { $0 == "," || $0 == "，" }
        let kept = parts.filter { !explicitOutputLimit(String($0)) }
        return kept.count == parts.count ? sentence : kept.joined(separator: ",")
    }

    static func explicitOutputLimit(_ text: String) -> Bool {
        var body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // A model may own the output presented to the user. Normalize
        // only a terminal recipient-qualified output, never an input,
        // service destination, or a restriction following that output.
        if let suffix = body.range(of: #"\b(?:the |your )?(?:final )?model['’]s (?:answer|reply|response|output) to me$"#,
                                   options: .regularExpression) {
            body.replaceSubrange(suffix, with: "your answer")
        }
        guard body.utf8.count <= 512,
              !body.contains(/\b(?:prompt|input|request|context|cloud|model|provider|share|send|upload|forward|pass|receive|locally|except|and|or|but)\b|模型|云|请求|输入|传|发给|交给|本机|本地|另外|同时|除了/) else { return false }
        if body.wholeMatch(of: /(?:请)?(?:从|在)(?:输出|展示|呈现|显示)给我的(?:表格|清单|答复|结果)(?:里|中)(?:去掉|移除|删去|省略|略过)\s*[\p{L}\p{N}_-]{1,40}(?:\s*这一项)?/) != nil {
            return true
        }
        return body.wholeMatch(of: /(?:please )?(?:leave .+? out of|(?:exclude|omit|remove) .+? from) (?:your|the|this) (?:final )?(?:answer|reply|response)/) != nil ||
            body.wholeMatch(of: /(?:please )?(?:leave out|omit|exclude) [^,;]+ when (?:you (?:answer|reply|respond)|answering|replying|responding)/) != nil ||
            body.wholeMatch(of: /(?:请)?(?:从(?:最终)?(?:回复|回答|答案|答复)(?:里|中)(?:去掉|移除|删去|排除)|(?:回复|回答|答案|答复)(?:里|中)(?:请)?(?:略过|省略|去掉|排除)).+/) != nil
    }

    private static func outputOnly(_ clause: String) -> Bool {
        let body = clause.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.contains(/模型|云端|输入|另|不要|勿|不得|\b(?:input|context|model|provider|cloud|send|forward|pass|except|and|or)\b/),
              body.matches(of: /\b(?:without|exclude|ignore|omit|skip)\b|略过|跳过|忽略|排除/).count == 1 else { return false }
        return body.wholeMatch(of: /(?:这次|本次)?(?:回答|答复|回复)(?:里|中)?请?(?:略过|跳过|忽略)[^，,；;]{1,128}/) != nil ||
            body.wholeMatch(of: /without (?:quoting|mentioning|repeating) [^,;]{1,160} in (?:the|your) (?:answer|reply|response)/) != nil
    }

    init?(_ text: String) {
        guard text.contains("轮") || text.contains("回合") || text.contains("条消息") ||
              text.localizedCaseInsensitiveContains("turn") || text.localizedCaseInsensitiveContains("exchange") ||
              text.localizedCaseInsensitiveContains("message") else { return nil }
        let direct = Self.addressedText(text).lowercased()
        // Keep comma-separated ordinals together, including topicalized
        // vetoes, but never extend a veto over a new affirmative clause.
        let clauses = direct.replacingOccurrences(
            of: #"[,，](?!\s*(?:#?\d|(?:本次|这次|请|先)?(?:别|不要|请勿|不|忽略|跳过|排除)|(?:do not|don['’]t|ignore|exclude)\b))|\bbut\b|但是"#,
            with: "\n", options: .regularExpression)
        let address = #"(?:第\s*[0-9一二两三四五六七八九十百零〇、和及至到第\s-]+|上一?|前一)(?:轮|回合|条消息)|\b(?:turns?|exchanges?|messages?)\s*(?:number\s*)?#?\s*\d+|\b(?:first|second|third|fourth|fifth|sixth|seventh|eighth|ninth|tenth|last|previous|\d+(?:st|nd|rd|th))\s+(?:turn|exchange|message)\b"#
        for piece in clauses.split(whereSeparator: { "。.!！?？;；\n".contains($0) }) {
            let clause = String(piece)
            // Omission explicitly addressed to the output alone does not
            // hide its input evidence. Never ignore a second instruction.
            if Self.outputOnly(clause) || Self.explicitOutputLimit(clause) { continue }
            let targets: String
            if let denial = clause.range(of: Self.veto, options: .regularExpression) {
                let object = String(clause[denial.upperBound...])
                // Plural containment can exclude every exact occurrence.
                // "About" on its own cannot prove a complete semantic set.
                // In particular do not fall back to including the whole chat.
                if let all = object.wholeMatch(of:
                    /\s*(?:all (?:the )?(?:turns|exchanges|messages) containing (.+)|(?:所有|全部)(?:包含|含有|带有)(.+?)的(?:轮次|回合|消息|对话轮次))\s*/) {
                    let term = String(all.1 ?? all.2 ?? "").trimmingCharacters(in: .whitespaces)
                    if topic != nil || term.count < 2 || term.utf8.count > 160 || term.contains("\u{fffc}") {
                        ambiguous = true
                    } else {
                        everyLiteralTurn = true
                        topic = term
                    }
                    continue
                }
                if object.contains(/\b(?:all|every|any) (?:the )?(?:turns|exchanges|messages) (?:about|regarding|containing)\b|(?:关于|涉及|包含).{1,80}的(?:(?:所有|全部|那几|这几|各)(?:轮次|回合|消息)|几轮|多轮)/) {
                    ambiguous = true
                    continue
                }
                // Only a literal topic modifying the exchange is an address.
                // A topic is never an instruction to search other sources.
                if let match = object.wholeMatch(of: /\s*(?:(?:the |that |an? )?(?:turn|exchange|message) (?:about|containing|on) (?:the |an? )?(.+)|关于(.+?)的(?:那|这)?一?(?:轮|条消息|回合))\s*/) {
                    let literal = String(match.1 ?? match.2 ?? "").trimmingCharacters(in:.whitespaces)
                    if topic != nil || literal.count < 2 || literal.utf8.count > 160 { ambiguous = true }
                    else { topic = literal }
                    continue
                }
                if object.contains(/(?:那|某)一?(?:轮|回合|条消息)|\b(?:that|some|an earlier) (?:turn|exchange|message)\b/) {
                    ambiguous = true
                    continue
                }
                if object.range(of: address, options: .regularExpression) != nil {
                    targets = object
                } else {
                    // A topicalized object must end at the prohibition.
                    let lead = clause[..<denial.lowerBound]
                    guard let title = lead.range(of: "(?:\(address))(?:的?(?:内容|问答|回复))?[,， ]*(?:本次|这次|请|先)?$",
                                                 options: .regularExpression) else { continue }
                    targets = String(lead[title])
                }
            } else if clause.contains(/\bleave (?:the )?.{1,48} out\b/),
                      clause.range(of: address, options: .regularExpression) != nil {
                targets = clause
            } else { continue }
            let refs = targets.matches(of: /(?:\b(?:turns?|exchanges?|messages?)\s*(?:number\s*)?#?\s*|第\s*(?=[0-9一二两三四五六七八九十百零〇、和及至到第\s-]+(?:轮|回合|条消息)))([0-9一二两三四五六七八九十百零〇]+)|\b(first|second|third|fourth|fifth|sixth|seventh|eighth|ninth|tenth|\d+(?:st|nd|rd|th))\s+(?:turn|exchange|message)\b/)
            if targets.contains(/(?:上一?|前一)(?:轮|回合|条消息)|\b(?:last|previous) (?:turn|exchange|message)\b/) { last = true }
            for hit in refs {
                let number: Int?
                if let raw = hit.1 { number = Self.ordinal(raw) }
                else if let raw = hit.2, let n = Self.names.firstIndex(of: String(raw)) { number = n + 1 }
                else { number = hit.2.flatMap { Int($0.dropLast(2)) } }
                guard let number, number > 0 else { ambiguous = true; continue }
                ordinals.insert(number)
                var tail = targets[hit.range.upperBound...]
                while let next = tail.prefixMatch(of: /\s*(?:,|and\b|&|、|和|及)\s*([0-9一二两三四五六七八九十百零〇]+)/) {
                    if let n = Self.ordinal(next.1), n > 0 { ordinals.insert(n) } else { ambiguous = true }
                    tail = tail[next.range.upperBound...]
                }
            }
            if targets.contains(/\d\s*(?:[-–]|through|to\b)\s*(?:(?:turn|exchange|message)\s*)?#?\d|[一二两三四五六七八九十\d]轮?\s*(?:至|到|[-–])\s*第?[一二两三四五六七八九十\d]/) {
                ambiguous = true
            }
        }
        if !last && ordinals.isEmpty && !ambiguous && topic == nil { return nil }
    }

    private static let names = ["first", "second", "third", "fourth", "fifth", "sixth", "seventh", "eighth", "ninth", "tenth"]

    static func namedOrdinal(_ raw: Substring) -> Int? {
        names.firstIndex(of: String(raw)).map { $0 + 1 }
    }

    /// An explicit transformation has a source even if the result has no
    /// words in common with it. Only a complete, single-operand request
    /// qualifies. An example, extra user content or a new subject does not.
    static func transformationSource(_ text: String) -> Int? {
        guard text.utf8.count <= 256,
              text.contains("轮") || text.contains("回合") || text.contains("条消息") ||
                text.localizedCaseInsensitiveContains("turn") ||
                text.localizedCaseInsensitiveContains("exchange") ||
                text.localizedCaseInsensitiveContains("message") else { return nil }
        let body = text.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        if let match = body.wholeMatch(of: /(?:please )?(?:summari[sz]e|paraphrase|rephrase|rewrite|translate|repeat) (?:the )?(?:(?:answer|reply|text|message) (?:from|in|to) )?(?:(?:turn|exchange|message) (?:number )?#?([0-9]+)|([a-z]+|[0-9]+(?:st|nd|rd|th)) (?:turn|exchange|message))[.!]?/) {
            if let digits = match.1 { return Int(digits) }
            guard let name = match.2 else { return nil }
            if let n = namedOrdinal(name) { return n }
            return Int(name.dropLast(2))
        }
        if let match = body.wholeMatch(of: /请?(?:总结|概括|复述|改写|翻译)(?:一下)?第\s*([0-9一二两三四五六七八九十]+)\s*(?:轮|回合|条消息)(?:的?(?:答复|回答|回复|内容|对话))?[。！]?/) {
            return ordinal(match.1)
        }
        return nil
    }

    static func ordinal(_ raw: Substring) -> Int? {
        if let n = Int(raw) { return n }
        let digits = Array("零一二三四五六七八九")
        func digit(_ s: Substring) -> Int? {
            guard s.count == 1, let c = s.first else { return nil }
            return c == "两" ? 2 : digits.firstIndex(of: c)
        }
        let parts = raw.split(separator: "十", omittingEmptySubsequences: false)
        if parts.count == 1 { return digit(raw) }
        guard parts.count == 2, let tens = parts[0].isEmpty ? 1 : digit(parts[0]),
              let units = parts[1].isEmpty ? 0 : digit(parts[1]) else { return nil }
        return tens * 10 + units
    }

    /// nil means an unresolved restriction. A missing or interrupted pair
    /// must not renumber the following turns.
    func resolve(_ messages: ArraySlice<Message>, allowed history: ChatHistory? = nil) -> Set<UUID>? {
        guard !ambiguous else { return nil }
        var omitted = Set<UUID>()
        if let topic {
            guard let history else { return nil }
            let pattern = NSRegularExpression.escapedPattern(for: topic)
            let match = topic.contains(/\p{Han}/) ? pattern : #"\b"# + pattern + #"\b"#
            guard let expression = try? NSRegularExpression(pattern: match, options: .caseInsensitive) else { return nil }
            // A singular address still requires one replayable user
            // original. Plural containment checks both halves of the pair.
            for item in messages where item.role == .user && history.order[item.id] != nil &&
                !history.restrictedIDs.contains(item.id) && history.localPairs[item.id]?.updatedUserText == nil {
                func containsTopic(_ text: String) -> Bool {
                    expression.firstMatch(in:text, range:NSRange(text.startIndex..., in:text)) != nil
                }
                var found = containsTopic(item.text)
                if everyLiteralTurn {
                    guard let i = history.order[item.id], messages.indices.contains(i+1),
                          messages[i].id == item.id, messages[i+1].role == .assistant,
                          history.order[messages[i+1].id] != nil else { return nil }
                    found = found || containsTopic(messages[i+1].text)
                }
                guard found else { continue }
                guard everyLiteralTurn || omitted.isEmpty else { return nil }
                omitted.insert(item.id)
            }
            guard !omitted.isEmpty else { return nil }
        }
        if last {
            guard messages.count >= 2, messages.last?.role == .assistant,
                  messages[messages.endIndex - 2].role == .user else { return nil }
        }
        var position = 0
        for i in messages.indices where messages[i].role == .user {
            position += 1
            guard ordinals.contains(position) || (last && i + 2 == messages.endIndex) else { continue }
            guard messages.indices.contains(i+1), messages[i+1].role == .assistant else { return nil }
            omitted.insert(messages[i].id)
        }
        guard ordinals.allSatisfy({ $0 <= position }), !omitted.isEmpty else { return nil }
        return omitted
    }
}
