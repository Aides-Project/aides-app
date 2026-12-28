import AidesCore
import Foundation

extension HomeOverviewPage {
    /// Status lookups are complete without generation. Use inference only
    /// for a user-requested interpretation, draft, or free-form conversation.
    func canAskModel(for question: String) -> Bool {
        guard completeForModel else { return false }
        switch focus {
        case .choose, .change, .more: return false
        case .general: return true
        case .review, .detail, .progress:
            guard !rows.isEmpty else { return false }
            let text = question.lowercased()
            let interpret = [
                "why", "how should", "explain", "compare", "difference", "should i", "impact", "recommend",
                "priority", "which first", "comes first", "draft", "write ", "next step", "what now",
                "为什么", "原因", "解释", "比较", "区别", "关联", "影响", "建议", "优先", "先做", "先处理",
                "怎么办", "怎么处理", "下一步", "起草", "写一", "帮我写"
            ]
            return interpret.contains { text.contains($0) }
        }
    }

    /// Keep source order and wording under host control even when the model
    /// omits or reorders an item. The model has no authority to change a pin.
    func answer(chinese zh: Bool, interpretation: String? = nil) -> String {
        var sections = lines(chinese: zh, forModel: false)
        if focus == .progress, !continuation, issue == nil, totalMatches != nil,
           replyCount == nil, !rows.isEmpty, !namedLookup || countOnly || hasMore {
            // A one-row or status-filtered inventory can also be partial.
            // Never consult the existence or number of hidden sources.
            sections.append(zh ? "仅统计主页可核实的任务。可到原对话查证。" :
                "Home only counts verified tasks. Check original chats for details.")
        }
        if needsExternalReceipt && !rows.contains(where: { $0.item == nil && $0.task?.status == .completed }) {
            sections.append(zh ? "任务状态无法证明操作已执行或送达。请到原任务核对回执。" :
                "Task status cannot confirm execution or delivery. Check the original task’s receipt.")
        }
        let facts = sections.joined(separator: "\n")
        guard completeForModel, let extra = interpretation?.trimmingCharacters(in: .whitespacesAndNewlines),
              !extra.isEmpty else { return facts }
        if focus == .general { return extra }
        guard !rows.isEmpty, focus != .change, extra != facts, facts.utf8.count + extra.utf8.count < 16_320
        else { return facts }
        let heading = zh ? "本地分析" : "Local interpretation"
        return facts + "\n\n" + heading + "\n" + extra
    }

    func lines(chinese zh: Bool, forModel: Bool) -> [String] {
        if forModel && !completeForModel { return [] }
        if issue == .changed {
            return [zh ? "上次列表的范围或内容有变化。请重新查询，再选择要看的事项。" :
                "The earlier list changed or can no longer be verified. Run the search again before choosing an item."]
        }
        if receiptOnly {
            return [zh ? "仅凭回复状态无法确认操作是否已执行或送达。请到原任务核对操作回执。" :
                "Reply status does not prove execution or delivery. Check the action receipts in the original tasks."]
        }
        if issue == .uncertainFilter {
            return [zh ? "我无法确认筛选范围。请用引号标出任务名，或只指定状态和设备。" :
                "I can’t verify the filter. Quote a task title or specify just the status and device."]
        }
        if issue == .narrow {
            return [zh ? "我能核对主页可见的任务状态，无法仅凭状态核实每项结果。请限定任务名称或发起设备。" :
                "I can verify task status in Home. To check results, narrow the scope by name or originating device."]
        }
        if issue == .unavailable {
            return [zh ? "当前列表里找不到这一项。请核对序号或指定任务名称。" :
                "That position is outside the verified list. Check the number or name the task."]
        }
        if focus == .general {
            return forModel ? [] : [zh ? "本地模型当前不可用。我仍可以查找任务进度、最近的回复和待你处理的事项。"
                : "The local model is unavailable. I can still check task progress, recent replies and decisions waiting for you."]
        }
        if unresolvedDevice {
            if pendingOrigin?.awaitingRole != nil {
                return [zh ? "你指发起端还是目标设备？只需回复“发起端”或“目标设备”。" :
                    "Did you submit the tasks from that device or assign them to it? Reply “origin” or “target”."]
            }
            if pendingLookup != nil && status == .queued {
                return [zh ? "这些排队任务从哪台设备发起？只需回复完整设备名。" :
                    "Which device did you submit the queued tasks from? Just reply with its full name."]
            }
            if pendingLookup != nil {
                return [zh ? "从哪台设备发起？只需回复完整设备名，我会按刚才的条件重新查找。" :
                    "Which device started the work? Reply with its full name to check the same filters again."]
            }
            if pendingOrigin != nil {
                return [zh ? "要核对原清单中的哪台发起设备？请回复完整设备名。" :
                    "Which device started the tasks in that list? Reply with its full name."]
            }
            if deviceRole == .execution || deviceRole == .target {
                return [zh ? "要查哪台设备上安排执行的任务？请说明完整设备名。" :
                    "Which device was assigned the work? Include its full name in the question."]
            }
            return [zh ? "无法确定发起设备。请在问题中注明发起设备的完整名称。" :
                "I can’t identify the originating device. Include its full name in the question."]
        }
        if focus == .choose {
            return [zh ? "你想核对哪项任务？请用引号标出任务名。"
                : "Which task do you mean? Put its title in quotes."]
        }
        var lines: [String] = []
        if replyCount != nil && totalMatches == 0 {
            return [zh ? "本次可核实的范围内没有任务，无法确认回复或执行情况。" :
                "There are no tasks in the verified scope. I can’t confirm replies or actions."]
        }
        if let replyCount, let total = totalMatches, total > 0 {
            let missing = total - replyCount
            let origin = verifiedOrigin.map { zh ? "\($0) 发起的 " : " from \($0)" } ?? ""
            if missing == 0 {
                if total == 1 {
                    return [zh ? "\(origin)这项任务已核实有回复。外部操作请到原任务核对回执。" :
                        "The verified task\(origin) had a reply. Check the original receipt for any external action."]
                }
                return [zh ? "\(origin)\(total) 项任务都已核实有回复。外部操作请到原任务核对回执。" :
                    "All \(total) verified tasks\(origin) had replies. Check the original receipts for external actions."]
            }
            lines.append(zh ? "\(origin)\(total) 项任务中，以下 \(missing) 项尚未确认有回复，\(replyCount) 项已有回复。" :
                "Of \(total) verified tasks\(origin), \(missing) had no confirmed reply. \(replyCount) had replies.")
        }
        if rows.isEmpty {
            if continuation && totalMatches == 0 {
                return [zh ? "上次查询没有能核实的匹配项。请核对任务名称或重新说明筛选条件。" :
                    "The previous search had no verified matches. Check the task name or try a different filter."]
            }
            if continuation { return lines + [zh ? "没有更多可核实的匹配项。" : "There are no more verified matches."] }
            if namedLookup && totalMatches == 0 {
                return [zh ? "主页这次查不到符合条件的同名任务。可修改条件，或到原对话核对。" :
                    "I couldn’t verify a task with that title and these filters. Try different filters or check the original chat."]
            }
            if attentionQuery == .interrupted && totalMatches == 0 {
                return [zh ? "在当前可查的任务中，主页能核实的中断有 0 项。" :
                    "Home can verify 0 interrupted tasks among the tasks it can check."]
            }
            if countOnly && totalMatches == 0 {
                return [zh ? "提问时可核实的匹配项共 0 项。" : "I can verify 0 matches in the current scope."]
            }
            switch relation {
            case .crossArea:
                return [zh ? "在当前可查看的事项中，我还无法核实跨领域依赖。仅凭相同名称不能确认关联。"
                    : "I can’t verify a cross-Area dependency in the items I can currently see. Matching names alone aren’t enough."]
            case .any:
                return [zh ? "当前可查看的事项中没有足够的依据核实任务关联。"
                    : "I can’t verify a dependency from the items currently available to me."]
            case .advancedEvent:
                return [zh ? "我没有可核实的关联日程变更，无法计算提前了多久。"
                    : "I can’t verify both times for a linked event, so I can’t calculate how much earlier it starts."]
            case nil: break
            }
            if focus == .review {
                return [zh ? "主页可核实的待办中有 0 项匹配。" : "Home can verify 0 matching items waiting for your input."]
            }
            if let status {
                let what: String
                switch status {
                case .running: what = zh ? "运行中的任务" : "running tasks"
                case .queued: what = zh ? "排队中的任务" : "queued tasks"
                case .scheduled: what = zh ? "已安排的任务" : "scheduled tasks"
                case .completed: what = zh ? "已生成的回复" : "finished replies"
                case .failed: what = zh ? "失败的任务" : "failed tasks"
                case .cancelled: what = zh ? "已取消的任务" : "canceled tasks"
                case .waiting, .waitingApproval: what = zh ? "待确认的事项" : "pending decisions"
                }
                let period = recent ? (zh ? "过去 24 小时内，" : " in the last 24 hours") : ""
                return [zh ? "\(period)我能查看的范围内没有匹配的\(what)。"
                    : "I found no matching \(what)\(period) in the tasks I can check."]
            }
            return [zh ? "在当前可查看的任务中找不到匹配进度。可以提供任务名或发起设备名称。"
                : "I found no matching status in the tasks I can check. Try a task title or the name of the originating device."]
        }

        if !forModel, replyCount == nil, let verifiedOrigin, countOnly || continuation || hasMore {
            lines.append(zh ? "只查由 \(verifiedOrigin) 发起的任务。" :
                "This covers only tasks started from \(verifiedOrigin).")
        }
        if !forModel, replyCount == nil, relation != .advancedEvent, let total = totalMatches, countOnly || hasMore || continuation || issue != nil {
            if hasMore || continuation {
                lines.append(zh ? "提问时可核实的匹配项共 \(total) 项，本页显示 \(rows.count) 项。" :
                    "There are \(total) verified matches as of your question. This page shows \(rows.count).")
            } else {
                lines.append(zh ? "提问时可核实的匹配项共 \(total) 项。" :
                    (total == 1 ? "There is 1 verified match as of your question." : "There are \(total) verified matches as of your question."))
            }
        }
        if let origins, !origins.isEmpty {
            lines.append(zh ? "按发起设备统计" : "Tasks by originating device")
            for name in origins.keys.sorted() {
                let count = origins[name, default: 0]
                lines.append(zh ? "\(name) 发起 \(count) 项" : "\(name) · \(count)")
            }
        }
        if retryAdvice {
            lines.append(zh ? "没有重新执行。仅凭当前状态无法判断重试是否安全，请先在原任务核对上一次的回执。" :
                "No retry was started. Status alone cannot establish whether a retry is safe. Check the last receipt in the original task.")
        } else if focus == .change {
            lines.append(zh ? "我没有执行或批准任何操作。请在原任务中核对。" :
                "I haven’t changed or approved anything. Review the original task first.")
        } else if relation == .crossArea {
            lines.append(zh ? "当前能核实的跨领域依赖" : "Verified cross-Area dependencies")
        } else if relation == .any {
            lines.append(zh ? "当前能核实的关联" : "Verified dependencies")
        } else if relation == .advancedEvent {
            lines.append(zh ? "关联日程的时间变化" : "Time changes for linked events")
        } else if deviceRole == .execution {
            lines.append(zh ? "按任务记录的执行设备筛选。实际结果请查看原任务回执。" :
                "Filtered by the assigned execution device. Check the original receipt for the actual result.")
        } else if !continuation && !countOnly && (focus == .review || wantsPriority) {
            lines.append(priority(chinese: zh))
        } else if recent {
            lines.append(zh ? "过去 24 小时内的任务更新" : "Task updates in the last 24 hours")
        }
        // A model evidence block maps to exactly one displayed row. Exclude
        // pagination controls and keep the ranking reason with the top item.
        let context = forModel ? lines.popLast() : nil
        for (index, row) in rows.enumerated() {
            var prefix = rows.count == 1 ? "" : "\(index + 1). "
            if forModel, priorPositions.indices.contains(index) {
                prefix += zh ? "上一份列表第 \(priorPositions[index] + 1) 项 · " : "Earlier item \(priorPositions[index] + 1) · "
            }
            let repeated = !forModel && replyCount != nil && verifiedOrigin == row.task?.origin
            var text = row.task?.label(chinese: zh, includeOrigin: !repeated) ?? ""
            if !forModel, let match = row.connectionMatch, let name = match.name, match.count > 0 {
                if match.count == 1 { text = zh ? "匹配到“\(name)”" : "Matched “\(name)”" }
                else {
                    text = zh ? "名称匹配 \(match.count) 项，包括“\(name)”" :
                        "\(match.count) automation names match, including “\(name)”"
                }
            }
            let details = row.item.map { explanation($0, zone: row.eventZone, chinese: zh, forModel: forModel) }
                ?? row.task?.statusText(chinese: zh) ?? ""
            if !text.isEmpty { text += " · " }
            let heading = index == 0 ? context.map { $0 + "\n" } ?? "" : ""
            lines.append(heading + prefix + text + details)
        }
        if replyCount != nil && !forModel {
            lines.append(zh ? "外部操作请到原任务核对回执。" : "Check the original receipts for external actions.")
        }
        if issue == .ambiguous {
            let names = rows.compactMap { $0.task?.origin }
            if namedLookup, !hasMore, rows.count == 2, names.count == 2,
               names[0].lowercased() != names[1].lowercased() {
                lines.append(zh ? "你指哪台设备发起的任务，\(names[0]) 还是 \(names[1])？" :
                    "Which device started the task, \(names[0]) or \(names[1])?")
            } else {
                lines.append(zh ? "名称对应多项，无法唯一确定。请指定设备或选定一项。" :
                    "More than one item matches the name. Specify a device or choose one item.")
            }
        }
        if hasMore || continuation {
            lines.append(zh ? "本页不能代表全部结果。要比较或起草，请按名称或设备缩小范围。" :
                "This page covers only part of the list. Narrow by name or device before comparing or drafting.")
            if hasMore { lines.append(zh ? "可以问“还有哪些？”" : "For more matches, ask “What else?”") }
        }
        return lines
    }

    private func priority(chinese zh: Bool) -> String {
        if firstDeadline {
            return zh ? "首项的可核实截止时间最早，请先打开原审批确认。" :
                "The first item has the earliest verified deadline. Open its approval to check it."
        }
        if wantsPriority || hasMore {
            return zh ? "目前没有充分依据判断哪一项最紧急。" :
                "I can’t verify that one item is more urgent than the others."
        }
        guard let top = rows.first?.item else { return "" }
        if top.followUntil != nil {
            return zh ? "先看你正在关注的这项。" : "Start with the item you’re following."
        }
        if top.blockedCount > 0 {
            return zh ? "建议先看阻塞后续任务的这一项。" : "Start with the item holding up other tasks."
        }
        if top.count > 1 {
            return zh ? "建议先检查影响多项自动化的连接。" : "Start with the connection affecting multiple automations."
        }
        if rows.count > 1 {
            return zh ? "这几项都需要查看，暂时没有充分依据判断哪项更急。" :
                "These items need review. I can’t verify that one is more urgent than the others."
        }
        return zh ? "当前有一项需要查看。" : "One item needs review."
    }

    private func explanation(_ item: HomeAgentItem, zone: TimeZone?, chinese zh: Bool, forModel: Bool) -> String {
        // Connector and rule labels can be supplied by outside services.
        let names = forModel ? [] : item.sourceNames.prefix(3).compactMap { HomeOverviewTask.label($0) }
        let label = names.isEmpty ? "" : " (\(names.joined(separator: zh ? "、" : ", ")))"
        let englishQueue = item.blockedCount == 1 ? " One task is queued behind it." :
            " Another \(item.blockedCount) tasks are queued behind it."
        let queue: String
        if item.queuedMessageID != nil, item.blockedCount == 1 {
            queue = zh ? "你后来发的消息还在排队，原任务没有改变。可在原对话中核对两条消息。" :
                " Your later message is still queued. It has not changed the original task. Check both messages in the chat."
        } else {
            queue = item.blockedCount == 0 ? "" : (zh ? "另有 \(item.blockedCount) 项任务在后面排队。" : englishQueue)
        }
        switch item.kind {
        case .meeting:
            guard let date = item.eventDate, let original = item.previousEventDate, original > date else { break }
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = zone ?? TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = "yyyy-MM-dd HH:mm XXX"
            let before = formatter.string(from: original)
            let after = formatter.string(from: date)
            let delta = Self.interval(original.timeIntervalSince(date), chinese: zh)
            return (zh ? "关联日程从 \(before) 改到 \(after)，提前了 \(delta)。请打开原审批核对待决定的内容。"
                : "The linked event moved from \(before) to \(after), \(delta) earlier. Open the original approval to review the pending decision.") + queue
        case .approval:
            return (zh ? "有一项操作等你确认。请打开原审批核对内容，确认前不会执行。"
                : "An operation needs your decision. Open its approval to check what would change.") + queue
        case .connection:
            return zh ? "\(item.count) 项自动化\(label)共用的连接需要重新授权。先检查连接，再核对各项是否恢复。"
                : "\(item.count) automations\(label) need the same connection authorized again. Check the connection, then verify each automation."
        case .automation:
            return zh ? "自动化\(label)需要你介入，请查看原活动的执行记录。"
                : "An automation\(label) needs attention. Open its activity to check the execution record."
        case .dependency:
            return zh ? "负责该自动化\(label)的区域已确认暂停，执行回执与当前状态一致。可以回到原任务安排后续。"
                : "The responsible Area paused the automation\(label). Its approved receipt matches the current state. Return to the original task to plan what comes next."
        case .waiting:
            if item.interrupted == true {
                return (zh ? "服务停止时回复中断了。请先核对原任务，再决定是否继续。"
                    : "The server stopped during the reply. Check the original task before deciding whether to continue.") + queue
            }
        }
        return (zh ? "任务正在等待处理。请打开原任务核对下一步。"
            : "A task is waiting for input. Open the original task to check its next step.") + queue
    }

    private static func interval(_ seconds: TimeInterval, chinese zh: Bool) -> String {
        let minutes = Int((seconds / 60).rounded())
        let units = [(minutes / 60, zh ? "小时" : "hour"), (minutes % 60, zh ? "分钟" : "minute")]
        return units.compactMap { count, name -> String? in
            guard count > 0 else { return nil }
            return "\(count) \(name)" + (zh || count == 1 ? "" : "s")
        }.joined(separator: " ")
    }
}

private extension HomeOverviewTask {
    func label(chinese zh: Bool, includeOrigin: Bool = true) -> String {
        var parts = [title, project, area].compactMap { $0 }
        if includeOrigin, let origin { parts.append(zh ? "由 \(origin) 发起" : "from \(origin)") }
        if let target, target != origin { parts.append(zh ? "目标设备 \(target)" : "target device \(target)") }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: zh ? "zh_CN" : "en_US")
        formatter.timeZone = .current
        formatter.setLocalizedDateFormatFromTemplate("MMMdHHmmss")
        parts.append(formatter.string(from: updated))
        return parts.joined(separator: " · ")
    }

    func statusText(chinese zh: Bool) -> String {
        switch status {
        case .running: return zh ? "正在运行。" : "Running."
        case .queued: return zh ? "仍在排队，尚未开始。" : "Queued. Work hasn’t started."
        case .scheduled: return zh ? "已安排，尚未开始。" : "Scheduled. Work hasn’t started."
        case .waiting, .waitingApproval: return zh ? "等待你核对原任务。" : "Waiting for your review."
        case .failed: return zh ? "任务失败，请打开原任务核对原因。" : "Failed. Check the original task for details."
        case .cancelled: return zh ? "任务已取消。" : "Canceled."
        case .completed:
            return zh ? "已生成回复。外部操作是否完成，请核对原任务回执。"
                : "A reply is ready. Check the original receipt to verify any external action."
        }
    }
}
