/// These local uses have no Run, chat plan, component tools, or cloud route.
/// Keeping them separate from ContextPurpose prevents a chat from requesting
/// workspace observation through an ordinary context plan.
package enum HomeInferencePurpose: Sendable {
    case observation
    case conversation

    package var outputLimit: Int {
        switch self {
        case .observation: 48
        case .conversation: 1_024
        }
    }

    package var evidenceLimit: Int {
        switch self {
        case .observation: 4
        case .conversation: 12
        }
    }
}
