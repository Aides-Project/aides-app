import AidesCore
import Foundation

/// An ephemeral projection for the binding sheet. Only the provider's
/// case-sensitive item ID is submitted as a resource, never the title or path.
struct GoogleDriveChoice: Equatable, Identifiable {
    let id: String
    let title: String
    let folder: Bool
    let driveID: String?

    init(_ row: ComponentJSON) throws {
        let name = row.text("title")
        guard ComponentStorageProfile.googledrive.acceptsResources([row.fieldID]),
              ["file","folder"].contains(row.text("type")),
              !name.trimmed.isEmpty, name.utf8.count <= 1024,
              name.rangeOfCharacter(from:.controlCharacters) == nil,
              !name.unicodeScalars.contains(where:{ $0.properties.isBidiControl }),
              row["driveID"] == nil || ComponentStorageProfile.googledrive.acceptsResources([row.text("driveID")])
        else { throw ServerError.invalidResponse }
        id = row.fieldID
        title = name
        folder = row.text("type") == "folder"
        driveID = row["driveID"]?.stringValue
    }
}

struct GoogleDriveChoicePage {
    enum Status: String { case ok, empty, partial, restricted, rateLimited, unavailable }
    let status: Status
    let items: [GoogleDriveChoice]
    let next: Int?

    init(_ page: ComponentJSON, offset: Int, selectedID: String?) throws {
        guard let status = Status(rawValue:page.text("status")),
              let rows = page["items"]?.arrayValue, rows.count <= 100,
              (0...10_000).contains(offset),
              (status == .partial || (rows.isEmpty == (status != .ok)))
        else { throw ServerError.invalidResponse }
        let choices = try rows.map(GoogleDriveChoice.init)
        guard Set(choices.map(\.id)).count == rows.count else { throw ServerError.invalidResponse }
        if let selectedID {
            guard offset == 0, page["next"] == nil,
                  choices.isEmpty || (choices.count == 1 && choices.first?.id == selectedID)
            else { throw ServerError.invalidResponse }
        }
        if let next = page["next"] {
            guard let value = next.intValue, value == offset + rows.count, value > offset, value <= 10_000
            else { throw ServerError.invalidResponse }
        }
        self.status = status
        items = choices
        next = page["next"]?.intValue
    }
}

struct GoogleDriveChoiceScope: Equatable {
    let workspace: ComponentJSON
    let area: UUID
    let installation: String
    let connection: String
    let revision: Int
    let epoch: UUID

    @MainActor
    init?(client: ComponentClient, binding: ComponentJSON, revision: Int) {
        guard let workspace = client.catalog?["workspaceID"], UUID(uuidString:workspace.stringValue ?? "") != nil,
              let area = client.area, binding.text("area") == area.uuidString,
              binding.text("kind") == "connector", binding.text("entry") == "googledrive",
              UUID(uuidString:binding.text("connection")) != nil else { return nil }
        self.workspace = workspace
        self.area = area
        installation = binding.text("installation")
        connection = binding.text("connection")
        self.revision = revision
        epoch = client.epoch
        guard current(client) else { return nil }
    }

    var fields: ComponentClient.Payload {
        ["workspaceID":workspace,"area":.string(area.uuidString),"installation":.string(installation),
         "connection":.string(connection),"revision":.number(Double(revision)),"hostCapabilities":HostCapability.advertisement]
    }

    @MainActor
    func current(_ client: ComponentClient) -> Bool {
        guard client.epoch == epoch, client.revision == revision, client.catalog?["workspaceID"] == workspace,
              client.area == area, client.areaEnabled, client.project == nil,
              let item = client.members.first(where:{ $0.fieldID == installation }),
              ComponentStorageProfile.binding(entry:"googledrive",choices:ComponentAccountDraft.declarations(
                  item["connectors"]?["googledrive"])) == .googledrive,
              let account = client.availableAccounts.first(where:{ $0.fieldID == connection }),
              account.text("installation") == installation, ComponentStorageProfile.account(account) == .googledrive,
              ComponentStorageProfile.googledrive.allows(account.strings("scopes")) else { return false }
        return true
    }

    enum Availability { case unavailable, authorizedOnly, picker }

    static func availability(_ access: ComponentAccountAccess) -> Availability {
        let choice = ComponentJSON.object(["id":.string("googledrive"),"origin":.string(ComponentStorageProfile.googledrive.origin)])
        guard access.pairedCallbacks, access.availability == "available",
              let profile = access.profile(entry:"googledrive",choice:choice,standard:false),
              profile.fieldID == "googledrive", profile.text("drivePurpose") == "googledrive",
              profile.strings("scopes").contains("drive.list") else { return .unavailable }
        return profile.flag("pickerEnabled") ? .picker : .authorizedOnly
    }

    @MainActor
    func choices(_ client: ComponentClient, offset: Int = 0, selectedID: String? = nil) async throws -> GoogleDriveChoicePage {
        guard current(client), (0...10_000).contains(offset) else { throw CancellationError() }
        var input = fields
        input["offset"] = .number(Double(offset))
        if let selectedID {
            guard offset == 0, ComponentStorageProfile.googledrive.acceptsResources([selectedID]) else { throw ServerError.invalidResponse }
            input["selectedID"] = .string(selectedID)
        }
        let response = try await client.request("googleDriveChoices",input)
        guard current(client) else { throw CancellationError() }
        return try GoogleDriveChoicePage(response,offset:offset,selectedID:selectedID)
    }

    /// No tokens, verifier or persistent consent data leave the workspace host.
    /// The callback code is submitted once. A lost reply may be reconciled only
    /// by reloading visible items, never by replaying the code.
    @MainActor
    func pick(_ client: ComponentClient, session: ComponentOAuthSession,
              open: (URL) -> Bool) async throws -> GoogleDriveChoicePage? {
        func check() throws {
            try Task.checkCancellation()
            try session.check()
            guard current(client) else { throw CancellationError() }
        }
        try check()
        let listener = try await OAuthLoopbackReceiver(.googleDrivePicker,timeout:.seconds(300))
        defer { listener.close() }
        var input = fields
        input["port"] = .number(Double(listener.port))
        let start = try await Task {
            try session.check()
            return try await session.begin(input)
        }.value
        guard let flow = start["flow"], UUID(uuidString:flow.stringValue ?? "") != nil else { throw ServerError.invalidResponse }
        do {
            try check()
            guard let url = URL(string:start.text("authorization"),encodingInvalidCharacters:false) else {
                throw ServerError.invalidResponse
            }
            try listener.arm(authorizationURL:url)
            guard open(url) else { throw ComponentAccountAccess.Failure.browser }
            let response = try await listener.receive()
            listener.close()
            try check()
            var submission = fields
            submission["flow"] = flow
            submission["response"] = .string(response.rawTarget)
            let result = try await client.request("googleDrivePickerFinish",submission)
            try check()
            if result.flag("denied") { return nil }
            guard !response.denied, let selected = result["selectedID"]?.stringValue,
                  let callback = URLComponents(string:response.rawTarget)?.queryItems,
                  callback.first(where:{ $0.name == "picked_file_ids" })?.value == selected
            else { throw ServerError.invalidResponse }
            let page = try await choices(client,selectedID:selected)
            try check()
            return page
        } catch {
            listener.close()
            await Task { await session.cancel(flow) }.value
            throw error
        }
    }
}
