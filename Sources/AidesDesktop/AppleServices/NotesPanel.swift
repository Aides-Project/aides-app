import Foundation

@MainActor
final class NotesPanel: NotesFolderPicker {
    private let picker = SourceListPanel()

    func choose(_ options: [NotesSource], expires: Date) async throws -> Int {
        let list = SourceList(title: L10n.lookup("Choose a Notes folder"),
            explanation: L10n.lookup("Only this folder on this Mac will be available. Notes may sync changes to other devices."),
            options: options.map(\.label), confirm: L10n.lookup("Use this folder"),
            readOnly: Set(options.indices.filter { options[$0].shared }))
        return try await picker.present(list, expires: expires)
    }

    func cancel() { picker.cancel() }
}
