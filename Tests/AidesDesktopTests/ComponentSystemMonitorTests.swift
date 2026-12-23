import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct ComponentSystemMonitorTests {
    @MainActor private final class Fixture {
        let area = UUID(), restart = UUID()
        let target = SystemSelection(device: UUID(), grant: UUID(), cloud: false)
        var profiles: [DeviceProfile] = []
        var visible = true
        var connected = true
        var enabled = true
        var revision = 1
        var revisionOfDependency = 2
        var mode = "view"
        var operation = "sample"
        var readOnly = true
        var source: ComponentJSON = .object(["id": .string("current"), "operation": .string("sample")])
        var extra = false
        var requests = [ComponentClient.Payload]()
        var result: ComponentJSON = .object(["status": .string("ok"), "data": .object([
            "items": .array([.object(["device": .string("paired"), "cpuStatus": .string("collecting")])])
        ])])
        var onRequest: (() -> Void)?

        init() {
            var device = DeviceProfile(target.device, alias: "Fixture", enabled: false)
            device.systemGrant = target.grant
            profiles = [device]
        }

        var page: ComponentJSON {
            .object(["title": .string("Fixture"), "layout": .array([.object(["type": .string("text")])]),
                     "dataSources": .array(extra ? [source, source.updating("id", .string("another"))] : [source])])
        }

        var binding: ComponentJSON {
            .object(["id": .string("view-id"), "installation": .string("package"), "area": .string(area.uuidString),
                     "kind": .string(mode), "entry": .string("panel"), "version": .number(3),
                     "connector": .string("selected"), "connectorVersion": .number(2), "enabled": .bool(true)])
        }

        var catalog: ComponentJSON {
            let connector = ComponentJSON.object(["id": .string("selected"), "kind": .string("connector"),
                "installation": .string("package"), "entry": .string("device"), "area": .string(area.uuidString),
                "version": .number(Double(revisionOfDependency)), "enabled": .bool(enabled),
                "operations": .array([.string("sample")]), "resources": .array([.string(target.selector)])])
            let sample = ComponentJSON.object(["id": .string(operation), "effects": .array([.string(readOnly ? "read" : "write")]),
                "resources": .array([.string("startup")]), "availability": .array([.string("view"), .string("widget")]), "execution": .object([
                "adapter": .string("host"), "capability": .string("system"), "version": .number(1), "action": .string("sample")])])
            let item = ComponentJSON.object(["id": .string("package"), "connectors": .object([
                "device": .object(["operations": .array([sample])])])])
            return .object(["revision": .number(Double(revision)), "bindings": .array([connector, binding]),
                            "installations": .array([item])])
        }

        lazy var client = ComponentClient(area: area) { [unowned self] body in
            switch body["action"] {
            case .string("catalog"): return self.catalog
            case .string("page"): return .object(["page": self.page])
            case .string("invoke"):
                self.requests.append(body)
                self.onRequest?()
                return self.result
            default: throw ServerError.invalidResponse
            }
        }

        var session: SystemMonitorSession? {
            SystemMonitorSession(client: client, binding: binding, profiles: profiles,
                                 visible: visible, connected: connected, restart: restart)
        }
    }

    @Test(arguments: ["view", "widget"])
    func visibleOnlyReadAndCadence(_ kind: String) async throws {
        let fixture = Fixture()
        fixture.mode = kind
        await fixture.client.refresh()
        let session = try #require(fixture.session)
        var delays = [Duration]()
        var shown = 0
        do {
            try await session.poll(client: fixture.client, binding: fixture.binding, current: { fixture.session == session },
                sleep: { interval in
                    delays.append(interval)
                    if delays.count == 2 { fixture.visible = false }
                }, display: { _, data in
                    #expect(data["current"] == fixture.result["data"])
                    shown += 1
                })
            Issue.record("Read loop outlived its visible session")
        } catch is CancellationError {}
        #expect(delays == Array(repeating: .seconds(kind == "widget" ? 15 : 5), count: 2))
        #expect(fixture.requests.count == 2 && shown == 2)
        #expect(fixture.session == nil)
        for body in fixture.requests {
            #expect(body["input"] == .object([:]) && body["readOnly"] == .bool(true))
            #expect(body["operation"] == .string("sample") && body["binding"] == .string("view-id"))
            #expect(body["version"] == .number(3) && body["source"] == .string("current"))
            #expect(body["device"] == nil && body["resources"] == nil)
        }
    }

    @Test func noRedirectOrLateSampleAfterGrantChange() async throws {
        let fixture = Fixture()
        await fixture.client.refresh()
        let session = try #require(fixture.session)
        fixture.onRequest = { [unowned fixture] in
            fixture.profiles[0].systemGrant = UUID()
            var substitute = DeviceProfile(UUID(), alias: "Fixture", enabled: true)
            substitute.systemGrant = fixture.target.grant
            fixture.profiles.append(substitute)
        }
        await #expect(throws: CancellationError.self) {
            try await session.poll(client: fixture.client, binding: fixture.binding, current: { fixture.session == session },
                sleep: { _ in throw ServerError.invalidResponse }, display: { _,_ in Issue.record("Stale sample") })
        }
        #expect(fixture.requests.count == 1 && fixture.session == nil)
    }

    @Test func disabledOrRetargetedConnectorAndDisconnectionStopPolling() async {
        let fixture = Fixture()
        for state in ["disabled", "replaced", "permission", "effect", "offline", "hidden", "normal"] {
            fixture.enabled = state != "disabled"
            fixture.revisionOfDependency = state == "replaced" ? 3 : 2
            fixture.operation = state == "permission" ? "other" : "sample"
            fixture.readOnly = state != "effect"
            fixture.connected = state != "offline"
            fixture.visible = state != "hidden"
            fixture.revision += 1
            await fixture.client.refresh(force: true)
            #expect((fixture.session != nil) == (state == "normal"))
        }
        #expect(fixture.requests.isEmpty)
    }

    @Test func neverPollUnrelatedOperationsOrRetryErrors() async throws {
        for test in ["multiple", "operation", "input", "denied", "unknown", "invalid"] {
            let fixture = Fixture()
            switch test {
            case "multiple": fixture.extra = true
            case "operation": fixture.source = fixture.source.updating("operation", .string("other"))
            case "input": fixture.source = fixture.source.updating("input", .object(["device": .string("other")]))
            case "denied", "unknown": fixture.result = fixture.result.updating("status", .string(test))
            default: fixture.result = fixture.result.updating("data", .object([:]))
            }
            await fixture.client.refresh()
            let session = try #require(fixture.session)
            await #expect(throws: (any Error).self) {
                try await session.poll(client: fixture.client, binding: fixture.binding, current: { fixture.session == session },
                    sleep: { _ in Issue.record("Retry after failure"); throw CancellationError() },
                    display: { _,_ in Issue.record("Displayed unverified sample") })
            }
            #expect(fixture.requests.count == (["denied","unknown","invalid"].contains(test) ? 1 : 0))
        }
    }
}

#if DEBUG
import AppKit
import SwiftUI

extension ComponentSystemMonitorTests {
    /// Never order a window onto the user's desktop. Exercise the actual
    /// notification and SwiftUI scroll callback with controlled occlusion.
    private final class Window: NSWindow {
        var exposed = false {
            didSet {
                NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: self)
            }
        }
        override var isVisible: Bool { exposed }
        override var occlusionState: NSWindow.OcclusionState { exposed ? [.visible] : [] }
    }

    @MainActor @Observable fileprivate final class Position {
        var offset: CGFloat = 0
    }

    private struct ScrollFixture: View {
        let position: Position
        let monitor: ComponentSystemMonitor
        var body: some View {
            ScrollView {
                VStack {
                    Color.clear.frame(height: position.offset)
                    monitor
                }
            }.frame(width: 340, height: 240)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_MONITOR_EVIDENCE"] != nil))
    func nativeViewportStopsReadsEvenIfTheWindowStaysVisible() async throws {
        let fixture = Fixture()
        await fixture.client.refresh()
        let workspace = Workspace(preview: true)
        workspace.files.board.profiles = fixture.profiles
        let window = Window(contentRect: NSRect(x: 0, y: 0, width: 340, height: 240),
                            styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let position = Position()
        let monitor = ComponentSystemMonitor(workspace: workspace, client: fixture.client, binding: fixture.binding,
                                             alias: "Monitor", navigate: { _ in false })
        let view = NSHostingView(rootView: ScrollFixture(position: position, monitor: monitor))
        window.contentView = view
        window.exposed = true
        func move(_ offset: CGFloat, expected: Int? = nil) async throws {
            position.offset = offset
            view.layoutSubtreeIfNeeded()
            // Other offscreen snapshot suites may occupy the main actor during first layout.
            for _ in 0..<60 {
                try await Task.sleep(for: .milliseconds(50))
                if let expected, fixture.requests.count >= expected { return }
                if expected == nil { return }
            }
        }
        try await move(0, expected: 1)
        try #require(fixture.requests.count == 1)
        try await move(800)
        try await Task.sleep(for: .seconds(5))
        #expect(fixture.requests.count == 1)
        try await move(0, expected: 2)
        #expect(fixture.requests.count == 2)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_MONITOR_EVIDENCE"] != nil))
    func nativeVisibilityLifecycle() async throws {
        let fixture = Fixture()
        await fixture.client.refresh()
        let widget = Fixture()
        widget.mode = "widget"
        await widget.client.refresh()
        let workspace = Workspace(preview: true)
        workspace.files.board.profiles = fixture.profiles + widget.profiles
        let size = NSRect(x: 0, y: 0, width: 390, height: 420)
        let window = Window(contentRect: size, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let panel = ComponentSystemMonitor(workspace: workspace, client: fixture.client, binding: fixture.binding,
                                           alias: "Monitor", navigate: { _ in false })
        let card = ComponentSystemMonitor(workspace: workspace, client: widget.client, binding: widget.binding,
                                          alias: "Widget", navigate: { _ in false })
        let view = NSHostingView(rootView: ScrollView { panel; card }.frame(width: size.width, height: size.height))
        window.contentView = view
        func settle(expected: (Int, Int)? = nil) async throws {
            view.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(400))
            if let (pages, cards) = expected {
                for _ in 0..<60 {
                    if fixture.requests.count >= pages && widget.requests.count >= cards { return }
                    try await Task.sleep(for: .milliseconds(50))
                }
            }
        }
        func observe(_ state: String, seconds: Int) async throws {
            let start = clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)
            let counts = (fixture.requests.count, widget.requests.count)
            try await Task.sleep(for: .seconds(seconds))
            let cpu = (clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID) - start) / 1_000
            print("SystemMonitor", state, "s", seconds, "CPU µs", cpu, "view", fixture.requests.count - counts.0,
                  "widget", widget.requests.count - counts.1)
        }
        try await settle()
        #expect(fixture.requests.isEmpty && widget.requests.isEmpty)
        window.exposed = true
        try await settle(expected: (1, 1))
        try #require(fixture.requests.count == 1 && widget.requests.count == 1)
        try await observe("visible", seconds: 16)
        #expect(fixture.requests.count == 4 && widget.requests.count == 2)
        window.exposed = false
        try await settle()
        try await observe("covered", seconds: 16)
        #expect(fixture.requests.count == 4 && widget.requests.count == 2)
        for index in workspace.files.board.profiles.indices {
            workspace.files.board.profiles[index].lastSeen = .now
        }
        window.exposed = true
        try await settle(expected: (5, 3))
        #expect(fixture.requests.count == 5 && widget.requests.count == 3)
        workspace.files.board.profiles = []
        try await settle()
        try await observe("revoked", seconds: 16)
        #expect(fixture.requests.count == 5 && widget.requests.count == 3)
    }
}
#endif
