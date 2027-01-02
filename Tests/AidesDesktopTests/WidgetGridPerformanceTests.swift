#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

/// Opt in on a Mac with a visible display. Point AIDES_WIDGET_PERF_ROOT at
/// isolated component checkouts. Run alone to avoid sharing main-thread CPU
/// and memory counters with other suites. Events never leave this test panel.
@MainActor
struct WidgetGridPerformanceTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_WIDGET_PERF_ROOT"] != nil))
    func sustainedMixedWidgetDrag() async throws {
        let root = try #require(ProcessInfo.processInfo.environment["AIDES_WIDGET_PERF_ROOT"])
        _ = NSApplication.shared
        let screen = try #require(NSScreen.main)
        let widgets = try samples(at: URL(fileURLWithPath: root))
        let rates = [60, 120].filter { $0 <= screen.maximumFramesPerSecond }
        try #require(!rates.isEmpty)
        for rate in rates {
            for count in [12, 48, 96] {
                try await measure(screen: screen, samples: widgets, count: count, rate: rate)
            }
        }
    }

    private func samples(at root: URL) throws -> [WidgetFaceModel] {
        let examples = [
            "flashcards/due", "calendar/agenda", "finance/balance",
            "bookmarks/inbox", "books/current", "art/met",
            "tasks/due", "weather/current", "system-monitor/summary",
            "time-tracker/current", "rss/unread", "airtable/snapshot"
        ]
        return try examples.enumerated().map { index, key in
            let paths = key.split(separator: "/")
            let path = root.appending(path: "comp-\(paths[0])/component/widgets/\(paths[1]).json")
            let size = WidgetGridSize.allCases[index % 3]
            let fixture = try ComponentPreview.Fixture(arguments: [
                "--component-preview", path.path, "--state", "normal",
                "--widget-size", size.rawValue, "--component-language", index.isMultiple(of: 2) ? "en" : "zh-Hans"
            ])
            let model = try #require(fixture.widget)
            try #require(model.state == .normal && model.size == size)
            return model
        }
    }

    @MainActor private final class Session {
        let workspace = UUID(), area = UUID()
        var items = [ComponentJSON]()
        var models = [String: WidgetFaceModel]()
        var requests = [String]()
        var mounted = Set<String>(), visited = Set<String>()
        var titles = Set<String>()
        var maxMounted = 0
        var mounts = 0

        init(samples: [WidgetFaceModel], count: Int) {
            for i in 0..<count {
                let id = UUID().uuidString
                let model = samples[i % samples.count]
                models[id + ":" + model.size.rawValue] = model
                items.append(.object([
                    "id": .string(id + ":" + model.size.rawValue), "binding": .string(id), "generation": .string(UUID().uuidString),
                    "version": .number(1), "placeholder": .bool(false),
                    "name": .string(""), "size": .string(model.size.rawValue), "hidden": .bool(false),
                    "order": .number(Double(i))
                ]))
            }
        }

        func respond(_ fields: ComponentClient.Payload) throws -> ComponentJSON {
            let action = fields["action"]?.stringValue ?? ""
            requests.append(action)
            let revision = ComponentJSON.number(requests.contains("widgetLayout") ? 2 : 1)
            switch action {
            case "catalog":
                return .object([
                    "workspaceID": .string(workspace.uuidString), "revision": .number(1),
                    "installations": .array([]), "widgetRevision": revision,
                    "widgetGrid": .object([
                        "version": .number(3), "areaRevision": revision,
                        "columns": .number(4), "items": .array(items)
                    ])
                ])
            case "widgetLayout":
                let request = try #require(fields["items"]?.arrayValue)
                items = request.enumerated().map { index, value in
                    value.updating("name", .string("")).updating("order", .number(Double(index))).updating("placeholder", .bool(false))
                }
                return .object([
                    "area": .string(area.uuidString), "requestID": fields["requestID"] ?? .null,
                    "areaRevision": revision, "widgetRevision": revision
                ])
            default:
                throw URLError(.unsupportedURL)
            }
        }
    }

    private struct Dashboard: View {
        let layout: WidgetLayoutQueue
        let session: Session

        var body: some View {
            if let grid = layout.grid {
                WidgetGridViewport(layout: layout, grid: grid, geometry: .init(width: 784),
                                   title: { id in
                                       session.titles.insert(id)
                                       return session.models[id]?.title ?? ""
                                   }) { item in
                    if let model = session.models[item.id] {
                        WidgetFace(model: model)
                            .onAppear {
                                session.mounted.insert(item.id)
                                session.visited.insert(item.id)
                                session.mounts += 1
                                session.maxMounted = max(session.maxMounted, session.mounted.count)
                            }
                            .onDisappear { session.mounted.remove(item.id) }
                    }
                }
                .frame(width: 784, height: 384)
                .allowsWindowActivationEvents()
            }
        }
    }

    // A synthetic down must not claim keyboard focus from the user. Losing
    // that focus between events would correctly cancel the production drag.
    private final class Panel: NSPanel {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
    }

    @MainActor private final class Driver: NSObject {
        let window: NSWindow
        let cycle: Double
        var start = 0.0
        var callbacks = [Double]()
        var cpu = [Double]()
        var rss = [UInt64]()
        var occluded = 0
        var failedEvent = false
        var lostFocus = false

        @objc func interrupted(_ notification: Notification) { lostFocus = true }

        init(window: NSWindow, rows: Int) {
            self.window = window
            self.cycle = Double(rows) * 200 / 660
        }

        func send(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat) {
            guard let event = NSEvent.mouseEvent(
                with: type, location: .init(x: x, y: 384 - y), modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1) else {
                failedEvent = true
                return
            }
            window.sendEvent(event)
        }

        @objc func frame() {
            let now = CACurrentMediaTime()
            let elapsed = now - start
            callbacks.append(now)
            cpu.append(Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) / 1e9)
            if !window.occlusionState.contains(.visible) { occluded += 1 }
            if callbacks.count % 10 == 1 {
                var info = mach_task_basic_info()
                var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / MemoryLayout<integer_t>.size)
                let result = withUnsafeMutablePointer(to: &info) {
                    $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                        task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
                    }
                }
                if result == KERN_SUCCESS { rss.append(info.resident_size) }
            }
            // Repeatedly sweep across neighbours, holding each edge for long
            // enough to traverse the document. Never set a scroll offset here.
            let x = 392 + 300 * sin(elapsed * 2.3)
            let y = 192 + 191 * tanh(12 * sin(elapsed * .pi / cycle))
            send(.leftMouseDragged, x, y)
        }

        func report() throws -> String {
            try #require(callbacks.count > 2 && !rss.isEmpty && !failedEvent)
            func deltas(_ times: [Double]) -> [Double] {
                zip(times.dropFirst(), times).map { ($0 - $1) * 1000 }
            }
            func stats(_ intervals: [Double]) -> String {
                let sorted = intervals.sorted()
                func percentile(_ p: Double) -> Double { sorted[Int(ceil(p * Double(sorted.count))) - 1] }
                return String(format: "%.3f/%.3f/%.3f/%.3f", percentile(0.5), percentile(0.95), percentile(0.99), percentile(1))
            }
            let frames = deltas(callbacks)
            let cpuMS = deltas(cpu)
            let half = frames.count / 2
            let elapsed = frames.reduce(0, +) / 1000
            try #require(elapsed >= 30)
            let peak = try #require(rss.max())
            return "callbacks=\(callbacks.count) seconds=\(elapsed) occluded=\(occluded) " +
                "frameMS=\(stats(frames)) firstHalf=\(stats(Array(frames.prefix(half)))) " +
                "secondHalf=\(stats(Array(frames.dropFirst(half)))) mainMS=\(stats(cpuMS)) " +
                "mainTotalMS=\(cpuMS.reduce(0, +)) peakRSS=\(peak)"
        }
    }

    private func measure(screen: NSScreen, samples: [WidgetFaceModel], count: Int, rate: Int) async throws {
        let session = Session(samples: samples, count: count)
        let client = ComponentClient(area: session.area) { try session.respond($0) }
        await client.refresh(force: true)
        let layout = client.widgetLayout
        let initial = try #require(layout.grid)
        let root = Dashboard(layout: layout, session: session).desktopColors()
        let panel = Panel(contentRect: NSRect(x: 0, y: 0, width: 784, height: 384),
                            styleMask: [.nonactivatingPanel, .titled], backing: .buffered, defer: false, screen: screen)
        panel.title = "Widget drag test · \(count) · \(rate) Hz"
        panel.isReleasedWhenClosed = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.contentView = NSHostingView(rootView: root)
        panel.center()
        panel.orderFrontRegardless()
        defer { panel.close(); client.invalidate() }
        try await Task.sleep(for: .milliseconds(500))
        let initialCards = session.mounted
        let initialMounted = initialCards.count
        let initialMounts = session.mounts
        try #require(initialMounted > 0 && initialMounted < count && session.requests == ["catalog"])
        let driver = Driver(window: panel, rows: initial.rows)
        let notifications = NotificationCenter.default
        notifications.addObserver(driver, selector: #selector(Driver.interrupted),
                                  name: NSWindow.didResignKeyNotification, object: panel)
        notifications.addObserver(driver, selector: #selector(Driver.interrupted),
                                  name: NSApplication.didResignActiveNotification, object: nil)
        defer { notifications.removeObserver(driver) }
        let link = panel.displayLink(target: driver, selector: #selector(Driver.frame))
        defer { link.invalidate() }
        link.preferredFrameRateRange = .init(minimum: Float(rate), maximum: Float(rate), preferred: Float(rate))
        driver.send(.leftMouseDown, 92, 92)
        try await Task.sleep(for: .milliseconds(30))
        driver.start = CACurrentMediaTime()
        link.add(to: .main, forMode: .common)
        try await Task.sleep(for: .milliseconds(30_300))
        link.invalidate()
        let report = try driver.report()
        let during = session.requests.count - 1
        try #require(during == 0 && layout.grid == initial)
        driver.send(.leftMouseDragged, 492, 292)
        try await Task.sleep(for: .milliseconds(100))
        try #require(session.requests == ["catalog"])
        // Sample before release. It is legitimate to mount real panels at
        // the new scroll position immediately after the drag has ended.
        let previewed = session.titles.union(initialCards).count
        let dragMounts = session.mounts - initialMounts
        let newPanels = session.visited.subtracting(initialCards).count
        driver.send(.leftMouseUp, 492, 292)
        let interrupted = driver.lostFocus
        try await Task.sleep(for: .milliseconds(500))
        print("WidgetGridPerformance count=\(count) rate=\(rate) screenMax=\(screen.maximumFramesPerSecond)",
              report, "focusLost=\(interrupted) initial=\(initialMounted) maxMounted=\(session.maxMounted) mounts=\(session.mounts)",
              "previewed=\(previewed) newPanels=\(newPanels) dragMounts=\(dragMounts)",
              "visited=\(session.visited.count) duringRequests=\(during) actions=\(session.requests)")
        if interrupted {
            try #require(session.requests == ["catalog"] && layout.grid == initial)
            Issue.record("Focus loss cancelled the drag. Repeat with an uninterrupted desktop session.")
            return
        }
        try #require(previewed > initialMounted && previewed >= count * 3 / 4)
        try #require(dragMounts == 0 && newPanels == 0 && session.maxMounted <= 20)
        try #require(session.requests == ["catalog", "widgetLayout", "catalog"])
        try #require(!layout.busy && layout.grid != initial)
    }
}
#endif
