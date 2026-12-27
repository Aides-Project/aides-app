import AidesCore
import SwiftUI

extension ChatFollowUpMode {
    static let preferenceKey = "aides.followUpBehavior"
    static let initial: Self = .steer

    var other: Self { self == .steer ? .queue : .steer }
    var title: String { self == .steer ? L10n.text("Steer") : L10n.text("Queue") }
}

struct ChatFollowUpSettings: View {
    @AppStorage(ChatFollowUpMode.preferenceKey) private var mode = ChatFollowUpMode.initial

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 16) {
                // Measure the row with a wrapped explanation, not the
                // unbroken single-line width of its longest translation.
                explanation.frame(minWidth: 200, idealWidth: 240, maxWidth: .infinity, alignment: .leading)
                choice
            }
            VStack(alignment: .leading, spacing: 8) {
                explanation
                choice
            }
        }
    }

    private var explanation: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(L10n.text("Follow-up behavior"))
            Text(L10n.text("While Aides is working, queue the next message or steer the current task. Press ⌘↩ to switch for one message."))
                .desktopUIFont(.callout)
                .foregroundStyle(DesktopSecondary())
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var choice: some View {
        Picker(L10n.text("Follow-up behavior"), selection: $mode) {
            Text(ChatFollowUpMode.queue.title).tag(ChatFollowUpMode.queue)
            Text(ChatFollowUpMode.steer.title).tag(ChatFollowUpMode.steer)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
        .accessibilityLabel(L10n.text("Follow-up behavior"))
        .accessibilityIdentifier("settings-follow-up-behavior")
    }
}
