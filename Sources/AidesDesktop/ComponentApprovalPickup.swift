import AidesCore
import Foundation

extension ComponentClient {
    /// Only the initiating device, while still displaying the same request,
    /// can collect its result. This never sends an allow/deny or invokes again.
    func pickup(_ pending: ComponentJSON, binding: ComponentJSON, visible: () -> Bool,
                interval: Duration = .seconds(2), accessLost: () -> Void = {}) async -> ComponentJSON? {
        guard pending.flag("pickup"), let id = pending["approval"],
              UUID(uuidString: id.stringValue ?? "") != nil else { return nil }
        let start = epoch
        let deadline = ContinuousClock.now.advanced(by: .seconds(600))
        do {
            while visible(), start == epoch, !Task.isCancelled, ContinuousClock.now < deadline {
                try await Task.sleep(for: interval)
                guard visible(), start == epoch else { return nil }
                let result = try await pageRequest("approve", binding: binding,
                    fields: ["approval": id, "pickup": .bool(true)])
                guard visible(), start == epoch else { return nil }
                switch result.text("status") {
                case "waiting", "dispatching": continue
                case "ok", "failed", "cancelled", "denied", "unknown":
                    activityChanged()
                    return result
                default: throw ServerError.invalidResponse
                }
            }
        } catch {
            if case let ServerError.response(status, _) = error, [401,403,404,409].contains(status),
               visible(), start == epoch, !Task.isCancelled {
                accessLost()
            }
        }
        guard visible(), start == epoch, !Task.isCancelled else { return nil }
        activityChanged()
        return .object(["status": .string("unknown")])
    }
}

extension ComponentJSON {
    var pickupNotice: String? {
        if let notice = appleGatewayNotice { return notice }
        switch text("status") {
        case "denied": return L10n.text("Permission denied.")
        case "cancelled": return L10n.text("Cancelled")
        case "failed": return L10n.text("Failed")
        case "ok" where self["data"] == nil:
            return L10n.text("Completed on another device. The result is no longer available here.")
        case "ok": return nil
        default: return L10n.text("Stopped. Check Activity before retrying.")
        }
    }
}
