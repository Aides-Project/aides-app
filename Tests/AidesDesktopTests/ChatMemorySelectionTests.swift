import AidesCore
import AppKit
import Testing
@testable import AidesDesktop

@MainActor
struct ChatMemorySelectionTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_SELECTION_NATIVE"] == "1"))
    func messageSelectionKeepsNativeCopyWithoutOfferingMemory() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 380, height: 260),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let field = SelectionTextView(usingTextLayoutManager: false)
        window.contentView = field
        field.isSelectable = true
        field.isEditable = false
        let original = "Before 📚选区 After"
        field.string = original
        let event = try #require(NSEvent.mouseEvent(with: .rightMouseDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        var commands = [SelectionRequest]()
        field.actions = SelectionMenu(context: nil, source: nil) { commands.append($0) }
        field.setSelectedRange((original as NSString).range(of: "Before"))
        let menu = try #require(field.menu(for: event))
        let actions = menu.items.compactMap { $0 as? SelectionMenuItem }
        #expect(actions.map { $0.identifier?.rawValue } == ["aides.selection.lookup"])
        let stale = try #require(actions.first)

        let selection = "📚选区"
        let range = (original as NSString).range(of: selection)
        field.setSelectedRange(range)
        stale.performSelection()
        for source in [nil, ComponentJSON.object([:])] {
            field.actions = SelectionMenu(context: nil, source: source) { commands.append($0) }
            let current = try #require(field.menu(for: event))
            #expect(!current.items.contains { $0.identifier?.rawValue == "aides.selection.remember" })
            let copies = current.items.filter { $0.action == #selector(NSText.copy(_:)) }
            #expect(copies.count == 1 && copies.first?.target === field)
            let wrote = field.writeSelection(to: board, types: field.writablePasteboardTypes)
            try #require(wrote)
            let text = try #require(board.string(forType: .string))
            #expect(text.utf8.elementsEqual(selection.utf8))
            #expect(field.selectedRange() == range && field.string == original)
        }
        #expect(commands.isEmpty)
        field.canCopy = { false }
        #expect(field.menu(for: event) == nil)
        field.setSelectedRange(NSRange(location: 0, length: 0))
        #expect(SelectionMenu.excerpt(field) == nil)
    }
}
