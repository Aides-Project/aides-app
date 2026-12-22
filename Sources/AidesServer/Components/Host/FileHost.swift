import AidesCore
import Foundation

enum FileHost {
    static func execute(_ request: HostRequest) async throws -> CJ {
        throw ComponentAdapterError.unavailable
    }
}
