import Foundation
import Testing
import AidesCore

struct SystemSamplingGrantTests {
    private func fields(_ value: some Encodable) throws -> [String: Any] {
        let data = try JSONEncoder().encode(value)
        return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func decode<T: Decodable>(_ type: T.Type, from fields: [String: Any]) throws -> T {
        try JSONDecoder().decode(type, from: JSONSerialization.data(withJSONObject: fields))
    }

    private func legacy(_ device: UUID) -> [String: Any] {
        ["id": device.uuidString, "alias": "Desk", "version": 1, "lastSeen": Date.now.timeIntervalSinceReferenceDate]
    }

    @Test(arguments: [false, true], [false, true])
    func migratesIndependentGenerationsAndDropsDisabledBookmarks(monitoring: Bool, files: Bool) throws {
        let device = UUID(), sampling = UUID(), revision = UUID()
        let chat = Chat(title: "Notes", role: .task, projectID: UUID(), areaID: UUID())
        let grant = FolderGrant(workspace: UUID(), device: device, area: chat.areaID, project: chat.projectID,
                                label: "Shared", listing: [])
        let request = FolderRequest(requester: UUID(), chat: chat)
        var row = legacy(device)
        row["enabled"] = files
        row["grant"] = try fields(grant)
        if monitoring { row["systemGrant"] = sampling.uuidString }
        row["access"] = [
            "managed": true, "monitorVersion": UUID().uuidString, "monitorEditor": UUID().uuidString,
            "fileVersion": revision.uuidString, "fileEditor": UUID().uuidString, "pending": try fields(request)
        ] as [String: Any]
        let migrated = try decode(DeviceProfile.self, from: row)
        #expect(migrated.online)
        #expect((migrated.samplingID == sampling) == monitoring)
        #expect(migrated.folderRevision == revision)
        #expect(migrated.grant == (files ? grant : nil))
        #expect(migrated.folderRequest?.requester == request.requester)
        #expect(migrated.folderRequest?.matches(chat) == true)

        let saved = try fields(migrated)
        #expect(Set(saved.keys).isDisjoint(with: ["enabled", "systemGrant", "access"]))
        let restored = try decode(DeviceProfile.self, from: saved)
        #expect(restored.samplingID == migrated.samplingID)
        #expect(restored.folderRevision == migrated.folderRevision)
        #expect(restored.folderRequest?.matches(chat) == true)
        #expect(restored.grant == migrated.grant)
    }

    @Test func missingLegacyFieldsGetStableIdentitiesButNoFolderOrProbe() throws {
        let device = UUID()
        var row = try fields(DeviceBoard())
        var unverified = legacy(device)
        unverified["grant"] = try fields(FolderGrant(workspace: UUID(), device: device, area: nil, project: nil,
                                                    label: "Old", listing: []))
        row["profiles"] = [unverified, legacy(UUID())]
        row["accessSequence"] = 4
        let board = try decode(DeviceBoard.self, from: row)
        #expect(Set(board.profiles.map(\.samplingID)).count == 2)
        #expect(Set(board.profiles.map(\.folderRevision)).count == 2)
        #expect(board.profiles.allSatisfy { $0.online && $0.grant == nil && $0.folderRequest == nil })
        let saved = try decode(DeviceBoard.self, from: fields(board))
        #expect(saved.profiles.map(\.samplingID) == board.profiles.map(\.samplingID))
        #expect(saved.profiles.map(\.folderRevision) == board.profiles.map(\.folderRevision))
        #expect(saved.accessSequence == 4)
        let reply = try decode(DeviceReply.self, from: fields(DeviceReply(saved)))
        #expect(reply.folderProtocol == 1)
        #expect(reply.systemProbe == nil)
    }

    @Test func currentRecordNeverRecoversOldRequestOrForeignBookmark() throws {
        let profile = DeviceProfile(UUID(), alias: "Desk", now: .now.addingTimeInterval(-31))
        let chat = Chat(title: "Notes", role: .task)
        let request = FolderRequest(requester: UUID(), chat: chat)
        var row = try fields(profile)
        row["systemGrant"] = UUID().uuidString
        row["enabled"] = true
        row["access"] = ["pending": try fields(request)]
        row["grant"] = try fields(FolderGrant(workspace: UUID(), device: UUID(), area: nil, project: nil,
                                              label: "Other", listing: []))
        let restored = try decode(DeviceProfile.self, from: row)
        #expect(!restored.online)
        #expect(restored.samplingID == profile.samplingID)
        #expect(restored.folderRevision == profile.folderRevision)
        #expect(restored.folderRequest == nil)
        #expect(restored.grant == nil)
    }

    @Test func repliesRequireCurrentFolderProtocol() throws {
        var reply = try fields(DeviceReply(DeviceBoard()))
        reply["folderProtocol"] = nil
        #expect(throws: DecodingError.self) { try decode(DeviceReply.self, from: reply) }
        reply["folderProtocol"] = 2
        #expect(throws: DecodingError.self) { try decode(DeviceReply.self, from: reply) }
    }

    @Test func retiredSwitchRequestsAreRejectedAtDecode() throws {
        let edit = DeviceFolderEdit(.clearFolder, target: UUID(), revision: UUID())
        var call = DeviceCall(.access, workspace: UUID())
        call.edit = edit
        var row = try fields(call)
        #expect(row["accessVersion"] == nil)
        let clear = try decode(DeviceCall.self, from: row)
        #expect(clear.edit?.action == .clearFolder)
        var change = try fields(edit)
        for action in ["monitorOn", "monitorOff", "filesOn", "filesOff"] {
            change["action"] = action
            row["edit"] = change
            row["accessVersion"] = 1
            #expect(throws: DecodingError.self) { try decode(DeviceCall.self, from: row) }
        }
    }
}

extension SystemSamplingGrantTests {
    @Test func scopeIsClosedAndPreservesDestinationConsent() {
        for cloud in [false, true] {
            let selection = SystemSelection(device:UUID(), grant:UUID(), cloud:cloud)
            #expect(SystemSelection(selection.selector) == selection)
            #expect(SystemSelection(selection.selector + ":other") == nil)
            #expect(SystemSelection(selection.selector.replacingOccurrences(of:"startup", with:"custom")) == nil)
            #expect(SystemSelection(selection.selector + "\n") == nil)
        }
    }
}
