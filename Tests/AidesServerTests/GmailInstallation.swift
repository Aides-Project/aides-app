#if DEBUG
import Foundation
@testable import AidesServer

enum GmailInstallation {
    /// Supply catalog metadata only after importing an isolated synthetic package.
    static func markFixtureTrusted(_ package: inout InstalledComponent) {
        package.github = ComponentOrigin(repository:"Aides-Project/comp-email",ownerID:368857922,
            repositoryID:1507975319,version:package.manifest.version,digest:package.source)
        package.digest = package.source
    }
}
#endif
