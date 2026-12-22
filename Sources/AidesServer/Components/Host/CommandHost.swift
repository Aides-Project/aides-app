import AidesCore
import Foundation

enum CommandHost {
    static func execute(_ request: HostRequest) async throws -> CJ {
        throw ComponentAdapterError.unavailable
    }
}
