import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
private final class RefreshHost {
    let workspace = Workspace(preview: true)
    let id = UUID(), device = UUID()
    var revision = 7
    var rows = [ComponentJSON]()
    var reads = [String]()
    var pending: CheckedContinuation<Void, Never>?

    init() { workspace.deviceID = device }

    func client() -> ComponentClient {
        ComponentClient(area: nil) { [self] input in
            let action = try #require(input["action"]?.stringValue)
            reads.append(action)
            var fields: ComponentClient.Payload = [
                "revision": .number(Double(revision)), "workspaceID": .string(id.uuidString),
                "deviceID": .string(device.uuidString), "componentRetirementVersion": .number(1), "backgroundUpdates": .bool(true)
            ]
            switch action {
            case "catalog":
                fields["installations"] = .array(rows)
                fields["memberships"] = .bool(true)
            case "index":
                fields["entries"] = .array([])
                fields["registryVersion"] = .number(2)
                fields["catalogRevision"] = .number(1)
                fields["cached"] = .bool(false)
            case "revision": break
            case "updates":
                if input["cachedOnly"] == .bool(true) {
                    fields["updates"] = .array([])
                    break
                }
                try #require(input["fresh"] == .bool(true))
                await withCheckedContinuation { pending = $0 }
                throw URLError(.timedOut)
            case "install":
                try #require(input["revision"] == fields["revision"])
                rows.append(.object(["id": .string(UUID().uuidString), "memberAreas": .array([]),
                    "manifest": .object(["id": .string("calendar"), "name": .string("Calendar")])]))
                revision += 1
            default: throw ServerError.invalidResponse
            }
            return .object(fields)
        }
    }
}

@MainActor
struct ComponentRefreshTests {
    @Test func idleChecksLatestRevisionAndReconnectionEvenWhenTheCursorRollsBack() async {
        let host = RefreshHost(), client = host.client()
        let workspace = host.workspace
        func key(_ blocked: Bool = false, foreground: Int = 0) -> ComponentRefreshKey {
            .init(workspace: workspace, client: client, blocked: blocked, foreground: foreground)
        }
        workspace.state.revision = 5
        let before = key(), waiting = key(true)
        workspace.state.revision = 8
        #expect(key(true, foreground: 2) == waiting)
        #expect(key() != before && key() != waiting && !key().blocked)
        #expect(key(foreground: 1) != key())
        let connected = key()
        workspace.connectionError = "Synthetic interruption"
        #expect(key().blocked)
        workspace.connectionError = nil
        workspace.state.revision = 2
        #expect(!key().blocked && key() != connected)
        #expect(key() != ComponentRefreshKey(workspace: workspace, client: host.client()))
        let model = CenterModel(workspace: workspace, client: client)
        await model.load()
        host.reads = []
        await model.load(ifChanged: true)
        #expect(host.reads == ["revision"])
    }

    @Test func failedEditReadsOnceBeforeReleasingBusyAndNeverReplays() async throws {
        var calls = [String]()
        var revision = 5
        let workspace = Workspace(preview: true)
        var observer: (() -> Bool)?
        let client = ComponentClient(area: UUID()) { input in
            let action = try #require(input["action"]?.stringValue)
            calls.append(action)
            if action == "bind" {
                revision += 1
                throw URLError(.networkConnectionLost)
            }
            if revision == 6 { #expect(observer?() == true) }
            return .object(["revision": .number(Double(revision)), "installations": .array([])])
        }
        observer = { [weak client] in ComponentRefreshKey(workspace: workspace, client: client).blocked }
        await client.refresh()
        await #expect(throws: URLError.self) { try await client.change("bind", [:], at: 5) }
        #expect(calls == ["catalog", "bind", "catalog"])
        #expect(client.revision == 6 && !client.busy)
        await #expect(throws: ServerError.self) { try await client.change("bind", [:], at: 5) }
        #expect(calls == ["catalog", "bind", "catalog"])
    }

    @Test func lateCatalogCannotOverwriteANewerReadOrRestoreAnInvalidatedScope() async {
        var pending: CheckedContinuation<Void, Never>?
        var count = 0
        let client = ComponentClient(area: UUID()) { _ in
            count += 1
            let stamp = count
            if stamp != 2 { await withCheckedContinuation { pending = $0 } }
            return .object(["revision": .number(Double(stamp)), "installations": .array([])])
        }
        let first = Task { await client.refresh(force: true) }
        while pending == nil { await Task.yield() }
        await client.refresh(force: true)
        pending?.resume()
        pending = nil
        await first.value
        #expect(client.revision == 2 && client.message == nil)
        let oldScope = Task { await client.refresh(force: true) }
        while pending == nil { await Task.yield() }
        client.invalidate()
        pending?.resume()
        await oldScope.value
        #expect(client.catalog == nil && client.message == nil)
    }

    @Test func layoutOnlyChangesReorderWidgetsWithoutRebindingTheConnector() async throws {
        let area = UUID()
        @MainActor final class Layout { var revision = 1 }
        let state = Layout()
        let connector = ComponentJSON.object([
            "id": .string("source"), "kind": .string("connector"), "enabled": .bool(true),
            "area": .string(area.uuidString), "version": .number(9), "installation": .string("calendar")
        ])
        func widget(_ id: String, order: Int) -> ComponentJSON {
            .object(["id": .string(id), "kind": .string("widget"), "enabled": .bool(true),
                     "area": .string(area.uuidString), "version": .number(2),
                     "installation": .string("calendar"), "connector": .string("source"),
                     "connectorVersion": .number(9),
                     "widgetLayout": .object(["order": .number(Double(order)), "hidden": .bool(false)])])
        }
        let client = ComponentClient(area: area) { _ in
            let layout = state.revision
            let first = widget("first", order: layout), second = widget("second", order: 3 - layout)
            return .object(["revision": .number(3), "widgetRevision": .number(Double(layout)),
                            "installations": .array([]), "bindings": .array([connector, first, second,
                                widget("stale", order: 0).updating("connectorVersion", .number(8)),
                                widget("other", order: 0).updating("area", .string(UUID().uuidString)),
                                widget("project", order: 0).updating("projects", .array([.string(UUID().uuidString)]))])])
        }
        await client.refresh()
        let original = try #require(client.displayPages("widget").first)
        let epoch = client.epoch
        #expect(client.displayPages("widget").map(\.fieldID) == ["first", "second"])
        state.revision = 2
        await client.refresh()
        #expect(client.displayPages("widget").map(\.fieldID) == ["second", "first"])
        #expect(client.epoch == epoch && client.revision == 3 && client.widgetRevision == 2)
        #expect(try client.visibleWidget(matching: original)["connectorVersion"] == .number(9))
    }

    @Test func activationNegotiatesPresentationWithoutRetargetingTheReceipt() async throws {
        let client = ComponentClient(area: UUID()) { fields in
            #expect(fields["revision"] == .number(12))
            #expect(fields["hostCapabilities"] == HostCapability.advertisement)
            #expect(fields["presentationVersions"]?.arrayValue?.compactMap(\.intValue) == NativePresentation.supported)
            return .object([:])
        }
        for action in ["activationPreview", "activate", "activationReceipt"] {
            _ = try await client.request(action, ["revision": .number(12)])
        }
    }

    #if DEBUG
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_COMPONENT_REFRESH"] == "1"))
    func openCenterReceivesPeerInstallDuringFailedCheckWithNoFurtherEdits() async throws {
        _ = NSApplication.shared
        let fixture = RefreshHost()
        // A fresh scan needs at least one updatable installation. Start
        // with a manual one so the initial load does not start a scan.
        let prior = UUID().uuidString
        fixture.rows = [.object(["id": .string(prior), "memberAreas": .array([]),
                                 "official": .bool(true), "source": .string("github"), "updatePolicy": .string("manual"),
                                 "manifest": .object(["id": .string("clock"), "name": .string("Clock")])])]
        let peer = fixture.client()
        await peer.refresh()
        let model = CenterModel(workspace: fixture.workspace, client: fixture.client())
        model.start(on: .installed)
        let root = WorkspaceComponents(workspace: fixture.workspace, review: .constant(nil), model: model)
            .frame(width: 900, height: 680)
        let view = NSHostingView(rootView: root)
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 900, height: 680),
                            styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.alphaValue = 0
        panel.ignoresMouseEvents = true
        panel.contentView = view
        defer { panel.close() }
        panel.orderBack(nil)
        func waitFor(_ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while !condition(), ContinuousClock.now < deadline {
                view.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(25))
            }
            try #require(condition())
        }
        try await waitFor { model.catalog != nil && !model.loading }
        #expect(model.installed.count == 1 && model.installed.first?.installation?.fieldID == prior)
        let scan = Task { await model.checkUpdates() }
        defer { fixture.pending?.resume() }
        try await waitFor { fixture.pending != nil }
        try await peer.change("install", [:], at: 7)
        fixture.workspace.state.revision += 1 // The receiving window applies the new baseline.
        view.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(120))
        #expect(model.checking && model.installed.count == 1 && model.installed.first?.installation?.fieldID == prior)
        let catalogs = fixture.reads.filter { $0 == "catalog" }.count
        fixture.pending?.resume()
        fixture.pending = nil
        await scan.value
        try await waitFor { !model.loading && model.installed.count == 2 }
        #expect(Set(model.installed.compactMap { $0.installation?.fieldID }) == Set(fixture.rows.map(\.fieldID)))
        #expect(model.page == .installed && model.checkFailure != nil && model.client.revision == 8)
        #expect(fixture.reads.filter { $0 == "catalog" }.count == catalogs + 1)
        #expect(fixture.reads.filter { $0 == "install" }.count == 1)
    }
    #endif
}
