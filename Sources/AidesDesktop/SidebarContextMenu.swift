import AppKit
import SwiftUI

struct SidebarContextMenu: NSViewRepresentable {
    struct Item {
        let title: String
        let symbol: String
        let action: (() -> Void)?
    }

    struct Scope: Equatable {
        let lease: WorkspaceRouteLease?
        let area: UUID?
    }

    let items: [Item]
    let scope: Scope

    func makeNSView(context: Context) -> MenuTarget { MenuTarget() }

    func updateNSView(_ view: MenuTarget, context: Context) {
        view.scope = scope
        view.items = context.environment.isEnabled ? items : []
    }

    final class MenuTarget: NSView {
        var scope: Scope?
        var items: [Item] = []
        private var tracking: Scope?

        override var mouseDownCanMoveWindow: Bool { false }

        override func rightMouseDown(with event: NSEvent) {
            // Begin menu tracking on release so the first right click leaves it open.
        }

        override func rightMouseUp(with event: NSEvent) {
            let point = convert(event.locationInWindow, from: nil)
            guard bounds.contains(point), let window, event.window === window, let scope, !items.isEmpty else { return }
            let focus = ManagementFocus()
            focus.capture(in: window)
            tracking = scope
            defer { tracking = nil }

            let menu = NSMenu()
            menu.autoenablesItems = false
            menu.minimumWidth = 200
            for (index, entry) in items.enumerated() {
                let item = NSMenuItem(title: entry.title, action: #selector(activate(_:)), keyEquivalent: "")
                item.image = NSImage(systemSymbolName: entry.symbol, accessibilityDescription: nil)
                item.identifier = .init(entry.symbol)
                item.target = self
                item.tag = index
                item.isEnabled = entry.action != nil
                menu.addItem(item)
            }
            // AppKit constrains the menu to the screen containing the click.
            let chosen = menu.popUp(positioning: nil, at: NSPoint(x: point.x + 4, y: point.y), in: self)
            if !chosen, window.isKeyWindow, self.window === window, self.scope == scope {
                focus.restore(in: window)
            }
        }

        func matches(_ item: NSMenuItem, in original: Scope) -> Bool {
            guard original == scope, item.isEnabled, items.indices.contains(item.tag) else { return false }
            let current = items[item.tag]
            return current.title == item.title && current.symbol == item.identifier?.rawValue && current.action != nil
        }

        @objc private func activate(_ item: NSMenuItem) {
            guard let tracking, window != nil, matches(item, in: tracking) else { return }
            self.tracking = nil
            items[item.tag].action?()
        }
    }
}
