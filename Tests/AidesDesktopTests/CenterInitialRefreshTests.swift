#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct CenterInitialRefreshTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_COMPONENT_REFRESH"] == "1"))
    func newGenerationWhileFirstNoticesArePendingRereadsTheCatalog() async throws {
        _ = NSApplication.shared
        let workspace = Workspace(preview: true)
        let device = UUID(), id = UUID(), installation = UUID()
        workspace.deviceID = device
        let updates = DesktopUpdates()
        var pending: CheckedContinuation<Void, Never>?
        var firstWasCancelled = false
        var catalogs = 0, histories = 0
        let client = ComponentClient(area: nil) { input in
            var fields: ComponentClient.Payload = [
                "revision": .number(7), "workspaceID": .string(id.uuidString),
                "deviceID": .string(device.uuidString), "backgroundUpdates": .bool(true)
            ]
            switch input["action"]?.stringValue {
            case "catalog":
                catalogs += 1
                fields["installations"] = .array([.object([
                    "id": .string(installation.uuidString), "official": .bool(true), "source": .string("github"),
                    "manifest": .object(["id": .string("calendar"), "name": .string("Calendar")])
                ])])
            case "index":
                fields["entries"] = .array([])
                fields["registryVersion"] = .number(2)
                fields["catalogRevision"] = .number(1)
                fields["cached"] = .bool(false)
            case "revision": break
            case "updates":
                try #require(input["cachedOnly"] == .bool(true))
                histories += 1
                if histories == 1 {
                    await withCheckedContinuation { pending = $0 }
                    firstWasCancelled = Task.isCancelled
                    fields["updates"] = .array([])
                } else {
                    fields["updates"] = .array([.object(["installation": .string(installation.uuidString)])])
                }
            default: throw ServerError.invalidResponse
            }
            return .object(fields)
        }
        let model = CenterModel(workspace: workspace, client: client, media: CenterMedia(useSeed: false))
        model.start(on: .all)
        let root = WorkspaceComponents(workspace: workspace, review: .constant(nil), model: model)
            .environment(updates).frame(width: 900, height: 680)
        let view = NSHostingView(rootView: root)
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 900, height: 680),
                            styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.alphaValue = 0
        panel.ignoresMouseEvents = true
        panel.contentView = view
        defer { pending?.resume(); panel.close() }
        panel.orderBack(nil)
        func waitFor(_ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while !condition(), ContinuousClock.now < deadline {
                view.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(25))
            }
            try #require(condition())
        }
        try await waitFor { pending != nil && model.catalog != nil && !model.loading }
        try #require(catalogs == 1 && model.notices.isEmpty)
        // The same generation change as closing a review or switching language,
        // without presenting an installer or changing any user preferences.
        let stamp = updates.noticeStamp
        updates.check(currentHost: { ComponentUpdateHost.current(workspace) },
                      client: ComponentClient(area: nil) { _ in .object([:]) }, application: {})
        try await waitFor { updates.noticeStamp != stamp && model.notices.count == 1 }
        pending?.resume()
        pending = nil
        try await waitFor { firstWasCancelled }
        #expect(catalogs == 2 && histories == 2)
        #expect(model.notices.first?.text("installation") == installation.uuidString)
        #expect(model.page == .all && model.failure == nil)
    }
}
#endif
