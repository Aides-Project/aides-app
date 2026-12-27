import AidesCore
import Foundation

/// Present only capabilities of this ticket's exact folder generation. A
/// replacement with the same label is a different grant, even on the same Mac.
struct DeviceFilePlanPresentation {
    let ticket: FileTicket
    let grant: FolderGrant?
    let expired: Bool
    let complete: Bool
    let uncertain: Bool

    init(_ ticket: FileTicket, profile: DeviceProfile?, readFailed: Bool, now: Date = .now) {
        let basis = ticket.basis
        self.ticket = ticket
        expired = basis.expires <= now
        complete = !basis.steps.isEmpty && basis.steps.count == ticket.outcomes.count
        uncertain = readFailed || !complete
        if !readFailed, let profile, profile.enabled, profile.id == basis.target, profile.version == 1,
           let candidate = profile.grant, candidate.id == basis.resource, candidate.device == basis.target,
           candidate.version == basis.generation, candidate.workspace == basis.workspace {
            grant = candidate
        } else {
            grant = nil
        }
    }

    var canApprove: Bool {
        !expired && !uncertain && grant != nil && ticket.status == .pending && ticket.outcomes.contains(.ready)
    }

    var canCancel: Bool {
        [.pending, .approved, .dispatched].contains(ticket.status)
    }

    func canView(on device: UUID?) -> Bool {
        !expired && !uncertain && grant != nil && ticket.status == .verified &&
            ticket.basis.action == .read && ticket.basis.caller == device && ticket.outcomes == [.done]
    }

    // The host marks the whole batch failed if any step failed, even
    // when other steps already changed files on the target Mac.
    var partialFailure: Bool {
        !uncertain && ticket.status == .failed && ticket.outcomes.contains(.done) &&
            ticket.outcomes.contains(.failed) &&
            ticket.outcomes.allSatisfy { $0 == .done || $0 == .failed || $0 == .skipped }
    }

    var label: String {
        if uncertain { return L10n.text("Unknown") }
        if ticket.status == .unknown { return L10n.text("Result unknown") }
        if expired && canCancel { return ccText("Expired", "已过期") }
        if ticket.status == .denied {
            // The gateway also uses denied for cancellation and expired plans.
            return ccText("Stopped", "已停止")
        }
        if partialFailure { return ccText("Partially completed", "部分完成") }
        if ticket.status == .verified && ticket.outcomes.contains(.skipped) {
            return ticket.outcomes.contains(.done) ? ccText("Partially completed", "部分完成") : L10n.text("Skipped")
        }
        return Self.status(ticket.status.rawValue)
    }

    static func status(_ raw: String) -> String {
        let labels = ["pending":"Needs approval","approved":"Approved","dispatched":"In progress",
                      "unknown":"Check result","verified":"Completed","failed":"Failed","ready":"Ready",
                      "skipped":"Skipped","done":"Done","unattempted":"Not attempted"]
        return L10n.lookup(labels[raw] ?? "Unknown")
    }

    static func path(_ step: FileStep) -> String {
        let path = (step.folder.map { $0 + "/" } ?? "") + step.name
        guard let source = step.source, source.name != path else { return path }
        return source.name + " → " + path
    }

    static func blocksNewPlan(_ ticket: FileTicket, run: UUID?) -> Bool {
        ticket.basis.run == run && [.pending, .approved, .dispatched, .unknown].contains(ticket.status)
    }

    static func validDestination(_ name: String, for action: FileAction) -> Bool {
        if action == .read || action == .list { return true }
        return FileAction.leaf(name) && (action != .save || name.lowercased().hasSuffix(".md"))
    }
}
