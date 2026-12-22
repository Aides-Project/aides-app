import AidesCore
import Foundation

enum FilePreviewHost {
    static func execute(_ request: HostRequest) async throws -> CJ {
        throw ComponentAdapterError.unavailable
    }
}
