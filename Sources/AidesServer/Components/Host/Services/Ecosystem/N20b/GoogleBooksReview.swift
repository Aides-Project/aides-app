import AidesCore
import Foundation

/// Both the anonymous-to-the-reader key and the personal library are Books
/// API clients. An OAuth approval alone is not distribution clearance.
struct GoogleBooksDistribution: Sendable {
    let brandedResultsReview: Int
    let rightsContactReview: Int
    enum Fees: Sendable { case free, writtenPermission(Int) }
    let fees: Fees

    // Host release review records only. No package or user override.
    static let installed: Self? = nil

    static func require(_ review: Self? = installed) throws {
        guard let review, review.brandedResultsReview > 0, review.rightsContactReview > 0
        else { throw ComponentAdapterError.unavailable }
        if case .writtenPermission(let reference) = review.fees, reference <= 0 {
            throw ComponentAdapterError.unavailable
        }
    }
}

extension EcoN20b {
    /// Build approval from the selected account and already reviewed fields.
    /// Reviewing the proposal must never issue an API call.
    static func review(_ request: HostRequest) async throws -> String? {
        try GoogleBooksDistribution.require()
        guard request.action != "read" else { return nil }
        guard let route = routes.first(where: {
            $0.profile == "googlebookslibrary" && request.operation["id"] == .string($0.operation)
        }), request.profile == route.profile, request.binding.entry == route.profile,
           let shelf = request.selector, request.settings["resources"] == .array([.string(shelf)]),
           request.input["resource"] == .string(shelf) else { throw ComponentAdapterError.denied }
        let session = try await route.authorize(request, transport: .init())
        try await session.check()
        let account = try session.principal()
        guard account.entry == route.profile, account.declaration == route.profile else {
            throw ComponentAdapterError.denied
        }
        return try approval(request.input, operation: route.operation, account: account.name)
    }

    static func approval(_ input: CJ, operation: String, account: String) throws -> String {
        guard ["add","remove"].contains(operation), let id = input["resource"]?.stringValue,
              id.wholeMatch(of: /0|[1-9][0-9]{0,9}/) != nil,
              let volume = input["volume"]?.stringValue, GoogleBooksClient.validVolume(volume),
              let shelf = input["shelf"]?.stringValue, let visibility = input["visibility"]?.stringValue,
              ["PUBLIC","PRIVATE"].contains(visibility),
              input["revision"]?.text.wholeMatch(of: /[a-f0-9]{64}/) != nil
        else { throw ComponentAdapterError.invalid }
        try HostAccount.validate(shelf, limit:512)
        let change = operation == "add" ? "Add / 加入书架" : "Remove / 移出书架"
        return """
        Google Books · \(account.debugDescription)
        \(change) · \(volume) · #\(id) \(shelf.debugDescription) · \(visibility)
        Google may make submissions including names or nicknames public.
        Google 可能公开提交的内容，包括姓名或昵称。
        """
    }
}
