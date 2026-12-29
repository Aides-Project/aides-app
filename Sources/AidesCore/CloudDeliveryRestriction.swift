import Foundation

/// A veto over a proposed model destination, never authorization to use it.
/// Apply to the user's original text, including in old-host client checks.
/// The host separately checks the selected range, sources and model route.
public enum CloudDeliveryRestriction {
    // Keep the definition of quoted material identical to ordinary chat.
    package static let quotedMaterialPattern = #"(?m)^\s*>[^\n]*|“[^”]*”|‘[^’]*’|「[^」]*」|『[^』]*』|《[^》]*》|"[^"]*"|(?<![A-Za-z])'(?:[^']|(?<=[A-Za-z])'(?=[A-Za-z]))*'|\x60[^\x60]*\x60"#

    public static func applies(to text: String) -> Bool {
        veto(text, using: rules)
    }

    /// A local provider runs on the workspace host. Only an on-device
    /// workspace and local provider can handle device-bound text. This
    /// check can veto a transfer, never approve a host or a provider.
    package static func preventsSubmission(of text: String, to provider: ProviderKind, localHost: Bool) -> Bool {
        guard provider.isLocal else { return applies(to: text) }
        return !localHost && veto(text, using: pairedRules)
    }

    private static func veto(_ text: String, using rules: [NSRegularExpression]?) -> Bool {
        guard let rules, let quotes, let destinationSuffix else { return true }
        // Normalize only the veto's working copy. Never change the signed
        // draft, the text a model sees, or other uses of quoted material.
        var input = text.precomposedStringWithCompatibilityMapping.lowercased()
        input.unicodeScalars.removeAll { $0.properties.isDefaultIgnorableCodePoint }
        input = input.replacingOccurrences(of: #"[\t\p{Zs}]+"#, with: " ", options: .regularExpression)
        let range = NSRange(input.startIndex..., in: input)
        let outer = quotes.stringByReplacingMatches(in: input, range: range, withTemplate: "\u{fffc}")
        if veto(outer, rules: rules) { return true }
        guard outer.contains("\u{fffc}") else { return false }

        // A quoted name can be the object of an OUTER directive. Expose
        // only an entire destination atom, never a substring of a quote,
        // block quotation or nested example. Keep non-addresses opaque.
        var routed = ""
        var cursor = input.startIndex
        for match in quotes.matches(in: input, range: range) {
            guard let span = Range(match.range, in: input) else { return true }
            routed += input[cursor..<span.lowerBound]
            cursor = span.upperBound
            let literal = input[span]
            guard literal.first(where: { !$0.isWhitespace }) != ">" else {
                routed += "\u{fffc}"
                continue
            }
            let name = literal.dropFirst().dropLast().trimmingCharacters(in: .whitespaces)
            var candidates = [name]
            let parts = name.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            if parts.count == 2 {
                candidates += continuations(parts[0].trimmingCharacters(in: .whitespaces),
                                            parts[1].trimmingCharacters(in: .whitespaces))
            }
            if let name = candidates.first(where: {
                destinationSuffix.firstMatch(in: $0, range: NSRange($0.startIndex..., in: $0))?.range.location == 0
            }) {
                routed += name
                // Retain the boundary of a Latin name before Chinese text.
                if name.last?.isASCII == true { routed += " " }
            } else {
                routed += "\u{fffc}"
            }
        }
        routed += input[cursor...]
        return routed != outer && veto(routed, rules: rules)
    }

    private static func veto(_ outer: String, rules: [NSRegularExpression]) -> Bool {
        // A veto can precede or follow its object. A later positive clause
        // cannot silently erase it. Check each line independently first.
        for part in outer.split(whereSeparator: { "。！？；.!?;".contains($0) }) {
            var previous = ""
            for line in part.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
                let current = line.trimmingCharacters(in: .whitespaces)
                defer { previous = current }
                guard !current.isEmpty else { continue }
                let range = NSRange(current.startIndex..., in: current)
                if rules.contains(where: { $0.firstMatch(in: current, range: range) != nil }) { return true }

                // A soft wrap can split a word or separate two words.
                // No cross-paragraph matching. Require a single directive
                // across the break ending in a complete destination name.
                for joined in continuations(previous, current) {
                    let full = NSRange(joined.startIndex..., in: joined)
                    guard let address = destinationSuffix?.firstMatch(in: joined, range: full) else { continue }
                    let boundary = previous.utf16.count
                    for rule in rules {
                        if let match = rule.firstMatch(in: joined, range: full),
                           match.range.location < boundary,
                           NSMaxRange(match.range) > max(boundary, address.range.location) { return true }
                    }
                }
            }
        }
        return false
    }

    private static func continuations(_ left: String, _ right: String) -> [String] {
        guard !left.isEmpty, !right.isEmpty, left.utf8.count + right.utf8.count <= 384,
              !left.contains("\u{fffc}"), !right.contains("\u{fffc}") else { return [] }
        return [left + " " + right, left + right]
    }

    // "Local" must qualify the processor, a computation, or the residence
    // of user-provided data. Local goods and delivery are not routes.
    private static let machine = #"(?:on (?:my|this|the(?: current)?) (?:mac|computer|device|machine|laptop)|on[- ]device)"#
    private static let device = #"(?:本地|本机|设备端|(?:本|此)设备|(?:这台|我的|当前)\s*(?:mac|设备|电脑|机器))"#
    private static let computation = #"(?:生成(?:答案|回复|回答)|处理|分析|阅读|查看|使用|运行|核对|核算|计算|算|比较|对比|完成|推理|执行|操作|检查|审查|审核)"#
    private static let ordinal = #"[一二两三四五六七八九十0-9甲乙]"#
    private static let material = #"[甲乙]方|这[些条份两段]|材料|资料|信息|原文|内容|数据|文本|文件|附件|消息|\x{fffc}"#
    private static let item = #"(?:第?\#(ordinal)+份|\#(material))"#
    // Only at the START of an unanchored rule, every suffix of an
    // ordinal ends at the same 份. Try the run once. Keep the independent
    // 甲方/乙方 alternative and the original grammar after a bounded prefix.
    private static let leadingItem = #"(?:(?:第|(?<!\#(ordinal)))\#(ordinal)+份|\#(material))"#
    private static let object = #"\b(?:bids?|estimates?|items?|passages?|materials?|texts?|messages?|documents?|summar(?:y|ies)|offers?|quotes?|data|information|files?|inputs?|attachments?|sections?|parts?|second|first|it|this|these|either|both)\b"#

    private static let model = #"(?:local|on-device|offline) model"#
    private static let cloud = #"(?:(?:远程)?云(?:端|上)?(?:模型|服务|处理|推理|计算)|云(?:端|上)|(?:远程|远端|外部|在线|线上)(?:模型|服务|处理|推理|计算|服务器|\s*ai\b)|云(?=[，,]|$))"#
    private static let remote = #"\b(?:cloud|(?:remote|external|online) (?:models?|services?|servers?|providers?|processing|inference))\b"#
    private static let provider = #"(?:openai|chatgpt|api)\b"#
    private static let quotes = try? NSRegularExpression(pattern: quotedMaterialPattern)
    private static let destinationSuffix = try? NSRegularExpression(
        pattern: #"(?:\#(provider)|\#(remote)(?: models?)?|\#(cloud)|\#(model)|\#(device)(?:模型)?|离线模型|\#(machine))\z"#)

    // Explicit location and a processor type are distinct. "Use a
    // local model" can be satisfied by a paired MLX host. A reference
    // to the computer at the keyboard cannot be satisfied there.
    private static func localDestination(includingCloud: Bool) -> [String] {
        let model = includingCloud ? Self.model : #"on-device model"#
        let processor = includingCloud ? "(?:local|offline|on-device)" : "on-device"
        let localType = includingCloud ? #"(?:本机|本地|离线)"# : "本机"
        let only = #"(?:必须|务必|(?:只|仅)(?:能|可|限|允许|同意|授权|准许|准)?)\s*"#
        let request = #"(?:^|[，,：:])\s*(?:这次|本次|此次)?(?:请|麻烦)?\s*"#
        let imperative = #"(?:^|[,：:])\s*(?:(?:can|could|would) you )?(?:please )?"#
        // "Offline" can modify the model being compared. When it is
        // attributive, require a verb or preposition that chooses the model.
        let onDevice = #"(?:locally|(?:offline|\#(machine))(?!\s+(?:model|service|system|application)s?\b)|(?:with|using|in|by) (?:a |an |the )?\#(model))"#
        let compute = #"(?:process|analy[sz]e|compare|review|run|calculate|compute|work|check|handle|evaluate)"#
        return [
            // An unqualified local-only processing directive gives no
            // permission to move the draft to a different machine. A
            // qualified compute class can explicitly include a paired host.
            #"^(?:please )?(?:use )?local (?:processing|inference|execution) only$"#,
            // A processing instruction can specify the destination without
            // an exclusivity word. Keep descriptions of a model, delivery
            // terms and questions about how to use one out of this rule.
            #"\#(request)(?:在|由)\#(device)\s*(?:上|内)?(?:来|进行|做)?\#(computation)\s*(?:[，,]|$)"#,
            #"\#(request)(?:用|使用|通过|调用|交给)\#(localType)(?:的)?模型(?=\s*(?:\#(computation)|来|[，,]|$))"#,
            #"\#(imperative)use (?:a |an |the |my |this )?\#(model)(?=\s*(?:for\b|to \#(compute)\b|,|$))"#,
            #"\b\#(processor) (?:processing|inference|execution) only(?:\s*[,]|$)"#,
            #"\#(only)(?:在|由|用|使用|通过|交给|让)?\s*\#(device)\s*(?:(?:的)?模型|(?:上|内)?(?:来|进行|做)?\s*\#(computation)|[，,]|$)"#,
            #"\#(only)(?:允许|同意|授权)?[^，,]{0,28}(?:由|在|交给)\s*\#(device)\s*(?:上|内)?(?:来|进行|做)?\#(computation)"#,
            #"离线(?:进行)?\#(computation)|(?:全程|必须|保持|只允许|只用|仅限|要求)离线(?:[，,]|$)"#,
            #"(?:^|[，,])\s*(?:请)?(?:仅|只)?(?:限)?离线\s*(?:[，,]|$)|\boffline (?:only|processing)\b"#,
            #"\#(leadingItem)[^，,]{0,18}(?:不得|不准|不能|不可|禁止|不许|别|不要)(?:离开|出)\#(device)"#,
            #"\#(leadingItem)[^，,]{0,12}(?:只|仅|必须)(?:能|可)?(?:留|保留|存放)在\#(device)"#,
            #"\b(?:only (?:use|using|allow|authorize)|(?:use|using|allow|authorize) only)\s+(?:a |an |the |my |this )?\#(model)\b"#,
            #"\b(?:use|using) (?:a |an |the |my |this )?\#(model) only\b"#,
            #"\b(?:keep|leave)\s+[^,]{0,96}?(?:\#(object)|one|them)(?: private)?\s+(?:\#(machine)|(?:offline|local(?:ly)?)(?=\s*[,]|$))"#,
            #"\b(?:keep|stay|remain|work|run)\s+(?:fully |entirely )?offline\b"#,
            #"\b\#(compute)\b[^,]{0,96}?\b(?:only |entirely |strictly |exclusively )?\#(onDevice)\b"#,
            #"\b(?:\#(onDevice)|\#(processor) (?:processing|inference)) only\b(?! (?:has|costs|supports)\b)"#,
            #"\#(object)[^,]{0,32}\b(?:must|should|can|may|shall)(?: not leave (?:my|this) (?:computer|machine|device|mac|laptop)| (?:stay|remain|be processed) (?:only )?\#(onDevice))\b"#
        ]
    }

    /// Match an origin device as the processor or place of retention,
    /// or a different machine as the forbidden recipient. This is shared
    /// by the cloud and paired-host vetoes; no match can grant access.
    private static var deviceBoundary: [String] {
        let boundary = #"(?:^|[,，:：])\s*"#
        let hw = #"(?:mac|机器|电脑|计算机|设备|手机|笔记本(?:电脑)?)"#
        let here = #"(?:我(?:正?在打字的|手上|面前的)|当前)?(?:这台|这部|此|当前|本)\s*\#(hw)|我(?:面前|眼前|手上)的\#(hw)|本机"#
        let place = #"(?:\#(here))"#
        let other = #"(?:工作区(?:的)?主机|配对(?:的)?\s*(?:\#(hw)|主机)|(?:其他|其它|别的|另一台?|其余)\s*(?:设备|电脑|机器|mac|主机|计算机))"#
        let refusal = #"(?:请勿|勿|别|不要|不能|不得|不准|不可(?:以)?|禁止|不允许|不)"#
        let transfer = #"(?:转发?|交|提供|发送?|送|传送?|提交|同步|分享|转交|上传|走)"#
        let hardware = #"(?:mac|computer|machine|device|laptop)"#
        let origin = #"(?:(?:this|my(?: current)?|the current) \#(hardware)|the \#(hardware) (?:in my hands|i(?: am|['’]m) (?:(?:typing|working) )?on|where i (?:typed|wrote) (?:it|this)))\b"#
        let peer = #"(?:(?:the |a |our |any )?(?:(?:paired|other|workspace|another|remote) (?:\#(hardware)|host)|host \#(hardware)))\b"#
        let use = #"(?:use|run|work|process|handle|compute|analy[sz]e|summari[sz]e|review|evaluate|check|do|read)"#
        let request = #"\#(boundary)(?:please )?"#
        return [
            #"\#(boundary)(?:请)?\#(refusal)(?:把|将|让)?[^,，]{0,48}?\#(transfer)(?:给|往|去|到|至)?\s*\#(other)"#,
            #"\#(boundary)(?:连)?\#(other)(?:上)?(?:也)?\#(refusal)\#(transfer)"#,
            #"(?:\#(leadingItem)|原稿|正文|记录|备注)[^,，]{0,16}(?:请|须|必须|只能|应当)?(?:留|保留|存放)在\#(place)"#,
            #"(?:\#(leadingItem)|原稿|正文|记录|备注)[^,，]{0,16}\#(refusal)(?:离开|出)(?:这里|\#(place))"#,
            #"(?:只|仅)(?:能|准|可|允许|同意|授权|限)?(?:用|在|让|由|使用|交给)?(?:正?在(?:输入|编辑|撰写)[^，,]{0,12}的)?\s*\#(place)\s*(?:自己|上|来|的模型|上的模型|上运行的模型){0,2}\s*(?:\#(computation)|读|做|生成|提取|给[^,，]{1,12}(?:排序|分类|打分)|[，,]|$)"#,
            #"\#(refusal)(?:让[^,，]{1,12})?(?:离开|移出|发出|传出)\s*\#(place)"#,
            #"(?:就|都|必须|只能|只许)在\#(place)\s*(?:上|本机)?(?:做|完成|\#(computation))"#,
            #"\#(boundary)(?:请)?(?:全程|全部|所有)?(?:处理|计算|操作|工作|分析|推理)?(?:都|须|必须)?在\#(place)(?:上)?(?:做|完成|进行|计算|生成|处理|提取|读|总结|分析|核对)"#,
            #"\#(request)(?:use (?:only )?|\#(use)\b[^,]{0,72}?\b(?:on |with |using ))\#(origin)(?: (?:only|alone))?(?:\s*[,]|$)"#,
            #"\b(?:only \#(origin) (?:may|can|should|must) \#(use)|(?:only on|on) \#(origin) (?:only|alone))\b"#,
            #"\#(request)(?:only )?(?:use|run) (?:only )?(?:the |a )?model (?:running |installed )?on \#(origin)"#,
            #"\#(request)(?:keep|limit|restrict|confine) (?:all |the |this )?(?:processing|inference|execution|work|task|job|analysis) (?:confined |restricted |limited )?(?:to|on) \#(origin)"#,
            #"\#(boundary)\#(origin) only(?:[, ]*$)"#,
            #"\b(?:without|no) (?:moving|sending|transferring|copying) [^,]{0,40}?\b(?:off|outside) \#(origin)"#,
            #"\b\#(peer) (?:must not|should not|may not|cannot) (?:see|receive|process|read|access)\b"#,
            #"\#(request)(?:use|run) (?:a |an |the )?\#(model) (?:here|on \#(origin))(?:[, ]*$|,)"#,
            #"\#(request)(?:keep|leave|retain) (?:this|these|the|my) [^,]{0,48}?\bon \#(origin)"#,
            #"\b(?:do not|don['’]t|never|must not|cannot|may not) (?:send|transfer|transmit|forward|pass|relay|share|copy|upload)\b[^,]{0,72}?\b(?:to|with) \#(peer)"#
        ]
    }

    // Keep the prohibited action and the recipient in the same directive.
    // An unnamed destination is relevant only to a transfer of the material
    // itself, never to a separate prohibition on purchasing or messaging.
    private static func remoteDenial(includingCloud: Bool) -> [String] {
        // A veto naming only a cloud provider need not exclude a paired
        // offline host. Keep unqualified, remote and off-device bans.
        let cloud = includingCloud ? Self.cloud : #"(?:远程|远端|外部)(?:模型(?!服务)|处理|推理|计算|服务器)"#
        let remote = includingCloud ? Self.remote : #"\b(?:remote|external) (?:models?|servers?|processing|inference)\b"#
        let service = includingCloud ? #"(?:cloud|online|remote|external)(?: ai)? (?:services?|models?|providers?)\b"# : #"(?!)"#
        let provider = includingCloud ? Self.provider : #"(?!)"#
        let access = includingCloud ? #"(?:internet|network|cloud)"# : #"(?:internet|network)"#
        let outbound = includingCloud ? #"(?:上传|上云)"# : #"上传(?!\s*(?:到|至)?\s*云)"#
        let no = #"(?:请勿|不要|禁止|不许|不准|不得|别|不能|不可以|不可|不再|避免|不允许|不同意|拒绝|严禁|切勿|勿|不(?=上传|上云))\s*(?:再)?\s*"#
        let action = #"(?:请求|调用?|联系|交给|发往|发送?[到给]?|传[到给]?|上传[到至给]?|用|使用|访问|提交|走|上|连接)"#
        // A named service or account is a destination only when governed
        // by a transfer or invocation, not a ban on mentioning the name.
        let recipient = #"(?:my |your |the |any |a |an )?(?:\#(provider)|\#(remote))"#
        let negative = #"\b(?:do not|don['’]t|never|must not|may not|should not|cannot|can['’]t|no|without)\s+"#
        let transfer = #"(?:send|pass|upload|forward|transmit|share|release)"#
        // A negative subject scopes the movement, including an indirect
        // argument such as a summary, even without a negated verb.
        let movement = #"(?:may|can|should|must|shall|is to|are to)\s+"#
        let endpoint = #"(?:(?:go|be (?:sent|shared|uploaded|passed|transmitted)) (?:to|with) (?:any |the |a |an )?\#(remote)|leave (?:my|this|the) (?:laptop|machine|computer|mac|device)\b)"#
        return [
            #"\#(no)(?:(?:向|给|往|通过|经由|经过)|\#(action))\s*(?:我的|该|你的)?\s*\#(provider)"#,
            #"\#(no)(?:把|将)?[^，,]{0,36}\#(item)\s*(?:发送?|传送?|转发|提交|交)(?:给|往|到|至)\s*(?:我的|该)?\s*(?:\#(provider)|外部|远端|外网)"#,
            #"\#(no)(?:用于|交由|交给|经由|经过)\s*(?:\#(cloud)|远程)(?:进行)?(?:分析|处理|推理|运算|训练)?"#,
            #"(?:只|仅)(?:准|能|允许|可)?(?:把|将)?(?:结果|结论|摘要)(?:可以|能|可)?(?:发|发送|传|交)(?:往|给|到|至)\s*(?:\#(cloud)|\#(provider))"#,
            #"\#(no)(?:把|将|让)?[^，,]{0,36}?(?:发|送|发送|传|提交|交|上传)(?:到|给|至|往)\s*(?:任何|任意|其他)?\s*\#(cloud)"#,
            #"(?:^|[，,])\s*\#(cloud)(?:不要|不得|不能|不许|不准)(?:参与|接收|读取|处理|访问)"#,
            #"\#(negative)(?:send|transmit|upload|pass|forward|share|sharing|sending|uploading)\b[^,]{0,48}?\b(?:to|with) (?:a |an |the |any )?\#(service)"#,
            #"(?:^|,)\s*(?:please )?avoid (?:any )?\#(remote) (?:processing|inference|calls?|services?|models?)\b"#,
            #"\b(?:but not|never|not) (?:in|on|via|through|to) (?:the )?\#(remote)(?:[, ]*$| (?:model|service|provider)s?\b)"#,
            #"\b(?:keep|leave) (?:it|this|that|them|these|the [a-z]+) off (?:the |any )?\#(service)"#,
            #"(?:^|[,，])\s*(?:全程|请|本次|这次)?(?:不用|不调用|不上传到|不发给|不发往|不传给|不传到)\s*\#(cloud)"#,
            #"\#(negative)(?:call|use|invoke|query|contact|ask|access)\s+\#(recipient)"#,
            #"\#(negative)\#(transfer)\s+[^,]{0,48}?\s+(?:to|with)\s+\#(recipient)"#,
            #"\b(?:only (?:the |a )?(?:result|conclusion|summary)|(?:the |a )?(?:result|conclusion|summary) only)\s+(?:\#(movement))?\#(endpoint)"#,
            #"\b(?:neither|no)\s+[^,]{0,32}?\#(object)\s+(?:is |are )?(?:approved|authorized|permitted|allowed) for (?:\#(remote)|external transmission)"#,
            #"\b(?:nothing|none of (?:it|this|these))\s+\#(movement)\#(endpoint)"#,
            #"\bno (?:external|off-device) (?:transfer|transmission|processing)\b"#,
            #"\b(?:neither|no)\s+[^,]{0,48}?\#(object)\s+\#(movement)\#(endpoint)"#,
            #"(?:^|,)\s*(?:please )?no (?:uploads?|\#(access) access)\s*(?:,|$)"#,
            #"(?:^|[,：:])\s*(?:please )?(?:(?:answer|respond|work|process|review|check|compare|calculate)(?: (?:this|these|it|the following))? )?without (?:any )?\#(access) access\b"#,
            #"\#(no)(?:(?:向|往|给|让|由|到)?\#(cloud)|(?:外发|外传|\#(outbound)|联网)(?:[，,]|$)|\#(action)\s*\#(cloud))"#,
            #"\#(no)(?:把|将|让)?[^，,]{0,48}\#(item)[^，,]{0,18}(?:出本机|传出|外发|外传|\#(outbound)|(?:发|交|传|送)[到给往]?\#(cloud))"#,
            #"\#(leadingItem)[^，,]{0,22}\#(no)(?:发|发送|传|传送|上传|转发|共享|传出|外发|外传)(?:出去|给任何人)?\s*(?:[，,]|$)"#,
            #"(?:取消|撤销|撤回|收回|不再)[^，,]{0,24}\#(cloud)[^，,]{0,20}(?:授权|许可|同意|权限|请求|调用|处理)|\#(cloud)[^，,]{0,16}(?:授权|许可|同意)[^，,]{0,8}(?:取消|收回|撤回|撤销|失效)"#,
            #"\#(negative)(?:(?:ask|request|use|contact|call|invoke|query|access|allow|involve|use of|calling|using)\s+)?(?:any |the |a |an )?\#(remote)"#,
            #"\#(negative)\#(transfer)(?:\s+(?:it|this|these|anything))?\s+(?:to|with)\s+(?:any |the |a |an )?\#(remote)"#,
            #"\#(negative)\#(transfer)\s+[^,]{0,48}?\#(object)(?:\s+(?:externally|off[- ]device|online|outside|anywhere))?\s*(?:,|$)"#,
            #"\#(object)[^,]{0,40}\#(negative)(?:be )?(?:sent|shared|uploaded|transmitted|forwarded)\b"#,
            #"\b(?:withdraw|revoke|cancel|rescind)\b[^,]{0,60}\#(remote)|\#(remote)[^,]{0,40}\b(?:consent|permission|approval|authorization)\b[^,]{0,20}\b(?:withdrawn|revoked|cancelled)\b"#
        ]
    }

    private static let rules = compile(includingCloud: true)
    private static let pairedRules = compile(includingCloud: false)

    private static func compile(includingCloud: Bool) -> [NSRegularExpression]? {
        let boundary = deviceBoundary + localDestination(includingCloud: includingCloud)
        return try? (boundary + remoteDenial(includingCloud: includingCloud)).map { pattern in
            // Only static grammar is compiled.
            try NSRegularExpression(pattern: pattern)
        }
    }
}
