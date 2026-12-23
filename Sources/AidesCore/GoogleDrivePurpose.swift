/// Different OAuth clients, grants and operations even for one Google principal.
package enum GoogleDrivePurpose: String, CaseIterable, Sendable {
    case view = "googledrive"
    case agent = "googledriveagent"

    package var origin: String {
        switch self {
        case .view: "https://www.googleapis.com"
        case .agent: "https://drivemcp.googleapis.com"
        }
    }

    package static let providerScopes = ["https://www.googleapis.com/auth/drive.file", "openid"]

    package var required: Set<String> {
        switch self {
        case .view: ["drive.list"]
        case .agent: ["drive.list", "drive.agent", "drive.local"]
        }
    }

    package var options: [String] {
        switch self {
        case .view: ["drive.read", "drive.export", "drive.write"]
        case .agent: ["drive.read"]
        }
    }

    package var scopes: Set<String> { required.union(options) }

    package func permits(_ selected: Set<String>) -> Bool {
        selected.isSuperset(of:required) && selected.isSubset(of:scopes) &&
            (!selected.contains("drive.export") || selected.contains("drive.read"))
    }
}
