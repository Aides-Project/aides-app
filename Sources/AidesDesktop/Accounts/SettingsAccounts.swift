import AidesCore
import SwiftUI

struct AccountNavigation: Sendable {
    let open: @MainActor @Sendable (UUID, UUID?) -> Void
}

extension EnvironmentValues {
    @Entry var accountNavigation: AccountNavigation?
}
