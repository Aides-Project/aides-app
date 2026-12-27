import AidesCore
import Foundation

extension ProjectAction {
    var label: LocalizedText {
        switch self {
        case .inspect: "Inspect check.sh"
        case .validate: "Run check.sh"
        case .createReport: "Create report without overwriting"
        case .verifyReport: "Verify report"
        }
    }
}

extension OperationEnvironment {
    var label: LocalizedText {
        switch self {
        case .native: "Direct file access in the selected folder"
        case .seatbelt: "Isolated macOS process"
        case .linuxVM: "Isolated Linux virtual machine"
        }
    }
}

extension OperationDetail {
    var reasonLabel: LocalizedText {
        switch reason {
        case "ask": "This step needs your approval."
        case "manual": "This step requires human approval in every mode."
        case "reviewUnavailable": "The reviewer could not approve this step. Review it yourself."
        case "reviewSuggested": "The reviewer suggested approval. Your decision is required."
        case "requiresMacIsolation": "This Mac script requires stronger isolation. Aides cannot run it in Linux or directly on the host."
        case "blocked": "Blocked by project policy."
        case "denied": "Permission denied."
        case "interrupted": "Project check interrupted."
        case "unavailable": "The operation or its required environment is unavailable."
        case "unknown": "The outcome is unknown. Check the project before sending another request."
        case "verified": "Result verified."
        case "failed": "Project check failed."
        case "approved": "Approved once."
        case "dispatched": "Dispatched. Aides must verify the result before continuing."
        default: "Review the current project settings."
        }
    }
}

extension OperationDetails {
    enum Control { case review, resume, verify, expired, stop }

    var unconfirmedComponentResult: Bool {
        componentReview?.text("status") == "unknown" ||
            (decisionStatus == "unknown" && plan == nil && entries.isEmpty)
    }

    var componentDeadline: Date? {
        guard !unconfirmedComponentResult, let time = componentReview?["timestamp"]?.intValue else { return nil }
        return Date(timeIntervalSince1970: Double(time) + 300)
    }

    /// Only the authorized detail response carries the current waiting version.
    /// A progress event or a cached draft must never enable an approval.
    func control(at date: Date) -> Control {
        guard !unconfirmedComponentResult else { return .stop }
        if let plan {
            guard plan.status == .waiting, componentReview == nil,
                  plan.matchesReceipts(self) else { return .stop }
        }
        if let row = componentReview {
            guard let sequence, sequence > 0, entries.isEmpty, row["operationID"]?.stringValue.flatMap(UUID.init(uuidString:)) != nil,
                  row["digest"]?.stringValue?.count == 64, let deadline = componentDeadline,
                  let summary = row["summary"]?.stringValue, OperationReview(summary: summary, detail: row["review"]) != nil else {
                return .stop
            }
            return deadline > date ? .review : .expired
        }
        guard let sequence, sequence > 0, entries.allSatisfy({ $0.sequence == sequence }),
              entries.dropLast().allSatisfy({ $0.status == .verified }) else { return .stop }
        guard let last = entries.last else { return .resume }
        switch last.status {
        case .pending:
            guard ["ask", "manual", "reviewUnavailable", "reviewSuggested"].contains(last.reason),
                  last.action == .validate || (last.action == .createReport && last.changes?.isEmpty == false),
                  !last.fingerprint.isEmpty else { return .stop }
            return (last.expires ?? .distantPast) > date ? .review : .expired
        case .approved:
            return (last.expires ?? .distantPast) > date ? .resume : .expired
        case .verified: return .resume
        case .dispatched: return .verify
        case .unknown: return last.action == .createReport ? .verify : .stop
        case .failed, .denied: return .stop
        }
    }

    func decision(approve: Bool, at date: Date) -> OperationDecision? {
        if let row = componentReview, control(at: date) == .review, let id = row["operationID"]?.stringValue.flatMap(UUID.init(uuidString:)),
           let digest = row["digest"]?.stringValue, let sequence {
            return OperationDecision(id: id, fingerprint: digest, sequence: sequence, approve: approve)
        }
        guard control(at: date) == .review, let last = entries.last, let sequence else { return nil }
        return OperationDecision(id: last.id, fingerprint: last.fingerprint, sequence: sequence, approve: approve)
    }
}

/// Only host-issued fields that reconstruct the trusted legacy summary may
/// replace its presentation. Untrusted strings remain literal, not Markdown.
struct OperationReview {
    let operation: String
    let effects: [String]
    let destination: String
    let account: String
    let resources: [String]
    let arguments: String

    init?(summary: String, detail: ComponentJSON?) {
        guard let detail else { return nil }
        operation = detail.text("operation")
        effects = detail.strings("effects")
        let target = detail.text("target")
        account = detail.text("account")
        resources = detail.strings("resources")
        arguments = detail.text("arguments")
        let lines = [operation, effects.joined(separator: ", "), target,
                     account, resources.joined(separator: ", "), arguments]
        guard !operation.isEmpty, !effects.isEmpty, !target.isEmpty, !arguments.isEmpty,
              lines.joined(separator: "\n").utf8.elementsEqual(summary.utf8) else { return nil }
        // Keep the signed-off English text intact for unknown notices and
        // translate only the exact host-issued suffix, never the operands.
        guard let notice = detail["appleNotice"]?.stringValue, !notice.isEmpty,
              target.utf8.suffix(notice.utf8.count + 1).elementsEqual(("\n" + notice).utf8)
        else { destination = target; return }
        let localized = notice.components(separatedBy:"\n").map { line -> String in
            guard let known = AppleImpact(rawValue:line),
                  known.rawValue.utf8.elementsEqual(line.utf8) else { return line }
            return L10n.lookup(known.rawValue)
        }
        destination = String(target.dropLast(notice.count)) + localized.joined(separator:"\n")
    }

    static func label(_ effect: String) -> String {
        switch effect {
        case "create": L10n.text("Create")
        case "update": L10n.text("Update")
        case "execute": L10n.text("Run a program")
        case "read": L10n.text("Read data")
        case "write": L10n.text("Write data")
        case "outbound": L10n.text("Send data externally")
        case "delete": L10n.text("Delete data")
        default: effect
        }
    }
}
