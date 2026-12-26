import AidesCore
import Foundation

/// International Lark has its own reviewed registration, OAuth issuer,
/// tenant-qualified resource and user identity. No Feishu fallback.
enum GroupS06b: ServiceAdapter {
    static let routes = LarkRegion.lark.routes() + LarkTables.routes(.lark)

    static func execute(_ session: ServiceSession) async throws -> CJ {
        try await LarkRegion.lark.execute(session,tables:LarkTables.run)
    }
}
