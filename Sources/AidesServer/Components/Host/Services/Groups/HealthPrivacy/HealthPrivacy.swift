import AidesCore
import Foundation

/// Health results may go only to the native report. Never feed the page's
/// generic results, templates, approval journal, selection or clipboard.
enum HealthPrivacy {
    static func allows(_ operation: CJ, package: String, connector: String, source: InvocationSource,
                       payload: CJ, nativeReport: Bool, child: Bool) -> Bool {
        let execution = operation["execution"]
        let profile = execution?["profile"]?["id"]?.stringValue
        // Also reserve the source IDs when a package replaces a profile or
        // asks for an OAuth alias. Neither is a second route to these grants.
        guard nativeReport || protectedProfile(profile) ||
                (package == "health" && protectedProfile(connector)) else { return true }
        guard nativeReport, !child, case .page(let page) = source, page.kind == .view,
              package == "health", page.entry == connector, profile == connector,
              connector == "polar" || connector == "googlehealth",
              execution?["adapter"] == .string("host"), execution?["capability"] == .string("service"),
              execution?["action"] == .string("read"), operation["connection"] == .string(connector),
              operation["availability"] == .array([.string("view")]),
              payload["readOnly"] == .bool(true), payload["operation"] == operation["id"],
              payload["chatGesture"] == nil, payload["selectionSource"] == nil,
              payload["contactHandoff"] == nil, payload["requestDigest"] == nil,
              !ComponentInvocation.needsApproval(operation, payload: payload)
        else { return false }
        return true
    }

    private static func protectedProfile(_ profile: String?) -> Bool {
        guard var name = profile else { return false }
        if name.hasPrefix("oauth.v2.") { name.removeFirst("oauth.v2.".count) }
        else if name.hasPrefix("oauth.") { name.removeFirst("oauth.".count) }
        return ["polar", "googlehealth", "polaragent", "googlehealthagent"].contains(name)
    }
}
