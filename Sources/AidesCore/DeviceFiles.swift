import Foundation

package enum FileAction: String, Codable, Sendable, CaseIterable {
    case list, read, save, organize, rename, folder

    package static func leaf(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.count <= 180 && name.unicodeScalars.first != "." &&
        !name.unicodeScalars.contains(where: { "/:\\\0".unicodeScalars.contains($0) }) &&
        !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) ||
            $0.properties.isBidiControl }) && name == name.trimmingCharacters(in:.whitespacesAndNewlines)
    }
}

package struct FileEntry: Codable, Equatable, Sendable, Identifiable {
    package let name: String
    package let stamp: String
    package let directory: Bool
    package var conflicts: [String]?
    package var id: String { name }
    package init(_ name: String, stamp: String, directory: Bool = false) {
        self.name = name
        self.stamp = stamp
        self.directory = directory
    }
}

package struct FolderGrant: Codable, Equatable, Sendable, Identifiable {
    package let id: UUID
    package let version: UUID
    package let workspace: UUID
    package let device: UUID
    package let area: UUID?
    package let project: UUID?
    package let label: String
    package let listing: [FileEntry]
    package let offset: Int
    package let more: Bool
    package init(id:UUID = UUID(),version:UUID = UUID(),workspace:UUID,device:UUID,area:UUID?,project:UUID?,
                 label:String,listing:[FileEntry],offset:Int = 0,more:Bool = false) {
        self.id = id
        self.version = version
        self.workspace = workspace
        self.device = device
        self.area = area
        self.project = project
        self.label = label
        self.listing = listing
        self.offset = offset
        self.more = more
    }
    package func matches(_ chat:Chat) -> Bool { area == chat.areaID && project == chat.projectID }
}

package struct DeviceProfile: Codable, Sendable, Identifiable {
    package let id: UUID
    package var alias: String
    package var version: Int
    package var lastSeen: Date
    package var grant: FolderGrant?
    package var description: DeviceDescription?
    // The host owns these generations. Registration only updates presence and description.
    package var samplingID: UUID
    package var folderRevision: UUID
    package var folderRequest: FolderRequest?
    package var folderPaging: Bool?
    package var online: Bool { version == 1 && abs(lastSeen.timeIntervalSinceNow) < 30 }
    // Set by the server only, never trusted on input.
    package var verifiedHost: Bool?

    package init(_ id: UUID, alias: String, version: Int = 1, now: Date = .now,
                 grant: FolderGrant? = nil, description: DeviceDescription? = nil,
                 samplingID: UUID = UUID(), folderRevision: UUID = UUID(), folderRequest: FolderRequest? = nil) {
        self.id = id
        self.alias = alias
        self.version = version
        self.description = description
        self.lastSeen = now
        self.grant = grant
        self.samplingID = samplingID
        self.folderRevision = folderRevision
        self.folderRequest = folderRequest
    }

    package init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        alias = try values.decode(String.self, forKey: .alias)
        version = try values.decode(Int.self, forKey: .version)
        lastSeen = try values.decode(Date.self, forKey: .lastSeen)
        description = try values.decodeIfPresent(DeviceDescription.self, forKey: .description)
        folderPaging = try values.decodeIfPresent(Bool.self, forKey: .folderPaging)
        verifiedHost = try values.decodeIfPresent(Bool.self, forKey: .verifiedHost)

        // Never restore an old request from stale fields on a current record.
        if values.contains(.samplingID) || values.contains(.folderRevision) || values.contains(.folderRequest) {
            samplingID = try values.decode(UUID.self, forKey: .samplingID)
            folderRevision = try values.decode(UUID.self, forKey: .folderRevision)
            folderRequest = try values.decodeIfPresent(FolderRequest.self, forKey: .folderRequest)
        } else {
            struct Legacy: Decodable {
                struct Folder: Decodable {
                    let fileVersion: UUID?
                    let pending: FolderRequest?
                }
                let enabled: Bool?
                let systemGrant: UUID?
                let access: Folder?
            }
            let legacy = try Legacy(from: decoder)
            samplingID = legacy.systemGrant ?? UUID()
            folderRevision = legacy.access?.fileVersion ?? UUID()
            folderRequest = legacy.access?.pending
            // The old client could request a folder before it had a binding.
            // Only a previously valid binding can survive the migration.
            guard legacy.enabled == true else { return }
        }
        let folder = try values.decodeIfPresent(FolderGrant.self, forKey: .grant)
        grant = folder?.device == id ? folder : nil
    }
}

package struct DeviceTurn: Codable, Sendable, Equatable, Identifiable {
    package let id: UUID
    package let chat: UUID
    package let origin: UUID
    package let host: UUID?
    package let target: UUID?
    package let action: FileAction?
    package let clarify: Bool
    package let cloud: Bool
    package var initiatorInfo: DeviceDescription?
    package var hostInfo: DeviceDescription?
    package var targetInfo: DeviceDescription?
    package var fileSupported: Bool?
    package var grantVersion: UUID?
    package init(id:UUID, chat:UUID, origin:UUID, host:UUID?, target:UUID?, action:FileAction?, clarify:Bool, cloud:Bool) {
        self.id = id
        self.chat = chat
        self.origin = origin
        self.host = host
        self.target = target
        self.action = action
        self.clarify = clarify
        self.cloud = cloud
    }
}

package enum FileOutcome: String, Codable, Sendable {
    case ready, skipped, failed, done, unknown, unattempted
}

package struct FileStep: Codable, Equatable, Sendable, Identifiable {
    package let id: UUID
    package let source: FileEntry?
    package let name: String
    package let folder: String?
    package let parent: FileEntry?
    package let conflict: Bool
    package init(source:FileEntry? = nil,name:String,folder:String? = nil,parent:FileEntry? = nil,conflict:Bool = false) {
        id = UUID()
        self.source = source
        self.name = name
        self.folder = folder
        self.parent = parent
        self.conflict = conflict
    }
}

package struct FileBasis: Codable, Equatable, Sendable {
    package let id: UUID
    package let run: UUID
    package let workspace: UUID
    package let caller: UUID
    package let origin: UUID
    package let target: UUID
    package let resource: UUID
    package let generation: UUID
    package let policy: UUID?
    package let action: FileAction
    package let steps: [FileStep]
    package let inventoryPage: UUID?
    package let artifact: UUID?
    package let digest: String?
    package let bytes: Int
    package let expires: Date
    package init(run:UUID,caller:UUID,origin:UUID,grant:FolderGrant,policy:UUID?,action:FileAction,steps:[FileStep],
                 artifact:UUID? = nil, data:Data? = nil, expires:Date = .now.addingTimeInterval(600), inventoryPage:UUID? = nil) {
        self.id = UUID()
        self.run = run
        self.caller = caller
        self.origin = origin
        self.workspace = grant.workspace
        self.target = grant.device
        self.resource = grant.id
        self.generation = grant.version
        self.policy = policy
        self.action = action
        self.steps = steps
        self.inventoryPage = inventoryPage
        self.artifact = artifact
        self.digest = data.map { LocalImport.digest($0) }
        self.bytes = data?.count ?? 0
        self.expires = expires
    }
}

package struct FileTicket: Codable, Equatable, Sendable, Identifiable {
    package let basis: FileBasis
    package let fingerprint: String
    package var status: OperationStatus
    package var sequence: Int
    package var approver: UUID?
    package var dispatch: UUID?
    package var outcomes: [FileOutcome]
    package var id: UUID { basis.id }
    package init(_ basis:FileBasis,fingerprint:String) {
        self.basis = basis
        self.fingerprint = fingerprint
        status = .pending
        sequence = 1
        outcomes = basis.steps.map { $0.conflict ? .skipped : .ready }
    }
}

/// Workspace metadata, independent of presence and native device capabilities.
/// A paired Mac can have an alias before its first registration.
package struct DeviceAlias: Codable, Equatable, Identifiable, Sendable {
    package let id: UUID
    package let revision: UUID
    package let value: String
    package let editor: UUID?

    package init(_ id: UUID, value: String, editor: UUID? = nil) {
        self.id = id
        self.value = value
        self.editor = editor
        self.revision = UUID()
    }

    package static func valid(_ value: String) -> Bool {
        value.isEmpty || (value.utf8.count <= 80 && FileAction.leaf(value))
    }
}

package struct DeviceBoard: Codable, Sendable {
    // Missing on legacy servers. DeviceProfile.alias mirrors the value for older readers.
    package var aliases: [DeviceAlias]?
    package var accessSequence: UInt64?
    package var host: UUID?
    package var profiles: [DeviceProfile] = []
    package var turns: [DeviceTurn] = []
    package var tickets: [FileTicket] = []
    package init() {}

    // Resolve identity before checking version, presence or grant. A stale
    // duplicate must not select the row that happens to pass those checks.
    package func uniqueProfileIndex(_ device: UUID) -> Int? {
        guard let i = profiles.firstIndex(where: { $0.id == device }),
              !profiles[(i + 1)...].contains(where: { $0.id == device }) else { return nil }
        return i
    }

    package func uniqueProfile(_ device: UUID) -> DeviceProfile? {
        uniqueProfileIndex(device).map { profiles[$0] }
    }
}

package struct DeviceCall: Codable, Sendable {
    package enum Action: String, Codable, Sendable {
        case poll, register, access, setAlias, plan, decide, claim, check, receipt, cancel, view
        case browseFolder, deliverFolderPage, planFromPage
    }
    package let action: Action
    package let workspace: UUID
    package var aliasRevision: UUID?
    package var pageQuery: FolderPageQuery?
    package var pageID: UUID?
    package var page: FolderPage?
    package var edit: DeviceFolderEdit?
    package var profile: DeviceProfile?
    package var systemDelivery: SystemDelivery?
    package var localProof: String?
    /// A periodic registration may repair a vacant host, never replace a different one.
    package var conditionalHostProof: Bool?
    package var run: UUID?
    package var target: UUID?
    package var grant: UUID?
    package var operation: FileAction?
    package var artifact: UUID?
    package var source: String?
    package var name: String?
    package var decision: OperationDecision?
    package var dispatch: UUID?
    package var index: Int?
    package var outcome: FileOutcome?
    package var digest: String?
    package var data: Data?
    package init(_ action: Action,workspace:UUID) { self.action = action; self.workspace = workspace }
}

package struct DeviceReply: Codable, Sendable {
    package struct UnsupportedFolderProtocol: Error {}

    package let folderProtocol: Int
    package var pageProbes: [FolderPageProbe]?
    package var page: FolderPage?
    package var systemProbe: SystemProbe?
    package var board: DeviceBoard
    package var data: Data?
    package init(_ board: DeviceBoard, data: Data? = nil) {
        folderProtocol = 1
        self.board = board
        self.data = data
    }

    package init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let version = values.contains(.folderProtocol) ? try values.decode(Int.self, forKey: .folderProtocol) : nil
        guard let version, version == 1 else {
            // An unversioned response identifies a legacy host only if its board is intact.
            // Never publish that board or use any attached probes.
            if version == nil { _ = try values.decode(DeviceBoard.self, forKey: .board) }
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath + [CodingKeys.folderProtocol],
                debugDescription: "Unsupported device folder protocol.", underlyingError: UnsupportedFolderProtocol()))
        }
        folderProtocol = version
        board = try values.decode(DeviceBoard.self, forKey: .board)
        pageProbes = try values.decodeIfPresent([FolderPageProbe].self, forKey: .pageProbes)
        page = try values.decodeIfPresent(FolderPage.self, forKey: .page)
        systemProbe = try values.decodeIfPresent(SystemProbe.self, forKey: .systemProbe)
        data = try values.decodeIfPresent(Data.self, forKey: .data)
    }
}

/// A binding selects exactly one startup data volume and one sampling generation.
/// This is private binding metadata. Never place it in a model prompt.
package struct SystemSelection: Equatable, Sendable {
    package let device: UUID
    package let grant: UUID
    package let cloud: Bool

    package init(device: UUID, grant: UUID, cloud: Bool) {
        self.device = device
        self.grant = grant
        self.cloud = cloud
    }

    package var selector: String {
        (cloud ? "startup-cloud:" : "startup:") + device.uuidString + ":" + grant.uuidString
    }

    package init?(_ value: String) {
        let parts = value.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 3, let device = UUID(uuidString:String(parts[1])),
              let grant = UUID(uuidString:String(parts[2])) else { return nil }
        self.init(device:device, grant:grant, cloud:parts[0] == "startup-cloud")
        guard value == selector else { return nil }
    }
}
