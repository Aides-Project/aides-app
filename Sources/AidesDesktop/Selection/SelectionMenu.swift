import AidesCore
import AppKit
import SwiftUI

@MainActor
struct SelectionContext {
    let workspace: Workspace
    let workspaceID: UUID?
    let client: ComponentClient?
    let ask: (@MainActor (ChatFileAttachment) throws -> Void)?
    let active: @MainActor () -> Bool
}

extension EnvironmentValues {
    @Entry var selectionContext: SelectionContext? = nil
    @Entry var chatMemoryEntry: ChatMemoryEntry? = nil
    @Entry var selectionSource: ComponentJSON? = nil
}

enum SelectionCommand: String {
    case lookup, translate, ask, card, note

    var title: String {
        switch self {
        case .lookup: L10n.text("Look Up")
        case .translate: L10n.text("Translate")
        case .ask: L10n.text("Ask Aides")
        case .card: L10n.text("Add to Flashcards")
        case .note: L10n.text("Save selection to Apple Notes")
        }
    }
}

/// A menu cannot follow a reconnect or a newly granted page while tracking.
@MainActor
struct SelectionRequest: Identifiable {
    let id = UUID()
    let excerpt: SelectionExcerpt
    let command: SelectionCommand
    let source: ComponentJSON?
    let context: SelectionContext?
    private let session: ChatSession?
    private let epoch: UUID?

    init(_ excerpt: SelectionExcerpt, command: SelectionCommand, source: ComponentJSON?, context: SelectionContext?) {
        self.excerpt = excerpt
        self.command = command
        self.source = source
        self.context = context
        session = context.flatMap { ChatSession($0.workspace) }
        epoch = context?.client?.epoch
    }

    var current: Bool {
        guard let context else { return source == nil }
        guard context.active(), session == ChatSession(context.workspace) else { return false }
        guard let client = context.client else { return source == nil }
        guard client.epoch == epoch else { return false }
        if let source { return client.selectionConnector(for:source) != nil }
        return true
    }

    var targetsAllowed: Bool {
        guard current, session != nil, let context, let client = context.client,
              let workspace = context.workspaceID,
              client.catalog?.text("workspaceID") == workspace.uuidString else { return false }
        guard let source else { return true }
        return client.selectionMayRetain(from:source)
    }

    func targets(_ kind: SelectionDestination) -> [SelectionTarget] {
        guard targetsAllowed, let client = context?.client else { return [] }
        return client.selectionTargets(kind)
    }

    var allowed: Bool {
        guard current else { return false }
        switch command {
        case .lookup: return excerpt.canLookUp
        case .translate: return excerpt.text.utf8.count <= 12288 && !targets(.translator).isEmpty
        case .ask: return session != nil && context?.ask != nil && (source == nil || targetsAllowed)
        case .note:
            guard AppleNoteText.accepts(excerpt.text), let client = context?.client,
                  source.map({ client.selectionCanSaveNote(from: $0) }) ?? true else { return false }
            return !targets(.notes).isEmpty
        case .card: return excerpt.text.unicodeScalars.count <= 1200 && !targets(.flashcards).isEmpty
        }
    }
}

@MainActor
final class SelectionMenuItem: NSMenuItem {
    private var execute: (() -> Void)?

    convenience init(_ command: SelectionCommand, execute: @escaping () -> Void) {
        self.init(command.title, id: command.rawValue, execute: execute)
    }

    init(_ title: String, id: String, execute: @escaping () -> Void) {
        super.init(title:title,action:#selector(performSelection),keyEquivalent:"")
        self.execute = execute
        target = self
        identifier = .init("aides.selection." + id)
    }

    required init(coder: NSCoder) { fatalError("Programmatic menu item") }

    func discard() {
        execute = nil
        isEnabled = false
    }

    @objc func performSelection() {
        guard isEnabled else { return }
        let action = execute
        execute = nil
        action?()
    }
}

@MainActor
struct SelectionMenu {
    let context: SelectionContext?
    let source: ComponentJSON?
    let present: (SelectionRequest) -> Void
    var memory: ChatMemoryEntry?

    static func excerpt(_ view: NSTextView) -> SelectionExcerpt? {
        guard view.isSelectable, !view.hasMarkedText(), view.selectedRanges.count == 1 else { return nil }
        if let source = (view as? SelectionTextView)?.selectedMathSource {
            return SelectionExcerpt(source, range: NSRange(location: 0, length: source.utf16.count))
        }
        return SelectionExcerpt(view.string,range:view.selectedRange())
    }

    func menu(_ native: NSMenu?, in view: NSTextView) -> NSMenu? {
        // AppKit can reuse the same native menu for a new selection.
        // Leave disabled native commands alone, retire only our own actions.
        for case let previous as SelectionMenuItem in native?.items ?? [] {
            previous.discard()
            native?.removeItem(previous)
        }
        guard let excerpt = Self.excerpt(view) else { return native }
        let menu = native ?? NSMenu()
        // Keep AppKit copy, spelling and editing commands. Use one explicit
        // path for dictionary and translation; do not open the system cloud
        // translation panel as a fallback to a missing component.
        let replaced = ["lookUpInDictionary:", "translate:"]
        for item in menu.items where replaced.contains(item.action.map(NSStringFromSelector) ?? "") {
            menu.removeItem(item)
        }
        if !menu.items.contains(where: { $0.action == #selector(NSText.copy(_:)) }) {
            let copy = NSMenuItem(title:L10n.text("Copy"),action:#selector(NSText.copy(_:)),keyEquivalent:"")
            copy.target = view
            menu.insertItem(copy,at:0)
        }
        var index = (menu.items.firstIndex { $0.action == #selector(NSText.copy(_:)) } ?? 0) + 1
        if let memory, source == nil, let field = view as? SelectionTextView {
            let item = SelectionMenuItem(ccText("Remember selection…", "记住所选文字…"), id: "remember") {
                [weak field, weak window = field.window] in
                guard let field, let window, field.window === window,
                      field.actions?.memory?.fields === memory.fields, field.actions?.source == nil,
                      Self.excerpt(field) == excerpt, context?.active() != false else { return }
                memory.review(excerpt.text)
            }
            menu.insertItem(item, at: index)
            index += 1
        }
        for command in [SelectionCommand.lookup,.translate,.ask,.card,.note] {
            let request = SelectionRequest(excerpt,command:command,source:source,context:context)
            guard request.allowed else { continue }
            let item = SelectionMenuItem(command) { [weak view, weak window = view.window] in
                guard let view, let window, view.window === window, Self.excerpt(view) == excerpt, request.allowed else { return }
                present(request)
            }
            menu.insertItem(item,at:index)
            index += 1
        }
        return menu
    }
}
