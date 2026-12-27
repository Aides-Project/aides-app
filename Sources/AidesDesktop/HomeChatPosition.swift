import SwiftUI

/// Window-local bookmarks for ordinary Home chats, independent of the
/// assistant. Keep geometry and a range only. Scroll samples do not trigger
/// SwiftUI observation or writes to either conversation store.
@MainActor
final class HomeChatPosition {
    private var current: CGFloat?
    private var saved: CGFloat?
    private var selection: (revision: Int, range: NSRange)?

    func observe(offset: CGFloat, nearEnd: Bool) {
        current = nearEnd || !offset.isFinite ? nil : max(0, offset)
    }

    func leave() { saved = current }

    func takeOffset() -> CGFloat? {
        defer { saved = nil }
        return saved
    }

    func saveSelection(_ editor: ChatComposerFocus) {
        selection = nil
        guard let field = editor.field, !field.hasMarkedText(), !field.string.isEmpty else { return }
        selection = (field.string.hashValue, field.selectedRange())
    }

    func restoreSelection(_ editor: ChatComposerFocus) {
        defer { selection = nil }
        guard let field = editor.field, !field.hasMarkedText(), let selection,
              field.string.hashValue == selection.revision, selection.range.location != NSNotFound,
              NSMaxRange(selection.range) <= field.string.utf16.count else { return }
        field.setSelectedRange(selection.range)
    }
}

extension EnvironmentValues {
    @Entry var homeChatPosition: HomeChatPosition? = nil
}
