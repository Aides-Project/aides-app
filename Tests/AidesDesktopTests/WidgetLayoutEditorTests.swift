import AidesCore
import Foundation
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct WidgetLayoutEditorTests {
    @Test func movementUsesTheFullFootprintAndStopsAtGridEdges() {
        var card = WidgetGridItem(id: "large", size: .large, position: .init(row: 1, column: 1))
        #expect(WidgetStep.up.target(card, columns: 4) == .init(row: 0, column: 1))
        #expect(WidgetStep.down.target(card, columns: 4) == .init(row: 2, column: 1))
        #expect(WidgetStep.left.target(card, columns: 4) == .init(row: 1, column: 0))
        #expect(WidgetStep.right.target(card, columns: 4) == .init(row: 1, column: 2))
        #expect(WidgetStep.right.target(card, columns: 3) == nil)
        card.position = .init(row: 0, column: 0)
        #expect(WidgetStep.up.target(card, columns: 2) == nil)
        #expect(WidgetStep.left.target(card, columns: 2) == nil)
        card.position = .init(row: WidgetGrid.maxRows - 2, column: 0)
        #expect(WidgetStep.down.target(card, columns: 2) == nil)
        card.position = .init(row: .max, column: .max)
        #expect(WidgetStep.down.target(card, columns: 2) == nil)
        card.position = .init(row: 1, column: 0)
        card.hidden = true
        #expect(WidgetStep.up.target(card, columns: 2) == nil)
    }

    @Test func movementRequiresTheExistingCommandOptionChord() {
        let chord: EventModifiers = [.command, .option]
        #expect(WidgetStep.shortcut(.upArrow, modifiers: chord) == .up)
        #expect(WidgetStep.shortcut(.downArrow, modifiers: chord) == .down)
        #expect(WidgetStep.shortcut(.leftArrow, modifiers: chord) == .left)
        #expect(WidgetStep.shortcut(.rightArrow, modifiers: chord) == .right)
        #expect(WidgetStep.shortcut(.upArrow, modifiers: []) == nil)
        #expect(WidgetStep.shortcut(.downArrow, modifiers: [.option]) == nil)
        #expect(WidgetStep.shortcut(.upArrow, modifiers: chord.union(.shift)) == nil)
        #expect(WidgetStep.shortcut(.leftArrow, modifiers: chord.union(.control)) == nil)
        #expect(WidgetStep.shortcut("z", modifiers: chord) == nil)
    }

    @Test func menuEditsRequireTheOriginalVisibleCardAndRevision() async throws {
        let workspace = UUID(), id = UUID().uuidString, inactive = UUID().uuidString
        let card = ComponentJSON.object([
            "id": .string(id), "generation": .string(UUID().uuidString), "version": .number(1),
            "size": .string("small"), "name": .string("Agenda"), "placeholder": .bool(false), "hidden": .bool(false),
            "row": .number(0), "column": .number(0)
        ])
        let other = card.updating("id", .string(inactive)).updating("column", .number(1)).updating("placeholder", .bool(true))
        var replacement = card
        var writes = 0
        let client = ComponentClient(area: UUID()) { payload in
            if payload["action"] != .string("catalog") { writes += 1 }
            return .object([
                "revision": .number(1), "workspaceID": .string(workspace.uuidString), "installations": .array([]),
                "widgetRevision": .number(3), "widgetGrid": .object([
                    "version": .number(2), "areaRevision": .number(1), "columns": .number(2),
                    "items": .array([replacement, other])
                ])
            ])
        }
        await client.refresh()
        let layout = client.widgetLayout
        let item = try #require(layout.grid?[id])
        let placeholder = try #require(layout.grid?[inactive])
        let frozen = WidgetLayoutCommands(layout: layout, item: item)
        let draft = WidgetNameDraft(commands: frozen, title: "Agenda")
        #expect(frozen.editable && frozen.target(.right) == .init(row: 0, column: 1))
        #expect(!frozen.move(.left) && !frozen.resize(.small))
        #expect(WidgetLayoutCommands(layout: layout, item: placeholder).editable)
        #expect(draft.canSave("  我的日历  ") && draft.canSave(""))
        #expect(!draft.canSave("  Agenda ") && !draft.canSave("会\n议"))
        #expect(!draft.canSave(String(repeating: "名", count: 81)))
        #expect(!draft.canSave(String(repeating: "👇🏽", count: 70)))
        replacement = card.updating("generation", .string(UUID().uuidString))
        await client.refresh(force: true)
        #expect(!draft.canSave("New") && !frozen.current)
        #expect(!frozen.hide() && !frozen.rename("New") && !frozen.move(.down) && !frozen.resize(.large))
        let current = WidgetLayoutCommands(layout: layout, item: item)
        #expect(current.move(.right))
        #expect(layout.grid?[id]?.position == .init(row: 0, column: 1))
        #expect(!current.hide() && !current.move(.down))
        client.invalidate()
        #expect(!current.editable && layout.grid == nil)
        await Task.yield()
        #expect(writes == 0)
    }

    @Test func legacyReadOnlyProjectionRespectsHiddenAndRestrictedPages() async throws {
        let area = UUID()
        func item(_ id: String) -> ComponentJSON {
            .object(["id": .string(id), "name": .string("Spending"), "installation": .string("local"),
                     "area": .string(area.uuidString), "kind": .string("widget"),
                     "enabled": .bool(true), "version": .number(6), "projects": .array([])])
        }
        let hidden = item("next").updating("widgetLayout", .object(["hidden": .bool(true)]))
        let allowed = [item("desk"), item("travel"), hidden]
        let unavailable = [item("project").updating("projects", .array([.string("scoped")])),
                           item("disabled").updating("enabled", .bool(false)),
                           item("stale").updating("connector", .string("not-authorized")),
                           item("other").updating("area", .string(UUID().uuidString))]
        var requests = [String]()
        let client = ComponentClient(area: area) { payload in
            requests.append(payload["action"]?.stringValue ?? "")
            return .object(["revision": .number(1), "widgetRevision": .number(2),
                            "installations": .array([]), "bindings": .array(allowed + unavailable)])
        }
        await client.refresh()
        let layout = client.widgetLayout
        let grid = try #require(layout.grid)
        #expect(grid.visible.map(\.id) == ["desk", "travel"])
        #expect(grid["next"]?.hidden == true && grid.items.count == 3)
        let card = try #require(grid["travel"])
        let actions = WidgetLayoutCommands(layout: layout, item: card)
        #expect(!actions.editable && !actions.hide() && !actions.resize(.large) && !actions.move(.down))
        await #expect(throws: CancellationError.self) { try await client.pageRequest("page", binding: hidden) }
        #expect(requests == ["catalog"])
        client.invalidate()
        #expect(client.destinations("widget").isEmpty && layout.grid == nil)
    }

    @Test func layoutRevisionAloneRefreshesTheCatalogWithoutRotatingAnActivePageLease() async {
        let area = UUID()
        var calls = 0
        let client = ComponentClient(area: area) { _ in
            calls += 1
            return .object(["revision": .number(6), "widgetRevision": .number(calls == 1 ? 1 : 2), "installations": .array([])])
        }
        await client.refresh()
        let original = client.epoch
        await client.refresh()
        #expect(client.widgetRevision == 2 && client.epoch == original)
    }
}
