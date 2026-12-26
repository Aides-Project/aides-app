import Foundation

/// Compare only the fields being written. Never echo the old preference text.
package struct SettingsBaseline: Codable, Sendable, Equatable {
    package let defaultModelID: UUID?
    package let reviewModelID: UUID?
    package let preferenceRevision: Int

    package init(_ settings: PreferenceSettings) {
        defaultModelID = settings.defaultModelID
        reviewModelID = settings.reviewModelID
        preferenceRevision = settings.preferenceRevision
    }
}
