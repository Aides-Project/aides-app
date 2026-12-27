import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct AreaMemberDirectoryTests {
    private let area = UUID()
    private let host = UUID()

    private func catalog(rows: [ComponentJSON] = [], enabled: Bool = true) -> ComponentJSON {
        .object(["revision": .number(5), "workspaceID": .string(host.uuidString),
                 "memberships": .bool(true), "areaEnabled": .bool(enabled),
                 "installations": .array(rows)])
    }

    private func member(_ areaID: UUID) -> ComponentJSON {
        .object(["id": .string(UUID().uuidString), "generation": .string(UUID().uuidString),
                 "manifest": .object(["name": .string("Calendar")]),
                 "memberAreas": .array([.string(areaID.uuidString)])])
    }

    private func directory(_ client: ComponentClient) -> AreaMemberDirectory {
        .init(client: client, area: area, workspaceID: host)
    }

    @Test func separatesLoadingErrorAndVerifiedEmptyWithoutWriting() async {
        var failed = true
        var actions = [String]()
        let snapshot = catalog().updating("componentsAlwaysOn", .number(1))
        let client = ComponentClient(area: area) { fields in
            actions.append(fields["action"]?.stringValue ?? "")
            if failed { throw ServerError.invalidResponse }
            return snapshot
        }
        #expect(directory(client).loading)
        #expect(!directory(client).canAdd)
        await client.refresh()
        #expect(!directory(client).loading)
        #expect(directory(client).issue != nil)
        #expect(!directory(client).canAdd)
        failed = false
        await client.refresh(force: true)
        let ready = directory(client)
        #expect(!ready.loading && ready.issue == nil && ready.members.isEmpty && ready.canAdd)
        #expect(actions == ["catalog", "catalog"])
    }

    @Test func limitedHostKeepsConfirmedMembersWithoutAllowingJoins() async {
        let existing = member(area).updating("invalid", .bool(true))
        let snapshot = catalog(rows: [existing, member(UUID())], enabled: false)
        let client = ComponentClient(area: area) { _ in snapshot }
        await client.refresh()
        let limited = directory(client)
        #expect(limited.members == [existing])
        #expect(limited.issue == ComponentClient.hostUpdateHint)
        #expect(!limited.canAdd)
    }

    @Test func oneRestrictedMemberDoesNotBlockUnrelatedJoins() async {
        let existing = member(area).updating("pausedComponentAreas", .array([.string(area.uuidString)]))
        let snapshot = catalog(rows: [existing]).updating("componentPause", .number(1))
        let client = ComponentClient(area: area) { _ in snapshot }
        await client.refresh()
        let limited = directory(client)
        #expect(limited.members == [existing])
        #expect(limited.issue == ComponentClient.hostUpdateHint)
        #expect(limited.canAdd)
    }

    @Test func incompleteOrAmbiguousProjectionNeverEnablesAdding() async {
        let row = member(area)
        for rows in [[row, row], [row.updating("memberAreas", nil)],
                     [row.updating("memberAreas", .array([.string("not-a-uuid")]))]] {
            let snapshot = catalog(rows: rows)
            let client = ComponentClient(area: area) { _ in snapshot }
            await client.refresh()
            let invalid = directory(client)
            #expect(!client.membershipProjectionComplete)
            #expect(!invalid.canAdd && invalid.issue != nil && invalid.members.isEmpty)
        }
    }

    @Test func neverTreatsAnotherScopeAsThisAreaOrFallsBackToNames() async {
        let first = member(area), second = member(area)
        let snapshot = catalog(rows: [first, member(UUID()), second])
        let client = ComponentClient(area: area) { _ in snapshot }
        await client.refresh()
        #expect(directory(client).members == [first, second])
        let project = ComponentClient(area: area, project: UUID()) { _ in snapshot }
        await project.refresh()
        for foreign in [
            AreaMemberDirectory(client: client, area: area, workspaceID: UUID()),
            AreaMemberDirectory(client: client, area: UUID(), workspaceID: host),
            directory(project)
        ] {
            #expect(foreign.issue != nil && !foreign.canAdd && foreign.members.isEmpty)
        }
        client.invalidate()
        #expect(directory(client).members.isEmpty && !directory(client).canAdd)
    }
}
