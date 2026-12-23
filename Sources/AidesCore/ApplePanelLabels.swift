// Keep this closed vocabulary in sync with the public Apple v1 table.
// A profile, never an installation ID or a piece of service data, selects it.
extension AppleRoute {
    package func panelLabels(for caller: String) -> [String] {
        guard callers.contains(caller) else { return [] }
        if caller == "widget" { return profile == "apple.weather" ? PanelLabels.forecast : [] }
        guard caller == "view" else { return [] }
        switch profile {
        case "apple.contacts": return PanelLabels.contacts
        case "apple.notes": return PanelLabels.notes
        case "apple.photos": return PanelLabels.photos
        case "apple.music": return PanelLabels.music
        case "apple.translation": return PanelLabels.translation
        case "apple.weather": return PanelLabels.weather
        default: return []
        }
    }

    package static func weatherConditionLabel(_ condition: String) -> String? {
        PanelLabels.conditions.contains(condition) ? "ui.weather.condition." + condition : nil
    }
}

private enum PanelLabels {
    static let contacts = [
        "append", "back", "cancel", "conflict", "create", "duplicates", "email", "familyName",
        "givenName", "matches", "name", "newContact", "newValue", "next", "noMatches", "noValues",
        "organization", "phone", "previous", "query", "refresh", "rename", "replace", "review",
        "search", "select", "separate", "verified"
    ].map { "ui.contacts." + $0 } + ["contacts.createHint"]

    static let notes = [
        "append", "back", "cancel", "compare", "conflict", "create", "current", "discard",
        "draft", "edit", "empty", "error", "extra", "get", "hint", "limit", "list", "modified",
        "new", "next", "notice", "open", "previous", "query", "readonly", "refresh", "search",
        "text", "truncated", "unknown", "update", "verified"
    ].map { "ui.notes." + $0 }

    static let photos = [
        "addHint", "addtoalbum", "albumHint", "albumName", "classify", "classifyHint", "clear",
        "cloudOnly", "confidence", "createHint", "createalbum", "date", "empty", "error",
        "expired", "export", "exportHint", "file", "fileSource", "filename", "from", "height",
        "import", "importHint", "invalidAlbumName", "invalidDates", "invalidFilename", "label",
        "list", "local", "next", "noLabels", "photosSource", "pick", "pickHint", "preview",
        "previewAlt", "previous", "removeHint", "removefromalbum", "select", "selected",
        "submitted", "to", "unknown", "verified", "width"
    ].map { "ui.photos." + $0 }

    static let music = [
        "album", "append", "appendHint", "artist", "back", "clear", "conflict", "createHint",
        "createplaylist", "denied", "empty", "expired", "get", "isPrivate", "isPublic", "kind",
        "list", "name", "next", "noItems", "open", "opened", "playlist", "previous", "query",
        "readOnly", "refresh", "search", "selectPlaylist", "selectSong", "selectedPlaylist",
        "selectedSong", "song", "unavailable", "unknown", "verified", "video"
    ].map { "ui.music." + $0 }

    static let translation = [
        "add", "apple", "appleCheck", "appleDownload", "appleInstalled", "appleMissing",
        "appleScope", "appleSource", "appleUnavailable", "appleUnsupported", "appleValidation",
        "busy", "cancel", "casual", "characters", "choose", "clear", "cloud", "cloudAI", "copy",
        "detected", "discard", "edit", "empty", "engine", "export", "failed", "file", "formal",
        "format", "glossary", "input", "inspect", "limit", "list", "local", "localAI", "model",
        "name", "neutral", "next", "output", "pages", "pdf", "pick", "pickEngine", "previous",
        "remove", "replacement", "reset", "retry", "saved", "scope", "segments", "select",
        "source", "target", "term", "text", "tokens", "tone", "translate", "unavailable",
        "unknown", "validation"
    ].map { "ui.translator." + $0 } + ["guide.copy", "guide.privacy", "guide.retry"]

    static let conditions: Set<String> = [
        "blizzard", "blowingDust", "blowingSnow", "breezy", "clear", "cloudy", "drizzle",
        "flurries", "foggy", "freezingDrizzle", "freezingRain", "frigid", "hail", "haze",
        "heavyRain", "heavySnow", "hot", "hurricane", "isolatedThunderstorms", "mostlyClear",
        "mostlyCloudy", "partlyCloudy", "rain", "scatteredThunderstorms", "sleet", "smoky",
        "snow", "strongStorms", "sunFlurries", "sunShowers", "thunderstorms", "tropicalStorm",
        "windy", "wintryMix"
    ]

    static let forecast = [
        "alertTitle", "alertsUnavailable", "alertsUnsupported", "cached", "details", "fresh",
        "legal", "noAlerts", "now", "temp", "updated"
    ].map { "ui.weather." + $0 } + conditions.map { "ui.weather.condition." + $0 }

    static let weather = forecast + [
        "chance", "checked", "daily", "direction", "expires", "feels", "high", "hourly",
        "humidity", "low", "missing", "noForecast", "rainRate", "sunrise", "sunset", "uv",
        "visibility", "wind"
    ].map { "ui.weather." + $0 }
}
