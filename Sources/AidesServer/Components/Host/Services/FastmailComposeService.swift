import AidesCore
import Foundation

enum FastmailComposeService: ServiceAdapter {
    static let routes: [ServiceRoute] = [
        FastmailService.route("localdraft", ["mail.draft"], MailCompose.keys.union(["local","revision"]), action: "create"),
        FastmailService.route("localdrafts", ["mail.draft"], []),
        FastmailService.route("localopen", ["mail.draft"], ["local","revision"])
    ]

    static func execute(_ session: ServiceSession) async throws -> CJ {
        guard session.request.caller == "view", session.request.selector == nil,
              try session.principal().declaration == "fastmail" else { throw ComponentAdapterError.denied }
        return try await MailStorage.offline(session)
    }
}
