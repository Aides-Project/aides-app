import AidesCore
import Foundation

extension HomeOverviewPage {
    func lines(chinese zh: Bool, forModel: Bool) -> [String] {
        // An explicit list is host-rendered. Only a selected item can
        // supply evidence to a local model. Never send management labels.
        if forModel && focus != .detail { return [] }
        var lines = [String]()
        if let total = totalMatches {
            lines.append(zh ? "已核实 \(total) 项匹配任务，显示 \(rows.count) 项。" :
                "Verified matches: \(total). Showing \(rows.count).")
        }
        for row in rows {
            let label = row.task?.label(chinese: zh) ?? ""
            let details = row.item.map { explanation($0, zone: row.eventZone, chinese: zh, forModel: forModel) }
                ?? row.task?.statusText(chinese: zh) ?? ""
            lines.append(label.isEmpty ? details : label + " · " + details)
        }
        return lines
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
    func label(chinese zh: Bool) -> String {
        var parts = [title, project, area].compactMap { $0 }
        if let origin { parts.append(zh ? "由 \(origin) 发起" : "from \(origin)") }
        if let target { parts.append(zh ? "目标设备 \(target)" : "target device \(target)") }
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
