import AidesCore
import AppKit
import Testing
@testable import AidesDesktop

@MainActor
struct ChatMemorySelectionTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_SELECTION_NATIVE"] == "1"))
    func menuAndInlineActionUseOnlyTheCurrentMessageSelection() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 380, height: 260),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let field = SelectionTextView(usingTextLayoutManager: false)
        window.contentView = field
        field.isSelectable = true
        field.isEditable = false
        field.string = "Before 📚选区 After"
        let fields = NSHashTable<SelectionTextView>.weakObjects()
        fields.add(field)
        var reviews = [String?]()
        let entry = ChatMemoryEntry(fields: fields) { reviews.append($0) }
        let menu = SelectionMenu(context: nil, source: nil, present: { _ in
            Issue.record("Remember must not run an external selection command")
        }, memory: entry)
        field.actions = menu
        field.setSelectedRange((field.string as NSString).range(of: "📚选区"))
        func remember() throws -> SelectionMenuItem {
            let item = menu.menu(nil, in: field)?.items.first { $0.identifier?.rawValue == "aides.selection.remember" }
            return try #require(item as? SelectionMenuItem)
        }
        let action = try remember()
        action.performSelection()
        action.performSelection()
        entry.reviewCurrent()
        #expect(reviews == ["📚选区", "📚选区"])
        let stale = try remember()
        field.setSelectedRange(NSRange(location: 6, length: 1))
        stale.performSelection()
        entry.reviewCurrent()
        field.setSelectedRange(NSRange(location: 0, length: 0))
        entry.reviewCurrent()
        #expect(reviews == ["📚选区", "📚选区", "", nil])
        field.setSelectedRange(NSRange(location: 0, length: 5))
        let restricted = SelectionMenu(context: nil, source: .object([:]), present: { _ in }, memory: entry)
        field.actions = restricted
        #expect(restricted.menu(nil, in: field)?.items.contains { $0.identifier?.rawValue == "aides.selection.remember" } != true)
        entry.reviewCurrent()
        #expect(reviews.last == "")
    }
}
