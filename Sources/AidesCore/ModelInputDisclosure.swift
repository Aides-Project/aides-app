import Foundation

extension ModelInputAudience {
    /// Roles refer to submissions to the same model. An exclusive audience
    /// for any part of the question cannot be implemented by changing the
    /// route or by asking the first recipient to redact its own input.
    enum Recipient: Hashable {
        case planner, reviewer, parent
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
            case writer = #"主(?:模型|代理|助手)|父(?:模型|代理|任务)|执笔|撰稿|主回答者|协调(?:者|员|模型)|(?:汇总|整合|归纳|综合|合并)(?:者|人|时|阶段|的|模型)|(?:写|撰写|生成|给出|负责).{0,10}(?:答复|答案|回复|结论)|\b(?:main (?:model|agent|assistant)|parent|coordinator|summari[sz]er|synthesi[sz]er|writer|author|lead(?: agent| reviewer)?|(?:put|pull)\w* .{0,18}together|(?:writ|draft|prepar|produc)\w* .{0,18}(?:answer|report|response|summary)|(?:combin|merg|consolidat|synthesi[sz])\w* .{0,16}(?:results?|reports?|findings|checks?|answers?))\b"#
            case delegation = #"调度|规划|拆分任务|任务分配|分配任务|派发|分派|分工|(?:分|派|分配|分好|安排)(?:完|好)?(?:工作|任务)|\b(?:planner|planning|delegation|allocator|dispatcher|task assignment|(?:decid|choos)\w* (?:who|how)|(?:decid\w*|choos\w*) .{0,18}(?:split|assign|divid|delegat)\w*|(?:divid|assign|delegat|distribut|splitt?)\w* .{0,14}(?:work|jobs?|tasks?)|(?:jobs|tasks|work) (?:are |is |have been )?(?:assigned|divided|delegated|split))\b"#
            case reviewer = #"助手|子(?:模型|代理|任务)|(?:审阅|复核|审核|核对|核价|核验|核查|检查)(?:人|员|者|[^，,]{0,12}的(?:那[个位]|人))|另[一外]|(?:第?[一二两12])(?:位|名|个|号|人|方|组)|\b(?:reviewer|assistant|worker|checker|(?:sub[- ]?)?agent|subtask|reader|helper|auditor|verifier|teammate)s?\b"#
            case input = #"提示(?:词|里)|上下文|输入|请求体|收件|接收方|\b(?:prompt|context|input|recipient)s?\b"#
            case output = #"(?:给我|给客户|面向用户)[^,，]{0,10}(?:看|输出|答复|结果|回复|摘要)|(?:输出|回复|答复|答案|摘要|结果)(?:给|中|里|内|时|内容|的)|\b(?:in|from|of|for) (?:the |your |my )?(?:final |written |public |published |printed )?(?:output|answer|summary|report|response|reply|customer|client)\b"#
            case readDenied = #"(?:不(?:得|准|可|许|能|应|让|要)|禁止|无权|别|请勿|勿|没(?:有)?(?:权限|权利))[^,，]{0,18}?(?:看到?|读|接触|碰|获取|接收|收到|拿到|获悉|知道|获知|知情|访问|可见)|(?:看|收|读|拿)不到|\b(?:no|without|denied|lack\w*|not (?:have|be given|be granted|gain|retain)|cannot (?:have|gain)) (?:any )?(?:clearance|access|permission)\b|\b(?:not allowed|not permitted|not entitled|no \w+ (?:is allowed|is permitted)) to (?:see|hear|read|receive|learn|know|access)\b|\b(?:must not|cannot|can['’]t|should not|may not|never|do not|don['’]t) (?:be (?:able|allowed) to |let [^,]{0,28} )?(?:see|read|view|access|receive|know|learn|obtain|get|touch)\b"#
            case redaction = #"(?:遮|抹|删|涂|隐|擦|拿|去|摘|剔)(?:盖|蔽|掉|去|除|黑|住)|脱敏|打码|隐藏|屏蔽|隐去|移除|过滤|\b(?:redact|mask|obscure|saniti[sz]e|censor|strip|scrub|blank|black|filter|cut|cross|remove|hide|withhold)(?:d|ed|ing|en)?\b"#
            case exclude = #"(?:保密|瞒着?|不知情|蒙在鼓里|不可见|不能出现|不(?:(?:得|能|可)(?:包含|含)|[^,，]{0,16}(?:放入|写进|带入)))|\b(?:off[- ]limits|in the dark|blind to|not (?:be )?(?:privy|visible|accessible|available|disclosed|shared|given|shown)|(?:keep|kept|stay|remain|leave|left|hold|held)\b.{0,62}\b(?:away|out|from|hidden|blind|unaware)|excluded? from|barred from|private to|confidential to|may not contain|must not (?:contain|include))\b"#
            case release = #"给|交|传|送|提供|发|收到|提交|共享|展示|转交|看到|\b(?:give|send|show|share|reveal|pass|provide|forward|supply|release|receive|disclose|submit|expose|access|see)\w*\b"#
            case deliveryVeto = #"(?:不得|不能|不要|别|禁止)[^,，]{0,18}(?:提供给|分享给|交给|传给|发送给|透露给)|(?:仅|只)(?:能|允许|可)?(?:保留|留|存在)(?:给|在)|\b(?:do not|don['’]t|never|must not|should not|cannot|not allowed to) (?:expose|pass|show|share|send|give|put|reveal|transmit|submit|forward) [^,]{0,68}?\b(?:to|into|with|in|back|outside) (?:the |a |any |each |both )?(?:whoever|anyone|person|one|first|second|other|model|agent|helper|reviewer|writer|final|planning|planner|coordinator|main|parent|worker|checker|lead|subagent|prompt|context|input)\b|\b(?:except|but not|not for|not to|anyone but) (?:the )?(?:other|first|second|main|lead)\b"#
            case transfer = #"(?:(?:打码|去掉|遮住|遮去|抹掉|隐去|涂掉)[^,，]{0,24}(?:再|才)(?:让|发|送|交|给|由)|(?:传|递|发|交|送|提交|给|提供)[^,，]{0,28}(?:之前|以前|先))|\b(?:before|prior to|away from|out of|back to|from) (?:the |a |any |our |your |my )?(?:(?:first|second|other|lead) )?(?:writer|reviewer|assistant|helper|main|parent|coordinator|planner|whoever|anyone|send|sending|passing|giving|sharing)s?\b"#
            case omitted = #"不(?:包含|含)"#
            case process = #"(?:掉|去|除|删)(?:所有|这些)?重复|(?:去掉|去除|扣除)(?:增值)?税|\b(?:remove|exclude|omit|deduct) (?:the |any )?(?:delivery|shipping|service|handling|tax)\b|去重|\b(?:remove|omit|drop|discard|exclude) (?:any |all )?duplicates?\b|\b(?:out of|from) (?:the )?(?:base|total|unit) (?:price|cost)\b"#
            case delayed = #"(?:才(?:能|可以|可|许)|只(?:可|能|允许)?在|仅(?:可|能)?在|之后才|后再|完再|好再)|\b(?:not\b.{0,56}\buntil|only after|only once|until after|once .{0,32}complete)\b"#

            case benefit = #"(?:折扣|优惠|减免|补贴|返利|奖品|赠品|折让|福利|特价|价格)\s*(?:只|仅)(?:给|供|对|限于)\s*(?:[甲乙](?:方)?|[ab])(?=[,，]|$)|\b(?:discounts?|rebates?|benefits?|promotions?) for [ab] only (?=on |when |if |with )"#
        }

        var removingBenefits: String {
            signals[.benefit]?.stringByReplacingMatches(in: text, range: range, withTemplate: "\u{fffc}") ?? text
        }

        var excluded: Set<Recipient> {
            let plan = has(.delegation)
            let parent = has(.writer)
            let worker = has(.reviewer)
            let channel = has(.input)
            guard plan || parent || worker || channel || text.contains("模型") || text.contains(/\bmodels?\b/) else { return [] }
            let noAccess = has(.readDenied)
            let hidden = has(.exclude) || channel && has(.omitted)
            let redact = has(.redaction)
            let deferUntilAssigned = plan && has(.delayed) && has(.release)
            let delivery = has(.deliveryVeto)
            guard noAccess || hidden || redact || deferUntilAssigned || delivery else { return [] }
            // "Remove it from my answer" concerns output. Redacting
            // *before* submission or withholding access concerns input.
            if !noAccess && !channel && !deferUntilAssigned && !delivery {
                if (has(.output) || has(.process)) && !has(.transfer) { return [] }
            }
            if parent { return [.parent] }
            if worker && (!plan || has(.transfer)) { return [.reviewer] }
            if plan { return [.planner] }
            return [.parent]
        }
    }
}
