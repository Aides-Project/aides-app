import AidesCore
import SwiftUI

extension UUID {
    var accountTag: String { String(uuidString.prefix(8)) }
}

extension AccountCategory {
    var localizedTitle: String {
        switch self {
        case .personal: L10n.text("Personal")
        case .education: L10n.text("Education")
        case .work: L10n.text("Work")
        case .other: L10n.text("Other")
        }
    }
}

extension AccountConnectionStatus {
    var managementLabel: String {
        switch self {
        case .active: L10n.text("Connected")
        case .paused: L10n.text("Paused")
        case .reauthorizationRequired: L10n.text("Reauthorization required")
        case .disconnected: L10n.text("Disconnected")
        }
    }
}
