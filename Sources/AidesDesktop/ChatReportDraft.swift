import AidesCore
import SwiftUI

extension EnvironmentValues {
    @Entry var chatReportDraft: ChatReportDraft?
}

/// Per mounted reply, not per attachment view. Scrolling can release a
/// gallery or a running canvas while retaining only an opaque cover pointer
/// and three validated goals. No data or execution state goes to disk.
@MainActor @Observable
final class ChatReportDraft {
    struct Selection: Equatable, Sendable {
        let cover: ArtifactRef?
        let canvas: ArtifactRef?
        let plan: WeeklyCanvasPlan?
    }

    private struct Entry {
        let scope: ChatBlockScope
        let reference: ArtifactRef
        let expiresAt: Date?
        let plan: WeeklyCanvasPlan?

        @MainActor func valid(_ context: ChatBlockContext) -> Bool {
            guard expiresAt.map({ $0 > .now }) ?? true,
                  let block = context.message.presentation?.blocks.first(where: { $0.id == scope.blockID }),
                  block.artifact == reference else { return false }
            // The file card can outlive a same-revision redaction of a
            // sibling. Check the selected block against live workspace data.
            return ChatBlockContext(workspace: context.workspace, chat: context.chat, message: context.message,
                                    block: block, scope: scope, lifetime: context.lifetime).isCurrent
        }
    }

    private var cover: Entry?
    private var estimate: Entry?
    @ObservationIgnored private var expiry: Task<Void, Never>?

    deinit { expiry?.cancel() }

    func selection(for context: ChatBlockContext) -> Selection? {
        guard context.isCurrent, context.message.role == .assistant else { return nil }
        let image = cover?.valid(context) == true ? cover : nil
        let work = estimate?.valid(context) == true ? estimate : nil
        guard image != nil || work != nil else { return nil }
        return Selection(cover: image?.reference, canvas: work?.reference, plan: work?.plan)
    }

    /// A fresh download must not extend the lifetime of a previous
    /// selection. Callers still verify the exact selection before writing.
    func deadline(for context: ChatBlockContext) -> Date? {
        guard let choice = selection(for: context) else { return .distantPast }
        return [context.lifetime.expiresAt, choice.canvas == nil ? nil : estimate?.expiresAt,
                choice.cover == nil ? nil : cover?.expiresAt].compactMap { $0 }.min()
    }

    func selectCover(context: ChatBlockContext, reference: ArtifactRef, expiresAt: Date?) {
        guard context.isCurrent, context.message.role == .assistant,
              let page = ChatGallerySequence.items(from: context.block, in: context.message)
                .first(where: { $0.artifact == reference }) else { return }
        let scope = ChatBlockScope(context.workspace, context.chat, context.message, page)
        cover = Entry(scope: scope, reference: reference,
                      expiresAt: [expiresAt, context.lifetime.expiresAt].compactMap { $0 }.min(), plan: nil)
        schedule()
    }

    func selectPlan(context: ChatBlockContext, plan: WeeklyCanvasPlan) {
        guard context.isCurrent, context.message.role == .assistant, context.block.kind == "canvas",
              let ref = context.block.artifact else { return }
        estimate = Entry(scope: context.scope, reference: ref, expiresAt: context.lifetime.expiresAt, plan: plan)
        schedule()
    }

    func clearCover(context: ChatBlockContext) {
        guard context.isCurrent, cover?.valid(context) == true else { return }
        cover = nil
        schedule()
    }

    func clearPlan(context: ChatBlockContext) {
        guard context.isCurrent, estimate?.valid(context) == true else { return }
        estimate = nil
        schedule()
    }

    func reset() {
        expiry?.cancel()
        expiry = nil
        cover = nil
        estimate = nil
    }

    func schedule() {
        expiry?.cancel()
        expiry = nil
        let now = Date()
        if let deadline = cover?.expiresAt, deadline <= now { cover = nil }
        if let deadline = estimate?.expiresAt, deadline <= now { estimate = nil }
        guard let date = [cover?.expiresAt, estimate?.expiresAt].compactMap({ $0 }).min() else { return }
        expiry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(min(3600, date.timeIntervalSince(now)))) }
            catch { return }
            if !Task.isCancelled { self?.schedule() }
        }
    }
}
