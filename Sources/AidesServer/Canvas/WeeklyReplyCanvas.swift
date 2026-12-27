import AidesCore
import Foundation

extension ServerState {
    /// The same digest-checked table must have supplied the weekly report.
    /// A model-proposed canvas can never opt into this authorization.
    func mixedCanvas(claim: ClaimedReply, plan: ContextPlan, table: VerifiedReplyTable,
                     source: ArtifactSource, key: String) -> ReplyAttachment? {
        guard plan.trace.restricted, plan.input.currentMessage.role == .user,
              let request = context.requests[claim.owner.taskID], hasReportCanvasInput(request),
              let choice = request.selection?.reportCanvas,
              source == .document(documentID: choice.documentID, version: choice.version),
              let week = TrustedReplyProjection(claim: claim, plan: plan, state: self).week,
              week.request.forecast, week.source == source, week.identity.key == key,
              week.table.columns == table.columns, week.table.rows == table.rows,
              let work = week.reading.readingPlan, !Task.isCancelled,
              let data = try? work.document(chinese: week.request.chinese, capturedAt: .now).encoded()
        else { return nil }
        return ReplyAttachment(data: data, format: .canvas, source: source)
    }
}

extension VerifiedWeeklyReading {
    var readingPlan: WeeklyCanvasPlan? {
        guard !minutes.contains(nil), let saturday = minutes[5], let sunday = minutes[6] else { return nil }
        return .suggested(weekdayMinutes: total - saturday - sunday, saturday: saturday, sunday: sunday)
    }
}
