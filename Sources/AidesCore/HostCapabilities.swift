/// The page protocol, component host ABI and app release evolve independently.
/// Advertise only protocol versions that this client understands.
package enum HostCapability: String, CaseIterable, Sendable {
    case file, format, account, content, sync, service, system, command, model, apple

    private static let floor = [0, 8, 0]
    package static let minimum = floor.map(String.init).joined(separator: ".")
    package static let version = 1
    private static let widgetsAndConnectorsFloor = [0, 8, 6]
    package static let widgetsAndConnectorsMinimum = widgetsAndConnectorsFloor.map(String.init).joined(separator: ".")
    // A debug checkout can exercise the next ABI before packaging catches up.
    // A shipped client and its server must both use the actual product release.
    package static let componentVersion: String = {
        #if DEBUG
        let preview = [chatFloor, ecosystemFloor, widgetsAndConnectorsFloor]
            .reduce(floor) { $0.lexicographicallyPrecedes($1) ? $1 : $0 }
        if !supportsHost(AidesVersion.current, minimum: preview) {
            return preview.map(String.init).joined(separator: ".")
        }
        #endif
        return AidesVersion.current
    }()

    private static func supportsHost(_ release: String, minimum: [Int] = floor) -> Bool {
        let parts = release.split(separator: ".").compactMap { Int($0) }
        return parts.count == 3 && parts.allSatisfy { $0 >= 0 } &&
            parts.map(String.init).joined(separator: ".") == release && !parts.lexicographicallyPrecedes(minimum)
    }

    // Wire support for Drive's manual and agent connectors. This is never
    // an executable adapter. Pre-0.8.1 clients only understand generic service
    // reads and cannot safely display a Drive preview or resolve an export.
    package static let driveView = "driveView"

    // Presentation only. Never acceptable as execution.capability.
    package static let plotView = "plotView"
    package static let chatSummary = "chatSummary"
    package static let widgetPresentation = "widgetPresentation"
    static let chatFloor = [0, 8, 3]
    package static let chatMinimum = chatFloor.map(String.init).joined(separator: ".")

    // Service profiles that require the reviewed operation and data-use
    // protocol. This is a wire marker, never an execution capability or grant.
    package static let ecosystemServices = "ecosystemServices"
    package static let ecosystemVersion = 2
    private static let ecosystemFloor = [0, 8, 3]
    package static let ecosystemMinimum = ecosystemFloor.map(String.init).joined(separator: ".")
    private static let ecosystemProfiles: Set<String> = [
        "homeassistant", "homehistory", "zotero", "openalex", "crossref", "pubmed", "readwise", "reader", "raindrop",
        "todoist", "linear", "airtable", "dropbox", "canva", "wordpress", "youtube", "youtubepublic",
        "trakt", "tmdb", "usda", "aeroapi", "gtfs", "worldbank", "sec", "paperless", "zoom", "googlebooks", "googlebookslibrary",
        "openlibrary", "googlecalendar", "outlookcalendar", "googletasks", "mstodo", "onenote",
        "googledocs", "googlesheets", "googleslides", "immich", "toggl"
    ]

    // Grouped sources need independent grants, response projections and
    // cancellation. A client that implements only the v2 service wire cannot
    // safely open those pages. Older packages keep their original requirements.
    package static let serviceGroups = "serviceGroups"
    private static let groupProfiles: Set<String> = [
        "wikipedia", "wikidata", "met", "asana", "trello", "jira", "confluence", "miro",
        "feishu", "lark", "discord", "telegram", "blogger", "mastodon", "polar", "googlehealth",
        "stripe", "shopify", "hubspot", "xero", "ga4", "searchconsole", "sentry", "anilist",
        "nextcloud", "caldav", "carddav"
    ]

    package static func isGroupProfile(_ profile: String?) -> Bool {
        guard let profile else { return false }
        if groupProfiles.contains(profile) { return true }
        return profile.hasSuffix("agent") && groupProfiles.contains(String(profile.dropLast("agent".count)))
    }

    package static func isEcosystemProfile(_ profile: String?) -> Bool {
        guard let profile else { return false }
        if profile.hasPrefix("oauth.v2.") || ecosystemProfiles.contains(profile) || isGroupProfile(profile) { return true }
        return profile.hasSuffix("agent") && ecosystemProfiles.contains(String(profile.dropLast("agent".count)))
    }

    package static let advertisement = capabilities(for: componentVersion)

    package static func capabilities(for release: String) -> ComponentJSON {
        guard supportsHost(release) else { return .object([:]) }
        let supportsApple = supportsHost(release, minimum: AppleRoute.minimumParts)
        let available = allCases.filter { $0 != .apple || supportsApple }
        var result = Dictionary(uniqueKeysWithValues: available.map { ($0.rawValue, ComponentJSON.number(Double(version))) })
        if supportsHost(release, minimum: [0, 8, 1]) {
            result[driveView] = .number(Double(version))
            result[plotView] = .number(Double(version))
        }
        if supportsHost(release, minimum: widgetsAndConnectorsFloor) {
            result[widgetPresentation] = .number(Double(version))
        }
        if supportsHost(release, minimum: chatFloor) {
            result[chatSummary] = .number(Double(version))
        }
        if supportsHost(release, minimum: ecosystemFloor) {
            result[ecosystemServices] = .number(Double(ecosystemVersion))
            result[serviceGroups] = .number(Double(version))
        }
        return .object(result)
    }

    package static func isSync(_ execution: ComponentJSON?) -> Bool {
        execution?["adapter"] == .string("host") && execution?["capability"] == .string("sync") &&
            execution?["version"]?.intValue == version && execution?["action"] == .string("refresh")
    }

    package static func accepts(_ requirements: ComponentJSON, advertised: ComponentJSON?) -> Bool {
        guard let fields = requirements.objectValue else { return false }
        return fields.allSatisfy { key, value in
            if key == serviceGroups {
                return value.intValue == version && advertised?[key] == value &&
                    fields[ecosystemServices]?.intValue == ecosystemVersion
            }
            if key == ecosystemServices {
                return value.intValue == ecosystemVersion && advertised?[key] == value
            }
            return (HostCapability(rawValue: key) != nil || [driveView, plotView, chatSummary, widgetPresentation].contains(key)) &&
                value.intValue == version && advertised?[key] == value
        }
    }
}
