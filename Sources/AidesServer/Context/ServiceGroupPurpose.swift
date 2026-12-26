import Foundation

/// Additional host ceilings for the reviewed service groups. A ceiling
/// grants nothing by itself. The adapter, signed profile, selected resource,
/// user consent and current invocation still have to agree.
enum ServiceGroupPurpose {
    static func ceiling(for profile: String) -> Set<DataPurpose>? {
        let id: Substring
        if profile.hasPrefix("oauth.v2.") {
            id = profile.dropFirst("oauth.v2.".count)
        } else if profile.hasPrefix("oauth.") {
            id = profile.dropFirst("oauth.".count)
        } else {
            id = profile[...]
        }
        let agent = id.hasSuffix("agent")
        let provider = agent ? id.dropLast("agent".count) : id
        switch provider {
        case "wikipedia", "wikidata", "met":
            // Saving an attributed public reference is a separate operation.
            return [.display, .localModel, .cloudModel, .storage]
        case "nextcloud", "caldav", "carddav":
            // DAV checkpoints are private to the reviewed collection.
            return [.display, .localModel, .storage, .automation]
        case "trello", "jira", "confluence", "feishu", "lark", "hubspot", "ga4", "searchconsole":
            // Only a separate, explicitly reviewed Agent projection can
            // deliver a minimal result to the host's in-process model.
            return agent ? [.display, .localModel] : [.display]
        case "asana", "miro", "discord", "telegram", "blogger", "mastodon",
             "polar", "googlehealth", "stripe", "shopify", "xero", "sentry", "anilist":
            // No model, storage or forwarding authority for these results,
            // including summaries. Bot delivery uses a separate consent flow.
            return [.display]
        case "lastfm":
            return []
        default:
            return nil
        }
    }
}
