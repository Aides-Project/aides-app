import AidesCore
import SwiftUI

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
