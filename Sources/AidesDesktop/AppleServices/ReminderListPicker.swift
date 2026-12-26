import Foundation

@MainActor
final class ReminderListPicker: SystemReminderPicker {
    private let picker = SourceListPanel()

    func choose(_ options: [String]) async throws -> Int {
        let list = SourceList(title: L10n.lookup("Choose a Reminders list"),
            explanation: L10n.lookup("Only this list will be connected. Reminders handles its notifications."),
            options: options)
        return try await picker.present(list)
    }

    func cancel() { picker.cancel() }
}
