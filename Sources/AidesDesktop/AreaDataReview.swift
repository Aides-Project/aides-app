import AidesCore
import AppKit
import Foundation
import UniformTypeIdentifiers

/// Pins a review or a system picker to the exact Area catalog and transport
/// that opened it. ComponentClient checks the revision again at mutation time.
@MainActor
struct AreaDataScope: Equatable {
    let session: ChatSession
    let workspaceID: UUID?
    let host: UUID?
    let area: UUID
    let epoch: UUID
    let revision: Int

    init?(_ workspace: Workspace, client: ComponentClient, revision: Int) {
        guard let session = ChatSession(workspace), let area = client.area, client.project == nil,
              client.revision == revision else { return nil }
        if let key = client.catalog?["workspaceID"] {
            guard let id = workspace.currentWorkspaceID, key == .string(id.uuidString) else { return nil }
        }
        self.session = session
        self.workspaceID = workspace.currentWorkspaceID
        self.host = workspace.files.board.host
        self.area = area
        self.epoch = client.epoch
        self.revision = revision
    }

    func check(_ workspace: Workspace, client: ComponentClient) throws {
        guard self == Self(workspace, client: client, revision: revision) else {
            throw ServerError.response(status: 409, message: "Reload before saving.")
        }
    }
}

/// Alerts and system panels only accept plain text. Keep field labels and
/// user-supplied values separate so a name cannot add its own review lines.
enum AreaDataReview {
    static func field(_ label: String, _ value: String) -> String {
        let singleLine = value.split(whereSeparator: \.isNewline).joined(separator: " ")
        return label + ccText(": ", "：") + singleLine
    }

    static func target(area: String, dataset: ComponentJSON, host: String) -> [String] {
        [field(L10n.text("Workspace host"), host),
         field(L10n.text("Area"), area),
         field(L10n.text("Dataset"), dataset.fieldName),
         field(ccText("Dataset ID", "数据集 ID"), dataset.fieldID)]
    }

    static func manager(_ item: ComponentJSON) -> [String] {
        let origin = item.isOfficial ? L10n.text("Official") :
            (item.text("source") == "local" ? L10n.text("Local") : L10n.text("Community"))
        var lines = [field(ccText("New manager", "新管理组件"), item["manifest"]?.fieldName ?? item.componentName)]
        if let version = item["manifest"]?["version"]?.stringValue {
            lines.append(field(L10n.text("Version"), version))
        }
        lines.append(field(L10n.text("Source"), origin))
        if item.text("source") == "github" {
            lines.append(field(L10n.text("Repository"), item.text("repository")))
        }
        lines.append(field(L10n.text("Installation"), item.fieldID))
        return lines
    }
}

struct AreaRestoreSnapshot: Sendable {
    let data: ComponentJSON
    let records: Int
    let copies: Int

    init(_ value: ComponentJSON) throws {
        let invalid = StorageError("Choose a valid Aides dataset backup.")
        guard !value.text("name").trimmed.isEmpty, value.text("name").count <= 120,
              value["definition"]?.objectValue != nil,
              value["records"] == nil || value["records"]?.objectValue != nil,
              value["attachments"] == nil || value["attachments"]?.arrayValue != nil else { throw invalid }
        var count = 0
        for rows in (value["records"]?.objectValue ?? [:]).values {
            guard let list = rows.arrayValue else { throw invalid }
            count += list.count
        }
        let attachments = value.items("attachments")
        var size = 0
        for file in attachments {
            guard let bytes = Data(base64Encoded: file.text("content")), file["content"]?.stringValue != nil,
                  bytes.count <= 2_097_152, LocalImport.digest(bytes) == file.text("digest") else { throw invalid }
            size += bytes.count
            guard size <= 15_728_640 else { throw invalid }
        }
        // Preserve the exact approved snapshot. The host also validates the
        // schema, names, content and attachment set before creating anything.
        data = value
        records = count
        copies = attachments.count
    }

    static func read(_ url: URL, protected: [String]) throws -> Self {
        try LocalImport.checkDocumentSource(url, protected: protected)
        return try Self(JSONDecoder().decode(ComponentJSON.self, from: LocalImport.read(url, limit: 24_000_000)))
    }
}

enum AreaDatasetFormat: String {
    case json, csv

    var type: UTType { self == .csv ? .commaSeparatedText : .json }

    func encode(_ value: ComponentJSON) throws -> Data {
        switch self {
        case .json:
            guard value.objectValue != nil else { throw ServerError.invalidResponse }
            return try JSONEncoder().encode(value)
        case .csv:
            guard let text = value.stringValue else { throw ServerError.invalidResponse }
            return Data(text.utf8)
        }
    }

    @MainActor static func restorePanel() -> NSOpenPanel {
        let panel = NSOpenPanel()
        panel.title = L10n.text("Restore from JSON…")
        panel.allowedContentTypes = [.json]
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.resolvesAliases = false
        return panel
    }

    @MainActor func exportPanel(dataset: ComponentJSON) -> NSSavePanel {
        let panel = NSSavePanel()
        panel.title = AreaDataReview.field(L10n.text("Export"), dataset.fieldName)
        panel.allowedContentTypes = [type]
        panel.nameFieldStringValue = "Dataset-" + String(dataset.fieldID.prefix(8)) + "." + rawValue
        return panel
    }
}

enum AreaCopyExport {
    static func verifiedBytes(_ value: ComponentJSON, for row: ComponentJSON) throws -> Data {
        guard let content = value["content"]?.stringValue, let bytes = Data(base64Encoded: content),
              LocalImport.digest(bytes) == row.text("digest") else { throw ServerError.invalidResponse }
        return bytes
    }

    static func write(_ bytes: Data, to url: URL) throws {
        try bytes.write(to: url, options: .withoutOverwriting)
    }
}
