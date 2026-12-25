import Foundation

/// Separate, reviewed public registration for work/school and personal
/// accounts. Never reuse the Outlook registration or accept application tokens.
enum OneDriveOAuth {
    static var reviewed: UUID? {
        TrustedOAuth.registration(.onedrive).flatMap { UUID(uuidString:$0.clientID) }
    }
    static let permissions: Set<String> = [
        "drive.read", "drive.write", "drive.download", "drive.upload", "drive.sync", "drive.agent"
    ]

    static func requested(_ selected: Set<String>) throws -> Set<String> {
        let writing = selected.contains("drive.write")
        guard selected.contains("drive.read"), selected.isSubset(of:permissions),
              writing || !selected.contains("drive.upload") else { throw ComponentAdapterError.denied }
        return ["openid", "offline_access", "User.Read", writing ? "Files.ReadWrite" : "Files.Read"]
    }

    static func profile(_ client: UUID?) throws -> OAuthProvider {
        try OutlookOAuth.delegated(client, service:"onedrive", permissions:permissions, requested:requested)
    }
}
