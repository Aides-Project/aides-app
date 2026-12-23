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

    /// Only the authorized detail response carries the current waiting version.
    /// A progress event or a cached draft must never enable an approval.
    func control(at date: Date) -> Control {
        if let row = componentReview {
            guard let sequence, sequence > 0, entries.isEmpty, row["operationID"]?.stringValue.flatMap(UUID.init(uuidString:)) != nil,
                  row["digest"]?.stringValue?.count == 64, let time = row["timestamp"]?.intValue,
                  let summary = row["summary"]?.stringValue, OperationReview(summary: summary, detail: row["review"]) != nil else {
                return .stop
            }
            return Date(timeIntervalSince1970: Double(time) + 300) > date ? .review : .expired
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
        if let notice = detail["appleNotice"]?.stringValue,
           target.hasSuffix("\n" + notice) {
            // Localize only exact, host-authored warning lines already in
            // the validated summary. Never translate user-supplied text.
            let localized = notice.components(separatedBy:"\n").map { line -> String in
                switch line {
                case "Aides cannot verify this shortcut’s steps or destinations. It may send data externally or change files. Review its current steps before approving this run.":
                    L10n.text("Aides cannot verify this shortcut’s steps or destinations. It may send data externally or change files. Review its current steps before approving this run.")
                case "Notes will open on the selected Mac.":
                    L10n.text("Notes will open on the selected Mac.")
                case "Changes to Apple Notes may sync to other devices.":
                    L10n.text("Changes to Apple Notes may sync to other devices.")
                case "Request the selected Mac’s location once. You can choose a point manually instead.":
                    L10n.text("Request the selected Mac’s location once. You can choose a point manually instead.")
                case "Open this point in Apple Maps on the selected Mac.":
                    L10n.text("Open this point in Apple Maps on the selected Mac.")
                case "Send this request to Apple Maps from the selected Mac.":
                    L10n.text("Send this request to Apple Maps from the selected Mac.")
                case "This occurrence only": L10n.text("This occurrence only")
                case "This occurrence and all following occurrences": L10n.text("This occurrence and all following occurrences")
                case "Changes may sync to other devices and notify people who share the calendar.":
                    L10n.text("Changes may sync to other devices and notify people who share the calendar.")
                case "Apple Reminders handles alerts. Changes may sync to other devices and be visible to anyone sharing the list.":
                    L10n.text("Apple Reminders handles alerts. Changes may sync to other devices and be visible to anyone sharing the list.")
                case "Completing a repeating reminder may create the next occurrence.":
                    L10n.text("Completing a repeating reminder may create the next occurrence.")
                case "Deleting a repeating reminder may affect future occurrences.":
                    L10n.text("Deleting a repeating reminder may affect future occurrences.")
                default: line
                }
            }
            destination = String(target.dropLast(notice.count)) + localized.joined(separator:"\n")
        } else { destination = target }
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
