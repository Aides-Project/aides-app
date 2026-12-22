import AidesCore
import Foundation

enum FileSaveHost {
    static func execute(_ request: HostRequest) async throws -> CJ {
        throw ComponentAdapterError.unavailable
    }
}
