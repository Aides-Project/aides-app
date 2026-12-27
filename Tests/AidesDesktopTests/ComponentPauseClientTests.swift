import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct ComponentPauseClientTests {
    @MainActor private final class Host {
        let area = UUID(), other = UUID(), installation = UUID()
        let page = UUID(), widget = UUID(), disabled = UUID()
        var workspace = UUID(), generation = UUID()
        var revision = 3
        var paused = false
        var areaEnabled = true
        var membership = true
        var supported = true
        var malformed = false
        var loseReply = false
        var ignore = false
        var replace = false
        var writes = [ComponentClient.Payload]()
        var unexpected = [String]()

        func client(areaID: UUID? = nil, project: UUID? = nil) -> ComponentClient {
            let target = areaID ?? area
            return ComponentClient(area: target, project: project) { [self] payload in
                let action = payload["action"]?.stringValue ?? ""
                switch action {
                case "catalog": return snapshot(target)
                case "revision": return .object(["revision": .number(Double(revision))])
                case "componentEnabled":
                    writes.append(payload)
                    guard payload["area"] == .string(area.uuidString),
                          payload["workspaceID"] == .string(workspace.uuidString),
                          payload["installation"] == .string(installation.uuidString),
                          payload["generation"] == .string(generation.uuidString),
                          payload["revision"] == .number(Double(revision)),
                          payload["enabled"] == .bool(paused) else { throw ServerError.invalidResponse }
                    if !ignore { paused.toggle() }
                    revision += 1
                    if replace { generation = UUID() }
                    if loseReply { throw URLError(.networkConnectionLost) }
                    return .object([:])
                default:
                    unexpected.append(action)
                    throw ServerError.invalidResponse
                }
            }
        }

        private func snapshot(_ target: UUID) -> ComponentJSON {
            let tag = ComponentJSON.string(installation.uuidString)
            let members: [ComponentJSON] = membership ? [.string(area.uuidString), .string(other.uuidString)] : []
            let pauses: ComponentJSON = .array(paused ? [.string(area.uuidString)] : [])
            let row: ComponentJSON = .object([
                "id": tag, "generation": .string(generation.uuidString), "memberAreas": .array(members),
                "pausedComponentAreas": malformed ? .array([.null]) : pauses,
                "manifest": .object(["id": .string("sample"), "name": .string("Field notes")]),
                "pageNames": .object(["view.entries": .object(["chatEntry": .bool(true)])])
            ])
            func grant(_ id: UUID, kind: String, name: String, selected: Bool) -> ComponentJSON {
                .object(["id": .string(id.uuidString), "area": .string(target.uuidString),
                         "installation": tag, "entry": .string("entries"), "kind": .string(kind),
                         "name": .string(name), "version": .number(Double(revision)),
                         "configuredEnabled": .bool(selected),
                         "enabled": .bool(selected && areaEnabled && !(target == area && paused))])
            }
            return .object([
                "workspaceID": .string(workspace.uuidString), "revision": .number(Double(revision)),
                "memberships": .bool(true), "areaEnabled": .bool(areaEnabled),
                "componentPause": supported ? .number(1) : .null,
                "installations": .array([row]),
                "bindings": .array([
                    grant(page, kind: "view", name: "Daily notes", selected: true),
                    grant(widget, kind: "widget", name: "Pinned note", selected: true),
                    grant(disabled, kind: "view", name: "Hidden note", selected: false)
                ])
            ])
        }
    }

    @Test func pauseRemovesLiveEntrypointsAndDoesNotBecomeARepairCard() async throws {
        let host = Host()
        let client = host.client(), paired = host.client(), other = host.client(areaID: host.other)
        await client.refresh()
        await paired.refresh()
        let page = try #require(client.chatEntries().first)
        let widget = try #require(DashboardWidgetAccess.visible(client).first)
        let item = try #require(client.members.first)
        let change = try #require(client.pauseChange(for: item))
        let summary = change.impact(in: client, host: "Host A")
        #expect(summary.contains("Host A") && summary.contains("Daily notes") && !summary.contains("Hidden note"))
        try await client.applyPauseChange(change)
        await paired.refresh()
        await other.refresh()
        #expect(client.areaEnabled)
        for scoped in [client, paired] {
            let row = try #require(scoped.members.first)
            #expect(scoped.isPaused(row))
            #expect(CenterAreaStatus.resolve(row, client: scoped) == .componentPaused)
            #expect(scoped.destinations().isEmpty)
            #expect(scoped.chatEntries().isEmpty)
            #expect(DashboardWidgetAccess.visible(scoped).isEmpty)
            #expect(scoped.bindings.filter { $0.flag("configuredEnabled") }.count == 2)
            await #expect(throws: (any Error).self) { try await scoped.pageRequest("page", binding: page) }
            await #expect(throws: (any Error).self) { try await scoped.pageRequest("page", binding: widget) }
        }
        #expect(other.chatEntries().count == 1)
        #expect(DashboardWidgetAccess.visible(other).count == 1)
        let paused = try #require(paired.members.first)
        let resume = try #require(paired.pauseChange(for: paused))
        try await paired.applyPauseChange(resume)
        await client.refresh()
        #expect(client.chatEntries().map(\.fieldID) == [host.page.uuidString])
        #expect(client.destinations().count == 1)
        // Resuming creates new leases. It must never revive the old view or widget.
        await #expect(throws: (any Error).self) { try await client.pageRequest("page", binding: page) }
        await #expect(throws: (any Error).self) { try await client.pageRequest("page", binding: widget) }
        #expect(DashboardWidgetAccess.visible(client).map(\.fieldID) == [host.widget.uuidString])
        #expect(host.writes.map { $0["enabled"] } == [.bool(false), .bool(true)])
        for write in host.writes {
            #expect(Set(write.keys) == ["action", "workspaceID", "area", "installation", "generation", "revision", "enabled"])
        }
        #expect(host.unexpected.isEmpty)
    }

    @Test func legacyHostProjectPausedAreaAndInvalidProjectionCannotWrite() async throws {
        let host = Host(), project = UUID()
        let scoped = host.client(), inherited = host.client(project: project)
        await inherited.refresh()
        let inheritedItem = try #require(inherited.members.first)
        #expect(inherited.pauseChange(for: inheritedItem) == nil)
        host.supported = false
        await scoped.refresh()
        let original = try #require(scoped.members.first)
        #expect(!scoped.supportsComponentPause && scoped.pauseChange(for: original) == nil)
        host.supported = true
        host.malformed = true
        await scoped.refresh(force: true)
        let malformed = try #require(scoped.members.first)
        #expect(scoped.pauseChange(for: malformed) == nil)
        host.malformed = false
        host.paused = true
        host.areaEnabled = false
        await scoped.refresh(force: true)
        let paused = try #require(scoped.members.first)
        #expect(scoped.isPaused(paused) && scoped.pauseChange(for: paused) == nil)
        host.areaEnabled = true
        host.membership = false
        await scoped.refresh(force: true)
        let removed = try #require(scoped.installations.first)
        #expect(scoped.pauseChange(for: removed) == nil)
        #expect(host.writes.isEmpty && host.unexpected.isEmpty)
    }

    @Test func staleConfirmationAndChangedInstallationCannotBeReused() async throws {
        let host = Host()
        let client = host.client()
        await client.refresh()
        let item = try #require(client.members.first)
        let change = try #require(client.pauseChange(for: item))
        client.invalidate()
        await client.refresh()
        await #expect(throws: (any Error).self) { try await client.applyPauseChange(change) }
        #expect(host.writes.isEmpty)
        let previousWorkspace = try #require(client.pauseChange(for: item))
        host.workspace = UUID()
        await client.refresh(force: true)
        await #expect(throws: (any Error).self) { try await client.applyPauseChange(previousWorkspace) }
        #expect(host.writes.isEmpty)
        let fresh = try #require(client.pauseChange(for: item))
        host.replace = true
        await #expect(throws: (any Error).self) { try await client.applyPauseChange(fresh) }
        #expect(host.writes.count == 1)
        #expect(client.pauseChange(for: item) == nil)
    }

    @Test func lostReplyReconcilesOnlyByReadingAndUnconfirmedChangesAreNotRetried() async throws {
        let host = Host()
        let client = host.client()
        await client.refresh()
        let item = try #require(client.members.first)
        let change = try #require(client.pauseChange(for: item))
        host.loseReply = true
        try await client.applyPauseChange(change)
        #expect(host.writes.count == 1)
        let current = try #require(client.members.first)
        #expect(client.isPaused(current))
        let resume = try #require(client.pauseChange(for: current))
        host.loseReply = false
        host.ignore = true
        await #expect(throws: (any Error).self) { try await client.applyPauseChange(resume) }
        #expect(host.writes.count == 2)
        #expect(client.isPaused(current) && host.unexpected.isEmpty)
    }
}
