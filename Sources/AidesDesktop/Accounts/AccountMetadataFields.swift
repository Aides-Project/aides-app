import AidesCore

/// Only metadata can be rebased. Authorization, connection and destructive
/// actions keep their own frozen review and must never inherit this revision.
struct AccountMetadataFields {
    private(set) var base: AccountMetadataDraft
    var name: SettingsFieldDraft<String>
    var category: SettingsFieldDraft<AccountCategory?>
    var expiry: SettingsFieldDraft<String?>
    var reminder: SettingsFieldDraft<Bool>

    init(_ initial: AccountMetadataDraft) {
        base = initial
        name = .init(initial.name)
        category = .init(initial.category)
        expiry = .init(initial.expectedExpiry)
        reminder = .init(initial.reminderEnabled)
    }

    var conflict: Bool { name.conflict || category.conflict || expiry.conflict || reminder.conflict }

    var draft: AccountMetadataDraft {
        var result = base
        result.name = name.value
        result.category = category.value
        result.expectedExpiry = expiry.value
        result.reminderEnabled = reminder.value
        return result
    }

    // Escape rolls back only this edit. Keep any newer peer value and
    // reconcile it against the draft that existed when the pencil opened.
    mutating func revertName(to previous: SettingsFieldDraft<String>) {
        var restored = previous
        restored.receive(name.latest)
        name = restored
    }

    mutating func receive(_ next: AccountMetadataDraft) {
        guard base.scope.workspace == next.scope.workspace, base.id == next.id,
              next.scope.revision > base.scope.revision else { return }
        name.receive(next.name)
        category.receive(next.category)
        expiry.receive(next.expectedExpiry)
        reminder.receive(next.reminderEnabled)
        base = next
    }
}
