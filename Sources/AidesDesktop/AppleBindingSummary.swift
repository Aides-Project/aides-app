import AidesCore
import Foundation

/// The page and its connector must describe the same live grant. In particular
/// a stale page may not inherit the title of a newly selected calendar.
@MainActor
enum AppleBindingSummary {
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
        return [AppleSourceCopy.title(source.text("profile")), name, source.text("label")].joined(separator: " · ")
    }
}
