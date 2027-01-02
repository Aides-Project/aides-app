import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

/// Hidden NSWindow with native SwiftUI gestures, the real layout queue and
/// synthetic catalog transport. No process-wide cursor or real workspace.
@MainActor
@Suite(.serialized)
struct WidgetGridWindowTests {
    @MainActor private final class Host {
        let workspace = UUID(), area = UUID()
        var items: [ComponentJSON] = (0..<24).map { i in
            let binding = UUID().uuidString
            return .object([
                "id": .string(binding + ":small"), "binding": .string(binding), "generation": .string(UUID().uuidString),
                "version": .number(1), "placeholder": .bool(false),
                "name": .string(""), "size": .string("small"), "hidden": .bool(false),
                "order": .number(Double(i)), "row": .number(Double(i / 4)), "column": .number(Double(i % 4))
            ])
        }
        var writes = 0
        var appearances = [String: Int]()
        var outlines = Set<String>()
        var clicks = 0

        func respond(_ fields: ComponentClient.Payload) throws -> ComponentJSON {
            switch fields["action"] {
            case .string("catalog"):
                return .object([
                    "workspaceID": .string(workspace.uuidString), "revision": .number(1),
                    "installations": .array([]), "widgetRevision": .number(Double(writes + 1)),
                    "widgetGrid": .object([
                        "version": .number(3), "areaRevision": .number(Double(writes + 1)),
                        "columns": .number(4), "items": .array(items)
                    ])
                ])
            case .string("widgetLayout"):
                let request = try #require(fields["items"]?.arrayValue)
                items = request.enumerated().map { index, value in
                    value.updating("name", .string("")).updating("order", .number(Double(index))).updating("placeholder", .bool(false))
                }
                writes += 1
                return .object([
                    "area": .string(area.uuidString), "requestID": fields["requestID"] ?? .null,
                    "areaRevision": .number(Double(writes + 1)), "widgetRevision": .number(Double(writes + 1))
                ])
            default:
                throw URLError(.unsupportedURL)
            }
        }
    }

    private struct Fixture: View {
        let layout: WidgetLayoutQueue
        let host: Host
        let denied: String

        var body: some View {
            if let grid = layout.grid {
                WidgetGridViewport(layout: layout, grid: grid, geometry: .init(width: 784),
                                   title: { id in host.outlines.insert(id); return "Agenda" },
                                   canMove: { $0 != denied }) { item in
                    VStack(spacing: 0) {
                        Button { host.clicks += 1 } label: {
                            Text("Open").frame(width: 100, height: 40).contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        Text("Agenda").frame(width: 100, height: 40)
                        Text("Select").textSelection(.enabled).frame(width: 100, height: 40)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(.gray)
                    .contextMenu { Button("Example") {} }
                    .onAppear { host.appearances[item.id, default: 0] += 1 }
                }
                .frame(width: 784, height: 384)
                .allowsWindowActivationEvents()
            }
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_WIDGET_DRAG"] == "1"))
    func nativeEventsPreviewCancelScrollAndCommit() async throws {
        _ = NSApplication.shared
        let host = Host()
        let client = ComponentClient(area: host.area) { try host.respond($0) }
        await client.refresh(force: true)
        let layout = client.widgetLayout
        let initial = try #require(layout.grid)
        let id = try #require(initial.visible.first?.id)
        let denied = initial.visible[2].id
        let view = NSHostingView(rootView: Fixture(layout: layout, host: host, denied: denied))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: view.fittingSize),
                              styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.contentView = view
        window.orderBack(nil)
        defer { window.close(); client.invalidate() }
        try await Task.sleep(for: .milliseconds(250))
        view.layoutSubtreeIfNeeded()
        #expect(host.appearances.count == 12)
        var eventNumber = 0
        @MainActor func send(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat) async throws {
            if type == .leftMouseDown { eventNumber += 1 }
            let event = try #require(NSEvent.mouseEvent(
                with: type, location: CGPoint(x: x, y: 384 - y), modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: eventNumber, clickCount: 1, pressure: 1))
            window.sendEvent(event)
            try await Task.sleep(for: .milliseconds(50))
        }
        try await send(.leftMouseDown, 92, 52)
        try await send(.leftMouseUp, 92, 52)
        #expect(host.clicks == 1)
        for (x, y, destination) in [(492, 92, 292),
                                    (92, 92, 95), (92, 92, 820)] {
            try await send(.leftMouseDown, CGFloat(x), CGFloat(y))
            try await send(.leftMouseDragged, CGFloat(destination), CGFloat(y))
            try await send(.leftMouseUp, CGFloat(destination), CGFloat(y))
            #expect(host.writes == 0)
        }
        for scenario in ["escape", "resign", "revision", "return"] {
            try await send(.leftMouseDown, 92, 92)
            try await send(.leftMouseDragged, 292, 92)
            #expect(host.writes == 0 && layout.grid == initial)
            switch scenario {
            case "escape":
                let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, characters: "\u{1B}", charactersIgnoringModifiers: "\u{1B}", isARepeat: false, keyCode: 53))
                NSApp.sendEvent(event)
            case "resign":
                NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
            case "revision":
                layout.setColumns(3)
                layout.setColumns(4)
            default:
                try await send(.leftMouseDragged, 92, 92)
            }
            try await send(.leftMouseUp, scenario == "return" ? 92 : 292, 92)
            #expect(host.writes == 0 && layout.grid == initial)
        }

        try await send(.leftMouseDown, 92, 92)
        try await send(.leftMouseDragged, 292, 92)
        #expect(host.writes == 0 && layout.grid == initial)
        try await send(.leftMouseUp, 292, 92)
        let expected = try initial.moving(id, to: .init(row: 0, column: 1))
        #expect(host.writes == 1 && layout.grid == expected)
        try await Task.sleep(for: .milliseconds(250))
        // A real drag beginning on the button must move it without firing.
        try await send(.leftMouseDown, 292, 52)
        try await send(.leftMouseDragged, 92, 52)
        try await send(.leftMouseUp, 92, 52)
        #expect(host.clicks == 1)
        try await Task.sleep(for: .milliseconds(250))
        #expect(host.writes == 2 && layout.grid == initial)

        let beforeScroll = host.appearances
        host.outlines.removeAll()
        try await send(.leftMouseDown, 92, 92)
        try await send(.leftMouseDragged, 292, 382)
        try await Task.sleep(for: .seconds(2))
        #expect(host.writes == 2)
        #expect(host.appearances == beforeScroll)
        let last = try #require(initial.visible.last?.id)
        #expect(host.outlines.contains(last))
        try await send(.leftMouseUp, 292, 382)
        try await Task.sleep(for: .milliseconds(250))
        #expect(host.appearances[last] == 1)
        #expect(host.writes == 3)
        #expect(layout.grid?[id]?.position == .init(row: 6, column: 1))
    }
}
