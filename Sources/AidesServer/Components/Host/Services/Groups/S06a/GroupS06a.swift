import AidesCore
import Foundation

/// Mainland Feishu uses this reviewed registration only. The API formats
/// are shared with Lark, but access and tenant-qualified resources are not.
enum GroupS06a: ServiceAdapter {
    static let routes = LarkRegion.feishu.routes() + LarkTables.routes(.feishu)

    static func execute(_ session: ServiceSession) async throws -> CJ {
        try await LarkRegion.feishu.execute(session,tables:LarkTables.run)
    }
}
