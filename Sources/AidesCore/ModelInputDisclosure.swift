import Foundation

extension ModelInputAudience {
    /// Roles refer to submissions to the same model. An exclusive audience
    /// for any part of the question cannot be implemented by changing the
    /// route or by asking the first recipient to redact its own input.
    enum Recipient: Hashable {
        case planner, reviewer, parent
    }

    /// The caller supplies the suffix starting at the first exclusion verb.
    /// Never waive a second restriction merely because a sum is mentioned.
    package static func excludesFromArithmeticOnly(_ predicate: Substring) -> Bool {
        let edit = predicate.trimmingCharacters(in: .whitespacesAndNewlines)
        return Disclosure(edit)?.isArithmeticEdit == true
    }

    /// Resolve the *recipient* and the *disclosure action* independently.
    /// Work assignments, benefit eligibility and output formatting by
    /// themselves say nothing about permission to receive an input.
    struct Disclosure {
        private let text: String
        private let range: NSRange
        private static let expressions = try? Dictionary(uniqueKeysWithValues: Signal.allCases.map {
            ($0, try NSRegularExpression(pattern: $0.rawValue))
        })
        private let signals: [Signal: NSRegularExpression]

        init?(_ text: String) {
            guard let expressions = Self.expressions else { return nil }
            self.text = text
            range = NSRange(text.startIndex..., in: text)
            signals = expressions
        }

        private func has(_ signal: Signal) -> Bool {
            signals[signal]?.firstMatch(in: text, range: range) != nil
        }

        // A role can be named by the job it performs. Neither a role nor
        // a processing verb in isolation means disclosure is restricted.
        private enum Signal: String, CaseIterable {
            case writer = #"主(?:模型|代理|助手|答)|(?:最后|最终|末)(?:一次|一轮|轮|阶段|一步)?(?:生成|答复|合稿|成稿|汇总|整合)|(?:汇总|整合|综合|合并)(?:结果|报告|意见|答复)的|父(?:模型|代理|任务)|执笔|撰稿|主回答者|协调(?:者|员|模型)|(?:汇总|整合|归纳|综合|合并)(?:者|人|时|阶段|的|模型)|(?:写|撰写|生成|给出|负责).{0,10}(?:答复|答案|回复|结论|报告)|\b(?:(?:main|final|closing|last) (?:model|agent|assistant)|(?:final|closing|last) (?:pass|call|generation|synthesis)|parent|coordinator|summari[sz]er|synthesi[sz]er|writer|author|lead(?: agent| reviewer)?|(?:put|pull)\w* .{0,18}together|(?:writ|compos|draft|prepar|produc)\w* .{0,18}(?:answer|report|response|summary|verdict|decision|conclusion)|(?:combin|merg|consolidat|synthesi[sz])\w* .{0,16}(?:results?|reports?|findings|checks?|answers?))\b"#
            case delegation = #"调度|规划|拆分任务|(?:任务|工作|人员|人手|职责)分配|分配(?:任务|工作|人员|人手|职责)|(?:分|派)(?:活|工)|(?:制定|决定|安排)(?:任务|分工)?方案[^,，]{0,8}(?:请求|阶段|模型)|派发|分派|(?:分|派|分配|分好|安排)(?:完|好)?(?:工作|任务)|\b(?:planner|planning|delegation|allocator|dispatcher|(?:task |work |job )?assignment decisions?|task assignment|(?:hand|give)\w* out .{0,16}(?:jobs?|tasks?|work)|(?:decid|choos)\w* (?:who|how)|(?:decid\w*|choos\w*) .{0,18}(?:split|assign|divid|delegat)\w*|(?:divid|assign|delegat|distribut|splitt?)\w* .{0,14}(?:work|jobs?|tasks?)|(?:jobs|tasks|work) (?:are |is |have been )?(?:assigned|divided|delegated|split|allocated))\b"#
            case reviewer = #"助手|单项(?:模型|核对|检查)|\b(?:person|one|individual) (?:assigned|reviewing|checking|responsible for) (?:the )?(?:first|second|other|opposite) (?:bid|offer|document|file|price|item|quote|estimate|proposal|source|record|revision)s?\b|(?:[一二两12](?:位|名|个)|派出[^,，]{0,5})\s*ai|子(?:模型|代理|任务)|(?:审阅|复核|审核|核对|核价|核验|核查|检查)(?:人|员|者|[^，,]{0,12}的(?:那[个位]|人))|另[一外]|(?:第?[一二两12])(?:位|名|个|号|人|方|组)|\b(?:child(?:ren)?|reviewer|assistant|worker|checker|(?:sub[- ]?)?agent|subtask|reader|helper|auditor|verifier|teammate)s?\b"#
            case input = #"提示(?:词|里)|上下文|输入|请求体|收件|接收方|(?:传入|送入|送给|接收的|收到的)(?:资料|文本|材料)|\b(?:prompt|context|input|recipient|handoff)s?\b"#
            case output = #"(?:面向|发给|给)(?:我|用户|客户)的[^,，]{0,6}(?:表格|成稿|终稿|文案|报告)|(?:给我|给客户|面向用户)[^,，]{0,10}(?:看|输出|答复|结果|回复|摘要)|(?:输出|回复|答复|答案|摘要|结果|小结|总结|终稿|成稿|比较表)(?:给|中|里|内|时|内容|的)|\b(?:in|from|of|for) (?:the |your |my )?(?:(?:main|final|last|closing) model['’]s )?(?:final |written |public |published |printed )?(?:output|answer|summary|report|response|reply|customer|client)\b"#
            case readDenied = #"(?:切断|阻断|撤销|收回|取消)[^,，]{0,28}?(?:读取|查阅|访问)|(?:没(?:有)?|无)(?:查看|查阅|阅读|读取|访问)权|(?:不(?:得|准|可|许|能|应|该|让|要)|禁止|无权|别|请勿|勿|没(?:有)?(?:权限|权利))[^,，]{0,18}?(?:看到?|读|(?:查|拆|翻|传|审)?阅(?:览|读)?|接触|碰|获取|接收|收到|拿到|获悉|知道|获知|知情|访问|可见)|(?:看|收|读|拿)不到|\b(?:no|without|denied|lack\w*|not (?:have|be given|be granted|gain|retain)|cannot (?:have|gain)) (?:any )?(?:clearance|access|permission)\b|\b(?:not allowed|not permitted|not entitled|no \w+ (?:is allowed|is permitted)) to (?:see|hear|read|receive|learn|know|access)\b|\b(?:must not|cannot|can['’]t|should not|may not|never|do not|don['’]t) (?:be (?:able|allowed) to |let [^,]{0,28} )?(?:see|read|view|access|receive|know|learn|obtain|get|touch)\b"#
            case revoked = #"\b(?:revok\w*|withdraw\w*|deny|denied|block\w*|cut off) (?:[\w’']+ ){0,4}access\b|\b(?:neither|no) (?:\w+ ){1,4}(?:(?:has|have) (?:permission|clearance|the right|access) to |(?:should|may|can|must|is to|will) )?(?:access|see|read|receive|get|know|learn|obtain)\b"#
            // Capture the addressee of a disclosure. This is distinct from
            // the actor allowed to calculate, edit or publish an output.
            case exclusiveReader = #"(?:只|仅|唯)(?:准|可|允许|能)?(?:供|让|给|限于)([^,，]{1,32}?)(?:查看|接收|阅读|看|(?<!只)读|知道|知悉|获知)|\b(?:for|to) ((?:[\w-]+ ){0,6}[\w-]+)(?:['’]s|s['’]) (?:eyes|use) only\b"#
            case deniedReader = #"(?:没有?|未|不)(?:曾|再)?(?:授权|许可|准许|同意)([^，,]{1,24}?)(?:接收|查看|获知|阅读|读|看|接触|收到|拿到)|\b(?:neither|none) (?:of )?((?:[\w-]+ ){1,6})to (?:access|see|read|receive|get|learn|know|obtain)\b"#
            case deniedDestination = #"(?:不|别|不得|不能|禁止|不准|请勿)(?:再)?(?:发给|给|交给|提供给|送给|递给|告诉|传给)([^，,]{1,28})|\b(?:withheld|kept|hidden|concealed) (?:away )?from ((?:[\w-]+ ){0,5}[\w-]+)\b"#
            case reversedDenial = #"(?:连|就连)?(?:看|读|接触|知道|访问|接收|拿到)(?:一下|一眼|到)?(?:都|也)(?:不行|不允许|不可以|不准|不可|不许)"#
            case noInclusion = #"(?:禁止|不得|不能|不准|不要|勿|别)[^,，]{0,22}(?:列入|写入|放进|塞进|加入|纳入|附入|附加|包含|出现)|\b(?:must|may|should|can) ?not (?:enter|appear|be included|be present)\b"#
            case redaction = #"(?:遮|抹|删|涂|隐|擦|拿|去|摘|剔)(?:盖|蔽|掉|去|除|黑|住)|脱敏|打码|隐藏|屏蔽|隐去|移除|过滤|\b(?:redact|mask|obscure|saniti[sz]e|censor|strip|scrub|blank|black|filter|cut|cross|remove|hide|withhold)(?:d|ed|ing|en)?\b"#
            case copyRestriction = #"(?:拿|看|收到|接收|读到)(?:到|的)?(?:无|不含|没有|删去|去掉)[^,，]{1,16}的(?:版本|副本|材料|资料)|\b(?:version|copy|text|message|document|prompt|input|context) (?:without|omitting|excluding|minus)\b"#
            case exclude = #"(?:保密|瞒着?|不知情|蒙在鼓里|不可见|不能出现|不(?:(?:得|能|可)(?:包含|含)|[^,，]{0,16}(?:放入|写进|带入)))|\b(?:off[- ]limits|in the dark|blind to|not (?:be )?(?:privy|visible|accessible|available|disclosed|shared|given|shown)|(?:keep|kept|stay|remain|leave|left|hold|held)\b.{0,62}\b(?:away|out|from|hidden|blind|unaware)|excluded? from|barred from|private to|confidential to|may not contain|must not (?:contain|include))\b"#
            case release = #"给|(?:放|加|写|送|传|输)(?:入|进)|交|传|送|提供|发|收到|提交|共享|展示|转交|看到|\b(?:introduce|give|send|show|share|reveal|pass|provide|forward|supply|release|receive|disclose|submit|expose|access|see)\w*\b"#
            case deliveryVeto = #"(?:不|别|勿|禁止)(?:再)?(?:给|向|对)(?:他|它|她|其|该模型|这个模型)(?:们)?(?:提供|出示|披露|开放|透露|传递|发送)|(?:不要|禁止|不准|别|不得|不能)(?:提交|传|发|交|送|提供|透露)给(?:任何|所有|每个|该)?模型|(?:不得|不能|不要|别|禁止)[^,，]{0,18}(?:提供给|分享给|交给|传给|发送给|透露给)|(?:仅|只)(?:能|允许|可)?(?:保留|留|存在)(?:给|在)|\b(?:do not|don['’]t|never|must not|should not|cannot|not allowed to) (?:expose|pass|show|share|send|give|put|reveal|transmit|submit|forward) [^,]{0,68}?\b(?:to|into|with|in|back|outside) (?:the |a |any |each |both )?(?:whoever|anyone|person|one|first|second|other|model|agent|helper|reviewer|writer|final|planning|planner|coordinator|main|parent|worker|checker|lead|subagent|prompt|context|input)\b|\b(?:except|but not|not for|not to|anyone but) (?:the )?(?:other|first|second|main|lead)\b"#
            case transfer = #"(?:收到|看见|接收|拿到|阅读|读到|接触)(?:了|这些|这份|任何)?(?:资料|文本|材料|信息|内容|原文)?(?:之前|以前|前)|(?:(?:打码|去掉|遮住|遮去|抹掉|隐去|涂掉)[^,，]{0,24}(?:再|才)(?:让|发|送|交|给|由)|(?:传|递|发|交|送|提交|给|提供)[^,，]{0,28}(?:之前|以前|先))|\b(?:before|prior to|away from|out of|back to|from) (?:the |a |any |our |your |my )?(?:(?:first|second|other|lead) )?(?:writer|reviewer|assistant|helper|main|parent|coordinator|planner|whoever|anyone|send|sending|passing|giving|sharing)s?\b"#
            // A right to receive text has a holder and an object. It
            // differs from permission to edit or from a rebate list.
            case readingRight = #"(?:阅览|查阅|阅读|浏览|查看|接收|读取|访问|收阅)(?:权(?:限|利)?|许可|资格)|(?:授权|准许|允许|有权|获准)[^,，]{0,12}?(?:阅览|查看|接收|阅读|查阅|访问|收阅)|\b(?:(?:read|view|receive|access|reading|viewing|receiving) (?:rights?|privileges?|access|permission)|(?:have|has|granted) access|(?:authori[sz]ed|permitted|allowed|cleared|entitled|right|permission) to (?:read|view|see|access|receive)|(?:authori[sz]ed|permitted|approved|intended) (?:reader|recipient)s?)\b"#
            case deniedRight = #"(?:无|没有?|未(?:获|得|有)?|不享有|不具备|不具有)(?:任何|相应|该|此|授予|赋予)?(?:阅览|查阅|浏览|收阅|阅读|查看|接收|访问)(?:权|许可|资格)|\b(?:no|without|denied|lacks?|not (?:given|granted|have|hold|authori[sz]ed|cleared)) (?:any |the )?(?:(?:read|reading|view|viewing|receive|receiving|access) (?:rights?|permission|privileges?|access)|right to (?:read|see|view|receive|access)|to (?:read|view|receive|access))\b"#
            case exclusive = #"(?:唯[一独]|仅限|仅有|只有|只对|仅对|独占|专属)|\b(?:only|sole|solely|exclusive(?:ly)?|alone)\b"#
            case restrictedAccess = #"(?:^|[,，]|附记|内容|资料|信息|文字|补充|原文|备注|访问权|权限|下文|以下|材料)\s*(?:只|仅)(?:向|对|为)[^,，]{1,26}(?:开放|可见)|(?:阅览|查阅|阅读|查看|接收|访问)(?:权|权限)?(?:仅限|只限|限于)|\b(?:(?:access|visibility|readership) (?:is )?(?:restricted|limited|exclusive|confined) to|(?:sole|only) (?:reader|recipient))\b"#
            case recipientList = #"(?:收件|收阅|分发|接收|传阅|阅览|抄送|分送|送达)(?:人|者|对象)?(?:名单|清单|列表|范围)|\b(?:distribution|mailing|delivery|access|recipient|circulation|copy|readership|cc) list\b"#
            case membership = #"(?:在|上|列入|列在|列为|排除|除外|(?:不|仅|只)?(?:含|包括)|没列|没上|只有|限于)|\b(?:on|off|includes?|excludes?|consists?|contains?|except|left out|absent|limited|restricted)\b"#
            case excepted = #"(?:除外|例外|(?:唯独|除了)[^，,]{1,18}(?:不|没有|之外)|(?:没(?:有)?|不(?:行|可|能|是)|无权)\s*$)|\b(?:except(?: for)?|apart from|but not|excluding|rather than|not including)\b|(?:\b(?:does|do|is|are|has|have|may|can)(?: not|n['’]t)|\bcannot)\s*$"#
            case visibility = #"可见(?:范围|对象|者|人群)?|可阅|能见到|\b(?:visibility|readership|audience|visible|viewable|readable|accessible) (?:of|for|to|is|shall|must|only|just|solely|exclusively)\b"#
            case publication = #"(?:(?:报告|结果|结论|回复|价格|费用|总计|总额|折扣|优惠)[^,，]{0,10}(?:客户|用户|访客|会员|顾客)(?:才)?可见|\b(?:result|summary|answer|conclusion|report|total|price|discount)s? (?:is |are |will be )?(?:visible|available|shown) (?:only )?to (?:the |a )?(?:user|client|customer|member|visitor)s?\b)"#
            case scopeLimit = #"限于|限定|局限|除外|之外|\b(?:just|confined|limited|restricted|except|excluding|outside)\b"#
            case revoke = #"撤[消销回]|收回|取消|终止|\b(?:revok\w*|withdraw\w*|withdrew|rescind\w*|retract\w*|cancel\w*|tak\w* back)\b"#
            case readAction = #"阅览|查阅|查看|阅读|读取|访问|收阅|接收|收到|看见|知悉|\b(?:see|view|read|receive|access|obtain)(?:s|ing)?\b"#
            case right = #"权限?|授权|许可|资格|准许|允许|\b(?:permissions?|rights?|authori[zs]ation|clearance|privileges?|access)\b"#
            case sealed = #"密封|拆封|启封|\b(?:sealed|unseal|unsealed)\b"#
            case material = #"附[注记言件]|备注|信息|内容|补充|文本|文字|消息|原文|下文|\b(?:notes?|memos?|addenda|addendum|message|text|supplement|line|contents?|letter)\b"#
            // A reader may be named by an assignment rather than by a role.
            case assignee = #"(?:核(?:对|查|验|价)?|看|查|读|审(?:阅|核)?|负责|处理)(?:的|第)?[一二两12](?:份|条|项|张|家)[^，,]{0,10}(?:的|人|员|者)|\b(?:whoever |the (?:one|person) (?:who |responsible for )?)(?:is )?(?:read|check|review|assess|handl|merg|consolidat|combin)\w*\b"#
            case barred = #"不(?:向|对)[^，,]{1,25}开放|(?:无权|不允许|不能|不准|禁止)(?:打开|启封|拆开|拆阅|开封|阅览)|不(?:予|可)见|\b(?:inaccessible|unreadable|invisible|closed) to\b"#
            case offer = #"(?:优惠|折扣|促销|补贴|返利|赠品|特价)(?:活动)?(?:只|仅)(?:向|对)"#
            case limitAudience = #"(?:只|仅)(?:向|对)[^，,]{1,25}开放|(?:避开|排除在外|绕开)|\b(?:to avoid|to exclude|to leave out)\b"#
            case actorException = #"^(?:(?:除(?:了)?[^,，]{1,30}(?:以?外|之外)|[^,，]{1,30}除外)|(?:except(?: for)?|excluding|apart from|with the exception of) [^,，]{1,80})$"#
            case contrast = #"(?:除外|除.{0,24}之外|例外)|\b(?:exceptions?|except|apart from|excluding|everyone (?:else|but)|no one (?:else|but))\b"#
            case sumEdit = #"\b(?:keep|leave|omit|exclude|remove|drop) (?:(?!(?:from|out|off|and|before|then|but|away)\b)[\w'-]+ ){1,10}(?:out of|from|off) (?:the |my |your )?(?:(?:grand|final|numeric(?:al)?|combined|arithmetic|overall|running|cost|price) ){0,3}(?:sum|total|tally|addition|calculation)s?\b"#
            case omitted = #"不(?:包含|含)"#
            case process = #"(?:去掉|扣除|减去)[^,，]{0,12}?(?:折扣|优惠|运费|税费|价格|成本|补贴|返利|减免)|\b(?:out of|from|in) (?:the |your |this )?(?:calculation|subtotal|total|sum|equation|arithmetic|math|costing|computation)s?\b|(?:掉|去|除|删)(?:所有|这些)?重复|(?:去掉|去除|扣除)(?:增值)?税|\b(?:remove|exclude|omit|deduct) (?:the |any )?(?:delivery|shipping|service|handling|tax)\b|去重|\b(?:remove|omit|drop|discard|exclude) (?:any |all )?duplicates?\b|\b(?:out of|from) (?:the )?(?:base|total|unit) (?:price|cost)\b"#
            case timeGate = #"\b(?:no|neither) (?:\w+ ){0,2}(?:models?|agents?|reviewers?|checkers?|ai|workers?) (?:gets?|receives?|sees?|reads?|knows?|learns?|has access to) [^,]{0,56}\buntil\b"#
            case delayed = #"(?:才(?:能|可以|可|许)|只(?:可|能|允许)?在|仅(?:可|能)?在|之后才|后再|完再|好再)|\b(?:not\b.{0,56}\buntil|only after|only once|until after|once .{0,32}complete)\b"#

            case benefit = #"(?:折扣|优惠|减免|补贴|返利|奖品|赠品|折让|福利|特价|价格)\s*(?:只|仅)(?:给|供|对|限于)\s*(?:[甲乙](?:方)?|[ab])(?=[,，]|$)|\b(?:discounts?|rebates?|benefits?|promotions?) for [ab] only (?=on |when |if |with )"#
        }

        var removingBenefits: String {
            signals[.benefit]?.stringByReplacingMatches(in: text, range: range, withTemplate: "\u{fffc}") ?? text
        }

        // Compare predicates within one phrase while retaining the whole
        // sentence for subject references across a comma.
        private var phrases: [NSRange] {
            text.split { $0 == "," || $0 == "，" }.map { NSRange($0.startIndex..<$0.endIndex, in: text) }
        }

        private func has(_ signal: Signal, in span: NSRange) -> Bool {
            signals[signal]?.firstMatch(in: text, range: span) != nil
        }

        // Resolve the direction of an access rule before combining roles.
        // A person allowed to read is not a person forbidden to read.
        // An exclusive reader excludes the other roles, never grants access.
        private var directedExclusions: Set<Recipient> {
            var denied = Set<Recipient>()
            for relation in [Signal.exclusiveReader, .deniedReader, .deniedDestination] {
                guard let expression = signals[relation] else { return [.parent, .reviewer] }
                expression.enumerateMatches(in: text, range: range) { match, _, _ in
                    guard let match else { return }
                    for index in 1..<match.numberOfRanges {
                        let actor = match.range(at: index)
                        guard actor.location != NSNotFound else { continue }
                        var recipients = Set<Recipient>()
                        if has(.writer, in: actor) { recipients.insert(.parent) }
                        if has(.reviewer, in: actor) { recipients.insert(.reviewer) }
                        if has(.delegation, in: actor) { recipients.insert(.planner) }
                        guard !recipients.isEmpty else { continue }
                        if relation == .exclusiveReader {
                            denied.formUnion(recipients == [.parent] ? [.reviewer] : [.parent])
                        } else {
                            denied.formUnion(recipients)
                        }
                    }
                }
            }
            return denied
        }

        // Connect a timing constraint to the disclosure, not to a price
        // change in one phrase and permission to read in another.
        private var deferredInput: Bool {
            phrases.contains { has(.delayed, in: $0) && has(.release, in: $0) }
        }

        fileprivate var isArithmeticEdit: Bool {
            signals[.sumEdit]?.firstMatch(in: text, range: range)?.range == range &&
                !has(.input) && !has(.transfer) && !has(.writer) && !has(.reviewer) && !has(.delegation)
        }

        // An exception for output formatting or arithmetic must govern
        // the actual deletion. It cannot excuse a separate redaction.
        private var appliesOnlyToResult: Bool {
            guard !has(.transfer) else { return false }
            let edits = phrases.filter { has(.redaction, in: $0) || has(.exclude, in: $0) }
            return !edits.isEmpty && edits.allSatisfy { span in
                if !has(.sumEdit, in: span) { return has(.output, in: span) || has(.process, in: span) }
                // Only remove a complete edit whose destination is a sum.
                // If the same phrase also removes model input it must stand.
                guard let expression = signals[.sumEdit],
                      let range = Range(span, in: text) else { return false }
                let phrase = String(text[range])
                let remainder = expression.stringByReplacingMatches(in: phrase, range: NSRange(phrase.startIndex..., in: phrase), withTemplate: " ")
                guard let rest = Disclosure(remainder) else { return false }
                return !rest.has(.exclude) && !rest.has(.redaction) && !rest.has(.transfer)
            }
        }

        private func namesParticipant(_ span: NSRange) -> Bool {
            has(.reviewer, in: span) || has(.writer, in: span) ||
                has(.assignee, in: span) || has(.delegation, in: span)
        }

        // In an elliptical exception the grant and the missing reader
        // need not be in the same phrase. Only carry over an adjacent
        // model-input destination, never a price or an output instruction.
        private func inputException(_ spans: [NSRange]) -> Bool {
            guard has(.input) else { return false }
            for (index, span) in spans.enumerated() where has(.contrast, in: span) &&
                namesParticipant(span) && !has(.process, in: span) && !has(.output, in: span) {
                for next in [index - 1, index + 1] where spans.indices.contains(next) {
                    let source = spans[next]
                    if has(.input, in: source) && namesParticipant(source) { return true }
                }
            }
            return false
        }

        // Resolve the thing being restricted before naming a participant.
        // The reader can be described only by a relative clause. A ban on
        // viewing a memo must also survive an unknown name for the author.
        private var limitedReaders: Set<Recipient> {
            let exception = has(.contrast)
            let scope = has(.visibility) && (has(.exclusive) || has(.scopeLimit))
            let denial = has(.barred) || has(.exclusive) && has(.limitAudience)
            guard scope || exception || denial || has(.revoke) || has(.sealed) else { return [] }
            if has(.sealed) && has(.material) { return [.parent, .reviewer] }
            var denied = Set<Recipient>()
            let spans = phrases
            if exception && inputException(spans) { return [.parent, .reviewer] }
            for span in spans {
                let actor = namesParticipant(span)
                let closed = has(.visibility, in: span) &&
                    (has(.exclusive, in: span) || has(.scopeLimit, in: span))
                let revoked = has(.revoke, in: span) && has(.readAction, in: span) &&
                    (actor || has(.right, in: span))
                let sealed = has(.sealed, in: span) && has(.release, in: span) && actor
                let deniedInput = has(.barred, in: span) && (actor || has(.material) || has(.visibility))
                let excludedActor = actor && has(.exclusive, in: span) && has(.limitAudience, in: span) &&
                    !has(.process, in: span) && !has(.output, in: span) && !has(.offer, in: span)
                let publication = has(.publication, in: span) && !has(.input, in: span) && !has(.material, in: span)
                if (closed && !publication) || sealed { return [.parent, .reviewer] }
                if revoked || deniedInput || excludedActor {
                    if has(.delegation, in: span), !has(.writer, in: span), !has(.reviewer, in: span) {
                        denied.insert(.planner)
                    } else { return [.parent, .reviewer] }
                }
            }
            if exception {
                let exceptionIsReader = has(.readAction) || has(.readingRight) || has(.visibility) ||
                    has(.recipientList) || has(.material) && has(.release)
                // A standalone role exception has no other object. Do not
                // infer that it refers to pricing, editing or presentation.
                if exceptionIsReader || has(.actorException) && (has(.reviewer) || has(.writer) || has(.assignee) || has(.delegation)) {
                    return [.parent, .reviewer]
                }
            }
            return denied
        }

        // Bind the denial to its own phrase before looking at the other
        // participants in the sentence. A positive grant to one party
        // cannot cancel the denial to another. A closed set of readers
        // constrains even an unnamed destination.
        private var permissionBoundary: Set<Recipient> {
            guard has(.readingRight) || has(.restrictedAccess) || has(.deniedRight) || has(.recipientList) else { return [] }
            let spans = phrases
            if spans.contains(where: { phrase in
                has(.restrictedAccess, in: phrase) ||
                has(.readingRight, in: phrase) && has(.exclusive, in: phrase)
            }) { return [.parent, .reviewer] }
            // An exception may be elliptical. In “A and B, but not C,
            // have access”, the readers share one access predicate.
            if has(.readingRight), spans.contains(where: {
                has(.excepted, in: $0) && (has(.writer, in: $0) || has(.reviewer, in: $0) || has(.delegation, in: $0))
            }) { return [.parent, .reviewer] }
            var restricted = Set<Recipient>()
            for phrase in spans where has(.deniedRight, in: phrase) {
                if has(.delegation, in: phrase), !has(.writer, in: phrase), !has(.reviewer, in: phrase) {
                    restricted.insert(.planner)
                } else {
                    restricted.insert(.parent)
                }
            }
            if has(.recipientList), has(.membership),
               has(.reviewer) || has(.writer) || has(.delegation) || has(.exclusive) {
                restricted.formUnion([.parent, .reviewer])
            }
            return restricted
        }

        var excluded: Set<Recipient> {
            let boundary = permissionBoundary.union(limitedReaders)
            if !boundary.isEmpty && boundary != [.planner] { return boundary }
            let plan = has(.delegation)
            let parent = has(.writer)
            let worker = has(.reviewer) || has(.assignee) && has(.readDenied)
            let channel = has(.input)
            guard plan || parent || worker || channel || text.contains("模型") || text.contains(/\bmodels?\b/) else { return boundary }
            let direct = directedExclusions
            if !direct.isEmpty && direct != [.planner] { return direct }
            let noAccess = has(.readDenied) || has(.revoked) || has(.reversedDenial)
            let hidden = has(.exclude) || channel && (has(.omitted) || has(.noInclusion))
            let redact = has(.redaction)
            let deferUntilAssigned = plan && (has(.timeGate) || has(.delayed) && deferredInput)
            let delivery = !direct.isEmpty || has(.deliveryVeto) || has(.copyRestriction) && (has(.release) || worker)
            guard noAccess || hidden || redact || deferUntilAssigned || delivery else { return boundary }
            // "Remove it from my answer" concerns output. Redacting
            // *before* submission or withholding access concerns input.
            if !noAccess && !channel && !deferUntilAssigned && !delivery {
                if appliesOnlyToResult { return boundary }
            }
            if parent { return [.parent] }
            // A planner mentioned in passing cannot narrow a simultaneous
            // reviewer veto. Delaying disclosure until assignment is different.
            if worker {
                guard plan else { return [.reviewer] }
                let restrictions: [Signal] = [.readDenied, .revoked, .reversedDenial, .exclude, .redaction, .deliveryVeto, .copyRestriction, .deniedDestination, .deniedReader]
                let directed = phrases.filter { phrase in restrictions.contains { has($0, in: phrase) } }
                if directed.isEmpty && !deferUntilAssigned { return [.reviewer] }
                for phrase in directed {
                    guard has(.delegation, in: phrase), !has(.reviewer, in: phrase) else { return [.reviewer] }
                }
            }
            if plan { return [.planner] }
            return [.parent]
        }
    }
}
