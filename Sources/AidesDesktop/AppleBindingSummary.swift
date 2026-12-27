import AidesCore
import Foundation

/// The page and its connector must describe the same live grant. In particular
/// a stale page may not inherit the title of a newly selected calendar.
@MainActor
enum AppleBindingSummary {
    /// Page loading is read-only. A transport outage cannot establish a permission change.
    static func loadFailure(_ error: Error) -> String {
        switch ExternalServiceState.classify(error) {
        case .timedOut:
            ccText("The workspace took too long to respond. Reload to try again.", "工作区响应超时，请重新加载。")
        case .offline:
            ExternalServiceState.offline.message
        case .rateLimited:
            ExternalServiceState.rateLimited.message
        case .signInRequired, .insufficientPermissions:
            ccText("Review this component’s access in Area Settings.", "请在领域设置中核对该组件的访问权限。")
        default:
            ccText("Couldn’t load this view. Reload or check its source in Area Settings.", "未能加载页面，请重新加载或在领域设置中检查来源。")
        }
    }

    static func label(_ connector: ComponentJSON?, page: ComponentJSON?,
                      deviceName: (@MainActor (UUID) -> String?)?) -> String? {
        guard let connector, let source = connector["apple"] else { return nil }
        guard let page, connector.flag("enabled"), page.flag("enabled"),
              let id = page["connector"]?.stringValue, connector.fieldID == id,
              let version = page["connectorVersion"]?.intValue, connector["version"]?.intValue == version,
              source["revision"]?.intValue == version, connector.text("kind") == "connector",
              page["installation"] != nil, connector["installation"] == page["installation"],
              page["area"] != nil, connector["area"] == page["area"],
              connector.strings("resources").contains("apple"), !source.text("label").trimmed.isEmpty,
              let target = UUID(uuidString: source.text("device"))
        else { return L10n.text("Review required") }
        guard let name = deviceName?(target) else { return L10n.text("Device no longer paired") }
        return [AppleSourceCopy.title(source.text("profile")), source.text("label"), name].joined(separator: "\n")
    }
}
