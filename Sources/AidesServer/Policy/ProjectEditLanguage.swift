import AidesCore
import Foundation

/// Parse only the authenticated input, never a generated prompt, reference,
/// draft, previous turn or tool result. This intentionally accepts a subset of
/// natural language: if an action cannot be bound to its object, do not guess.
extension ProjectEditDirective {
    // A separately authorized check may be followed by a correction of
    // the very same files. Match only a complete, final imperative. This
    // cannot contribute a path or grant authority to execute a check.
    private static let repairClause = #"(?:^|[。;；!！，]|\.\s+)\s*(?:please\s+|请)?(?:run (?:the )?(?:authorized )?(?:project )?(?:check\.sh|checks?|tests?)\s+and\s+(?:fix|correct|repair)\s+(?:(?:any|the)\s+)?(?:(?:test|check)\s+)?failures?|运行(?:已授权的)?\s*(?:项目检查|check\.sh|测试)\s*并(?:纠正|修复)(?:检查|测试)?失败(?:项|问题)?)\s*[。.!！]?\s*$"#

    static func requestsRepair(_ raw: String) -> Bool {
        raw.hasEditPattern(repairClause)
    }

    static func parse(_ raw: String) -> Self? {
        guard raw.utf8.count <= 16_384, !ProjectEditDrafts.requested(in: raw),
              !raw.unicodeScalars.contains(where: { $0.properties.isBidiControl || $0.properties.isDefaultIgnorableCodePoint }),
              !raw.hasEditPattern(#"(?m)^\s*(?:>|#|[-*+]\s)|```|~~~|[?？>]|\b\w+[’']t\b"#) else { return nil }
        // Quoted examples cannot add a second imperative. Backticks enclosing
        // exactly a pathname are supported, not arbitrary fragments of code.
        let text = raw.editReplacing(#"“[^”]*”|「[^」]*」|『[^』]*』|‘[^’]*’|"[^"]*"|'[^']*'|《[^》]*》"#, " … ")
            .editReplacing(#"`([\p{L}\d_./-]+)`"#, "$1")
        // Never treat another sentence in a quotation, a future scenario
        // or instructions to explain a patch as an independent command.
        let vetoes = [
            #"[`“”「」『』‘’"《》'：:]|[\r\n]"#,
            #"如果|假如|假设|是否|能否|能不能|会怎样|怎么办|怎么改|如何|吗|么[。！]"#,
            #"别|暂缓|停止|取消|禁止|不要|不准|不用|无需|不能|不可|先不|不改|不写|不动|不保存|撤销|重做"#,
            #"只看|只要看|只想|只需看|仅看|仅供|预览|草稿|建议文件|回顾|回看|先拟|先给|先看|讨论|举例|示范"#,
            #"例如|转述|引用|原话|转交|其他领域|另一个领域|作为示例|只是|展示方案|模拟|演示|暂时不|先等|先告诉"#,
            #"仅预演|文中说|仅限|暂不|以下文字|以下内容|下面这段|先展示|示例命令|先列出|先说说|禁止落盘"#,
            #"\b(if|unless|whether|suppose|imagine|hypothetical|could|would|should|can|might|never|not|without)\b"#,
            #"\b(avoid|stop|cancel|undo|redo|prevent|preview|discussion|draft|suggest|propose|discuss|explain|quote)\b"#,
            #"\b(quoted|forwarded|hypothetically|instead|elsewhere|simulate|simulation|pretend|hypothesis|unchanged|wait)\b"#,
            #"\b(for example|how to|what happens|another area|as an example|dry run|before (making|editing|changing|writing|saving|applying))\b"#,
            #"\b(only (show|describe|read)|show me first|plan first|the following text|is an example|translate this|summarize this)\b"#,
            #"\b(no (writes?|edits?|changes?|saving|modifications?)|no files? (written|changed)|for discussion)\b"#,
            // Reject a qualifier even inside an otherwise valid replacement
            // instruction, including Unicode dashes and unseparated Chinese.
            #"\b(?:dry[\s\p{Pd}]*run|intact|untouched|unsaved|illustration|later)\b"#,
            #"\b(?:only|just|merely|solely)\s+(?!edit\b|modify\b|change\b|update\b|create\b|fix\b|delete\b|move\b|rename\b)"#,
            #"\b(?:diff|patch|proposal|plan|example|reference|discussion|review|display|reading)\s+(?:only|first|before)\b"#,
            #"\b(?:but|except|subject to|for (?:reference|illustration|consideration)|on condition|pending (?:approval|review))\b(?!\s+(?:keep\s+)?[\p{L}\d_./-]+\s+(?:is\s+)?read[\s\p{Pd}]*only)"#,
            #"\b(?:generate|give|provide|produce|prepare|output|return)\b[^.!?;]{0,64}\b(?:diff|patch|plan|proposal|example edits?)\b"#,
            #"勿|莫要|咨询|举个例|下例|暂且|先出|先提供|保留原文|原样|保持不变|只读模式|假定|预演|不落盘|不执行|不应用|不提交|不实际"#,
            #"(?:只|仅|先)(?:要|能|需|用|是|可)?(?:给|出|显示|展示|提供|生成|返回|写出|说|讲|描述|呈现|输出|列|读一下|分析|讨论|拟|考虑|做个示例)"#
        ]
        guard !vetoes.contains(where: text.hasEditPattern) else { return nil }
        if let directory = Self.requestedDirectory(text) { return directory }

        var scope = Self()
        scope.requiresReview = text.hasEditPattern(#"询问|先问|问我|确认|复核|批准|审核|审批|批量|重构|全部|所有|\b(?:ask|confirm|confirmation|approval|approve|review|all|every|bulk|refactor)\b"#)
        let separated = text.editReplacing(Self.repairClause, "").editReplacing(#"\.(?=\s|$)|[。;；!！，]|,\s*(?=[把将])|,\s*(?=(?:please |then |only |directly )?(?:edit|modify|update|change|create|delete|move|rename|add|remove|fix|write|replace)\b)|\s+(?:and then|and|then)\s+(?=(?:please |only |directly )?(?:edit|modify|update|change|create|delete|move|rename|add|remove|fix|write|replace)\b)|(?:并且|并|然后|再)(?=(?:请|直接)?(?:修改|编辑|创建|新建|删除|移动|更新|调整|修复))"#, "。")
        var reserved: [String] = []
        var imperatives = 0
        var hasReplacement = false
        let clauses = separated.split(separator: "。")
        guard clauses.count <= 128 else { return nil }
        for rawClause in clauses {
            var clause = String(rawClause).editTrim
            // Keep the exception narrow. A bare directory, role or pronoun
            // cannot establish that a read-only restriction is disjoint.
            if let m = clause.editCaptures(#"^(.*?)(?:,\s*|\s+but\s+|^)(?:keep\s+)?([\p{L}\d_./-]+)\s*(?:is\s+|must stay\s+)?(?:read[\s\p{Pd}]*only|只读)$"#) {
                guard let path = Self.path(m[1]) else { return nil }
                reserved.append(path)
                clause = m[0].editTrim
                if clause.isEmpty { continue }
            }
            guard !clause.hasEditPattern(#"只读|read[\s\p{Pd}]*only"#) else { return nil }
            if Self.companion(clause) { continue }
            // A replacement clause contributes content, never another
            // filename. Quoted values are already single placeholders.
            if imperatives > 0, clause.hasEditPattern(#"^(?:replace\s+|[把将])"#) {
                let literal = #"(?:[\p{L}\d_-]{1,128}|…)"#
                guard !hasReplacement, scope.changes.count == 1, scope.changes.first?.kind == .modify,
                      scope.discovery.isEmpty, !scope.followsProposal,
                      clause.hasEditPattern(#"^(?:replace\s+\#(literal)\s+with\s+\#(literal)|[把将]\s*\#(literal)\s*(?:改为|改成|替换为|替换成)\s*\#(literal))$"#)
                else { return nil }
                hasReplacement = true
                continue
            }
            guard !hasReplacement, scope.accept(clause), scope.changes.count + scope.discovery.count <= 64 else { return nil }
            imperatives += 1
        }
        guard imperatives > 0,
              imperatives == 1 || !text.hasEditPattern(#"\bonly\b|只(?!读)|仅"#),
              !scope.followsProposal || (scope.changes.count == 1 && scope.discovery.isEmpty),
              reserved.allSatisfy({ !scope.conflictsWithReadOnly($0) }) else { return nil }
        // Admission reports blocked targets as a scope failure. Independently
        // carry the strictest known review requirement into the whole turn.
        if scope.paths.contains(where: { ProjectEditRiskPolicy.target($0) == .review }) {
            scope.requiresReview = true
        }
        return scope
    }

    /// Only independent requests for sources, analysis, results, checks or
    /// human approval can accompany an edit. Unparsed clauses might qualify
    /// the whole turn and must never be silently discarded.
    private static func companion(_ clause: String) -> Bool {
        let body = clause.editReplacing(#"^(?:please\s+|请)"#, "")
        if body.hasEditPattern(#"^(?:ask|confirm|review)(?: me)?(?: first| before proceeding| before making changes)?$|^先?(?:问我|询问我|确认|复核|审批)$"#) {
            return true
        }
        guard !body.hasEditPattern(#"\b(?:edit|modify|update|write|create|delete|rename|save|apply|instructions?|commands?|restriction|before|patch|diff|example (?:text|request))\b|(?:改动|指令|命令|条件|限制|除外|但是|不过|之前|才可|补丁|修改建议|修改思路|修改方案|修改示例|示例请求)"#) else { return false }
        return body.hasEditPattern(#"^use\s+[\p{L}\d_./-]+\s+as\s+(?:a |the )?(?:source|reference|input)$"#)
            || body.hasEditPattern(#"^(?:prepare|generate)\s+.+\b(?:report|summary|chart|table)\b"#)
            || body.hasEditPattern(#"^(?:delegate checks?|cite|include|count|calculate|let me choose|run (?:the )?(?:authorized )?(?:check\.sh|checks?|tests?))\b"#)
            || body.hasEditPattern(#"^(?:根据|基于|用).+(?:周报|报告|报表|汇总|图表|摘要)"#)
            || body.hasEditPattern(#"^(?:分工核对|标出处|附上|给出|给我|让我从|试算|计算|运行(?:已授权的)?\s*(?:项目检查|check\.sh|测试))"#)
            || body.hasEditPattern(#"(?:也)?计入(?:平均值|汇总|总计)$"#)
    }

    private func conflictsWithReadOnly(_ other: String) -> Bool {
        // Roles can discover more than one target. There is no negative
        // selection in a discovery directive, so require explicit paths.
        guard discovery.isEmpty, let reserved = try? ProjectRelativePath(other) else { return true }
        let key = "/" + reserved.key + "/"
        return paths.contains { name in
            guard let target = try? ProjectRelativePath(name) else { return true }
            let path = "/" + target.key + "/"
            // In an unspaced restriction (e.g. 文件A.md只读, A.md为只读),
            // prose can look like part of the filename. Require an
            // unambiguously different leaf before granting the exception.
            let named = reserved.components.count == 1 ? target.leaf : target.value
            return path.contains(key) || key.contains(path)
                || reserved.value.range(of: named, options: .caseInsensitive) != nil
        }
    }

    /// A follow-up must repeat the name, operation and version. The prior
    /// request can only veto a mismatched name, never contribute a new one.
    func matchesProposal(_ source: String) -> Bool {
        guard followsProposal, let change = changes.first, let name = Self.proposalPath(source) else { return false }
        return name.utf8.elementsEqual(change.name.utf8)
    }

    static func proposalPath(_ source: String) -> String? {
        guard source.utf8.count <= 16_384,
              let m = source.editCaptures(#"^(?:please )?(?:preview (?:an? )?(?:edit|change|update|patch)(?:s)? (?:for|to) |(?:请)?(?:先)?(?:预览|拟定|拟个)(?:对)?)\s*([\p{L}\d_./-]+?)(?:\s*的修改|\s*的改动|\s*的补丁|\s+to .+)?[。.]?$"#)
        else { return nil }
        return path(m[0])
    }

    private mutating func accept(_ phrase: String) -> Bool {
        let body = phrase.editReplacing(#"^(?:please\s+|now\s+|directly\s+|only\s+|go ahead and\s+|请|麻烦|帮我|现在|继续|直接|只|仅|在当前项目中){1,5}"#, "").editTrim
        if let m = body.editCaptures(#"^(?:apply (?:these|those|the proposed) changes to the current version of |将(?:之前|刚才)的(?:修改|改动|方案)应用到当前版本的)\s*(.+)$"#) {
            guard let path = Self.path(m[0]) else { return false }
            followsProposal = true
            changes.append(.init(kind: .modify, name: path))
            return true
        }
        if let m = body.editCaptures(#"^(?:在|把|将)\s*([\p{L}\d_./-]+?)\s*(?:中|里|内|中的|里的)\s*(?:把|将)?[^/]*?(?:改成|改为|替换成|替换为)\s*.+$"#),
           let name = Self.path(m[0]) {
            return add(name, kind: .modify)
        }
        if let m = body.editCaptures(#"^(?:fix|update|edit|change|replace|correct)\s+[^./]+?\s+in\s+([\p{L}\d_./-]+)(?:\s+(?:to|with)\s+.+)?$"#),
           let name = Self.path(m[0]) {
            return add(name, kind: .modify)
        }
        if let m = body.editCaptures(#"^(?:把|将|给|为|在)\s*(.+?)(?:中的?|里的?|内的?|的)?\s*(?:周报标题|标题)?\s*(?:改成|改为|换成|增加|补上|添加|补充|修复|更新|修改|替换为)\s*(.+)$"#) {
            if m[0].editTrim == "模板", body.contains("周报标题") {
                return add("周报模板", kind: .modify)
            }
            return add(m[0], kind: .modify)
        }
        if let m = body.editCaptures(#"^(?:move\s+|rename\s+|移动|重命名|把|将)\s*(.+?)\s*(?:\s+to\s+|移到|移动到|重命名为|到|至)\s*(.+)$"#) {
            guard let source = Self.path(m[0]), let dest = Self.path(m[1]), source != dest else { return false }
            requiresReview = true
            changes.append(.init(kind: .move, name: source, destination: dest))
            return true
        }
        let kind: ProjectEditKind
        let object: String
        if let m = body.editCaptures(#"^(?:edit|modify|update|change|fix|revise|patch)\s+(.+)$|^(?:修改|编辑|更新|调整|改写|修复|改)(?:一下)?\s*(.+)$"#) {
            kind = .modify
            object = m.joined()
        } else if let m = body.editCaptures(#"^(?:create\s+|add\s+(?:a |the )?(?:new )?file\s+|新建|创建|新增文件)\s*(.+)$"#) {
            kind = .create
            object = m[0]
        } else if let m = body.editCaptures(#"^(?:delete\s+|remove\s+|删除|移除)\s*(.+)$"#) {
            kind = .delete
            object = m[0]
            requiresReview = true
        } else if let m = body.editCaptures(#"^(?:add|replace|change|fix|correct|set|insert|write)\s+.+?\s+(?:in|to|into)\s+([^\s]+)$"#) {
            kind = .modify
            object = m[0]
        } else {
            return false
        }

        var targets = object.editReplacing(#"^(?:(?:the|a|new|file|files|current version of|in this project)\s+|当前项目里?的?\s*|这个项目里?的?\s*|当前版本的\s*|文件\s*){1,4}"#, "")
        var directory = ""
        if let m = targets.editCaptures(#"^([\p{L}\d_./-]+)\s*(?:目录|文件夹)(?:下|中|里)?的?\s*(.+)$"#) {
            directory = m[0]
            targets = m[1]
        } else if let m = targets.editCaptures(#"^(.+?)\s+(?:under|inside)\s+([\p{L}\d_./-]+)(?:\s+in this project)?$"#) {
            targets = m[0]
            directory = m[1]
        }
        guard directory.isEmpty || Self.validRelative(directory) else { return false }
        targets = targets.editReplacing(#"(?:\s+(?:to|with|by|so that|using|based on|in this project|now|for|and (?:run|include|show))\b|中的|里的|的(?:标题|内容|文字|错误)|并(?:添加|补上|补充|修复|运行)|改为|改成|写入|内容为|，).*$"#, "")
        targets = targets.editReplacing(#"\s+(?:and|as well as)\s+|,\s*(?:and\s+)?|、|以及|和|与"#, "、")
        return targets.split(separator: "、", omittingEmptySubsequences: false).allSatisfy {
            add(String($0).editReplacing(#"^the\s+"#, ""), kind: kind, directory: directory)
        }
    }

    private mutating func add(_ raw: String, kind: ProjectEditKind, directory: String = "") -> Bool {
        let name = raw.editTrim
        if let path = Self.path(name) {
            let target = directory.isEmpty ? path : directory + "/" + path
            changes.append(.init(kind: kind, name: target))
            return true
        }
        guard kind == .modify else { return false }
        let role: Role
        switch name.lowercased() {
        case "模板", "template", "templates": role = .template
        case "周报模板", "report template": role = .reportTemplate
        case "测试", "单元测试", "test", "tests", "unit tests": role = .tests
        case "说明", "说明文档", "readme", "instructions", "documentation": role = .readme
        case "图表", "chart", "charts": role = .chart
        case "导出", "export", "exports": role = .export
        case "周报脚本", "weekly script", "weekly report script": role = .weekly
        default: return false
        }
        discovery.append(.init(role: role, directory: directory))
        return true
    }

    private static func validRelative(_ value: String) -> Bool {
        let parts = value.split(separator: "/", omittingEmptySubsequences: false)
        return !parts.isEmpty && parts.count <= 32 && parts.allSatisfy {
            !$0.isEmpty && !$0.hasPrefix(".") && $0.utf8.count <= 180 &&
                $0.range(of: #"^[\p{L}\d_.-]+$"#, options: .regularExpression) != nil
        }
    }

    private static func path(_ raw: String) -> String? {
        let value = raw.editTrim
        guard validRelative(value), let leaf = value.split(separator: "/").last,
              leaf.contains(".") && !leaf.hasSuffix(".") || leaf.count == 1 && leaf.first?.isASCII == true else { return nil }
        return value
    }
}

private extension String {
    var editTrim: String { trimmingCharacters(in: .whitespacesAndNewlines) }
    func hasEditPattern(_ pattern: String) -> Bool {
        range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }
    func editReplacing(_ pattern: String, _ replacement: String) -> String {
        replacingOccurrences(of: pattern, with: replacement, options: [.regularExpression, .caseInsensitive])
    }
    func editCaptures(_ pattern: String) -> [String]? {
        guard let expression = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
              let match = expression.firstMatch(in: self, range: NSRange(startIndex..., in: self)) else { return nil }
        return (1..<match.numberOfRanges).map {
            Range(match.range(at: $0), in: self).map { String(self[$0]) } ?? ""
        }
    }
}
