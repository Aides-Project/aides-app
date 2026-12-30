// The raw values are part of the persisted receipt format. New
// submissions take their limits from structured choices only.
enum RecallPolicy: String, Codable, Sendable {
    case standard, compare, excluded, selectedOnly

    var excludesHistory: Bool { self == .excluded || self == .selectedOnly }

}

enum LookupScope: String, Codable, Sendable {
    case standard, noMethods, noDiscovery, noDocuments, noTools, noToolsOrMethods, messageOnly, namedDocument, namedPair, namedList

    var named: Bool { self == .namedDocument || self == .namedPair || self == .namedList }
    var canDiscover: Bool { self == .standard || self == .noMethods || named }
    var permitsMethod: Bool { self != .noMethods && self != .noToolsOrMethods && self != .messageOnly && self != .namedDocument }
}
