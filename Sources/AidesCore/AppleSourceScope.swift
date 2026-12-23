import Foundation

/// The selector never needs a path, a credential, a dataset or the component's
/// configuration. The host derives the service and operation IDs from the
/// verified connector, and compares this projection again at commit time.
package enum AppleSourceScope {
    private static let keys: Set<String> = [
        "area", "installation", "kind", "entry", "id", "version", "projects", "connection",
        "enabled", "operations", "eligible", "appleCloud", "expires"
    ]

    package static func project(_ binding: ComponentJSON) -> ComponentJSON {
        .object((binding.objectValue ?? [:]).filter { keys.contains($0.key) })
    }

    package static func operations(_ connector: ComponentJSON?) -> [ComponentJSON] {
        (connector?["operations"]?.arrayValue ?? []).filter { $0["execution"]?["capability"] == .string("apple") }
    }
}
