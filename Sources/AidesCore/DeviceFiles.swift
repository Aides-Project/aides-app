import Foundation

package enum FileAction: String, Codable, Sendable, CaseIterable {
    case list, read, save, organize, rename, folder
    package static func intent(_ text: String) -> Self? {
        let q = text.lowercased()
        if q.contains("整理") || q.contains("organize") { return .organize }
        if q.contains("重命名") || q.contains("rename") { return .rename }
        if q.contains("新建文件夹") || q.contains("create folder") { return .folder }
        if q.contains("保存") || q.contains("save ") {
            // A downloadable result is not a request to write to a device.
            // Keep any separate explicit save instruction in the same message.
            let actions = q.replacingOccurrences(
                of: #"可保存的(?:结果|文件|表格|数据|csv)|\b(?:file|result|csv) i can save(?=\s*(?:[.,!?;]|$))"#,
                with: "", options: .regularExpression)
            if actions.contains("保存") || actions.contains("save ") { return .save }
        }
        if q.contains("读取文件") || q.contains("read file") { return .read }
        if q.contains("列出文件") || q.contains("list files") { return .list }
        return nil
    }

    /// For an unbound local turn only. A report is conversational text,
    /// never evidence that a device wrote anything. Mask just the reported
    /// occurrence so a second action anywhere still requires review.
    package static func onlyReportsCompletedSave(_ text: String) -> Bool {
        let part = #"[^请你您，。！？；：\n,.!?;:]"#
        let object = #"(?:[把将]\#(part){1,40}?)?"#
        // Completion can apply to coordinated verbs. Keep the subject and
        // conjunction bounded; don't skip over a request to a second person.
        let joined = #"(?:[\p{Han}&&[^请你您]]{1,4}并(?:且)?)?"#
        let location = #"(?:在\#(part){1,16}?)?"#
        let speaker = #"(?:^\s*|是)我(?:们)?(?:刚[才刚]?|已(?:经)?|[昨前]天|上个?[周月]|去年)?\#(location)"#
        let aspect = #"(?=保存(?:[好完]?[了过]|的|[到在为成]\#(part){1,24}了))"#
        let status = #"(?:^|[：:]|显示\#(part){0,16}?)\s*(?=保存(?:成功|完成)\s*$)"#
        let prefix = #"已(?:经)?\#(object)\#(joined)"#
        let completed = #"(\#(prefix)|\#(speaker)\#(object)\#(joined)\#(aspect)|\#(status))保存"#
        let noun = #"\b(the |a )save (?=(?:succeeded|was successful)\b)"#
        var reported = false
        for clause in text.split(whereSeparator: { "，。；\n,.;".contains($0) }) {
            let phrase = String(clause)
            guard let action = intent(phrase) else { continue }
            guard action == .save, phrase.range(of: #"[？?吗]|是否|\b(?:whether|if)\b"#,
                                                 options: .regularExpression) == nil else { return false }
            let remaining = phrase.replacingOccurrences(of: completed, with: "$1 ", options: .regularExpression)
                .replacingOccurrences(of: noun, with: "$1 ", options: .regularExpression)
            guard remaining != phrase, intent(remaining) == nil else { return false }
            reported = true
        }
        return reported
    }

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
    package var enabled: Bool
    package var version: Int
    package var lastSeen: Date
    package var grant: FolderGrant?
    package var description: DeviceDescription?
    // Independent of file access. An older client advertises no sampling grant.
    package var systemGrant: UUID?
    package var access: DeviceAccess?
    package var folderPaging: Bool?
    package var online: Bool { version == 1 && abs(lastSeen.timeIntervalSinceNow) < 30 }
    package var systemAvailable: Bool {
        systemGrant != nil && online
    }
    // Set by the server only, never trusted on input.
    package var verifiedHost: Bool?
    package var available: Bool { enabled && online }
    package init(_ id:UUID,alias:String,enabled:Bool,version:Int = 1,now:Date = .now,grant:FolderGrant? = nil,description:DeviceDescription? = nil) {
        self.id = id
        self.alias = alias
        self.enabled = enabled
        self.version = version
        self.description = description
        self.lastSeen = now
        self.grant = grant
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
    package var accessVersion: Int?
    package var edit: DeviceAccessEdit?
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
    package var pageProbes: [FolderPageProbe]?
    package var page: FolderPage?
    package var systemProbe: SystemProbe?
    package var board: DeviceBoard
    package var data: Data?
    package init(_ board:DeviceBoard,data:Data? = nil) { self.board = board; self.data = data }
}

/// A binding selects exactly one startup data volume and one device grant.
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
