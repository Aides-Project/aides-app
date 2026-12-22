import AidesCore
import Foundation

enum ContentHost {
    static func execute(_ request: HostRequest) async throws -> CJ {
        throw ComponentAdapterError.unavailable
    }
}
