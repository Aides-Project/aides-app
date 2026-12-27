import AppKit
import SwiftUI

private struct ChatParagraphGroupKey: EnvironmentKey {
    static let defaultValue: ChatParagraphSelection? = nil
}

private struct ChatParagraphIndexKey: EnvironmentKey {
    static let defaultValue: Int? = nil
}

extension EnvironmentValues {
    var chatParagraphGroup: ChatParagraphSelection? {
        get { self[ChatParagraphGroupKey.self] }
        set { self[ChatParagraphGroupKey.self] = newValue }
    }
    var chatParagraphIndex: Int? {
        get { self[ChatParagraphIndexKey.self] }
        set { self[ChatParagraphIndexKey.self] = newValue }
    }
}

struct ChatParagraphOwner: ViewModifier {
    @ViewState private var group = ChatParagraphSelection()

    func body(content: Content) -> some View {
        content.environment(\.chatParagraphGroup, group)
    }
}

/// TextKit handles selection inside one field. For a continuous drag over
/// adjacent Markdown fields, keep all fragments scoped to this reply and
/// window. Component content and native controls never join the selection.
@MainActor
final class ChatParagraphSelection {
    private let fields = NSHashTable<SelectionTextView>.weakObjects()
    private var selected: [ObjectIdentifier] = []

    var spansFields: Bool { selected.count > 1 }

    func register(_ field: SelectionTextView) { fields.add(field) }

    func remove(_ field: SelectionTextView) {
        if selected.contains(ObjectIdentifier(field)) { clear() }
        fields.remove(field)
    }

    func clear() {
        guard !selected.isEmpty else { return }
        let previous = selected
        selected.removeAll()
        for field in fields.allObjects where previous.contains(ObjectIdentifier(field)) {
            field.setSelectedRange(NSRange(location: 0, length: 0))
        }
    }

    private func ordered(in window: NSWindow) -> [SelectionTextView] {
        fields.allObjects.filter {
            $0.window === window && !$0.isHiddenOrHasHiddenAncestor && $0.isSelectable && $0.actions?.source == nil
        }.sorted { a, b in
            let left = a.convert(a.bounds, to: nil)
            let right = b.convert(b.bounds, to: nil)
            return abs(left.maxY - right.maxY) < 0.5 ? left.minX < right.minX : left.maxY > right.maxY
        }
    }

    /// Read exact UTF-16 slices only at copy time. A changed field,
    /// detached window or revoked permission invalidates the entire operation.
    func text(in window: NSWindow) -> String? {
        let current = ordered(in: window).filter { selected.contains(ObjectIdentifier($0)) }
        guard spansFields, current.map(ObjectIdentifier.init) == selected else { return nil }
        var fragments: [String] = []
        for field in current {
            let range = field.selectedRange()
            guard field.canCopy(), field.actions?.context?.active() != false, field.selectedRanges.count == 1,
                  range.length > 0, let slice = Range(range, in: field.string) else { return nil }
            fragments.append(field.selectedMathSource ?? String(field.string[slice]))
        }
        return fragments.joined(separator: "\n\n")
    }

    func select(from first: SelectionTextView, offset: Int, through last: SelectionTextView, end: Int) {
        guard let window = first.window else { return }
        let ordered = ordered(in: window)
        guard let a = ordered.firstIndex(of: first), let b = ordered.firstIndex(of: last) else { return }
        let lower = min(a, b), upper = max(a, b)
        var current: [ObjectIdentifier] = []
        for (i, field) in ordered.enumerated() {
            let length = field.string.utf16.count
            let head = i == lower ? (a < b ? offset : a == b ? min(offset, end) : end) : 0
            let tail = i == upper ? (a < b ? end : a == b ? max(offset, end) : offset) : length
            let active = (lower...upper).contains(i) && head >= 0 && tail <= length && tail >= head
            let range = active ? NSRange(location: head, length: tail - head) : NSRange(location: 0, length: 0)
            if range != field.selectedRange() { field.setSelectedRange(range) }
            if range.length > 0 { current.append(ObjectIdentifier(field)) }
        }
        selected = current
    }

    func track(_ event: NSEvent, in origin: SelectionTextView) -> Bool {
        clear()
        guard event.clickCount == 1, event.modifierFlags.intersection([.shift, .control, .option, .command]).isEmpty,
              let window = origin.window, ordered(in: window).count > 1 else { return false }
        let point = origin.convert(event.locationInWindow, from: nil)
        let start = origin.characterIndexForInsertion(at: point)
        if let storage = origin.textStorage, storage.length > 0,
           storage.attribute(.link, at: min(start, storage.length - 1), effectiveRange: nil) != nil { return false }
        guard window.makeFirstResponder(origin) else { return false }
        origin.setSelectedRange(NSRange(location: start, length: 0))
        while let move = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            guard move.type == .leftMouseDragged, origin.window === window else { break }
            _ = origin.autoscroll(with: move)
            let location = move.locationInWindow
            let target = ordered(in: window).min { a, b in
                @MainActor func distance(_ field: SelectionTextView) -> CGFloat {
                    let rect = field.convert(field.bounds, to: nil)
                    return max(0, location.y - rect.maxY, rect.minY - location.y)
                }
                return distance(a) < distance(b)
            }
            guard let target else { break }
            let local = target.convert(location, from: nil)
            let end = target.characterIndexForInsertion(at: local)
            select(from: origin, offset: start, through: target, end: end)
        }
        return true
    }
}
