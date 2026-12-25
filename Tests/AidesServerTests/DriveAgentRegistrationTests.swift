#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct DriveAgentRegistrationTests {
    static let checks: Set<TrustedOAuth.Check> = [
        .publicClient,.loopbackPKCE,.identity,.refresh,.revocation,.distribution,.limitedUse,
        .standardTier,.verifiedDeletion,.regionalAccess,.adminAccess,.driveAPI,.agentClient,.mcpAPI,.picker
    ]

    static func registration(service: TrustedOAuth.Service = .googledriveagent,
                             checks: Set<TrustedOAuth.Check> = DriveAgentRegistrationTests.checks,
                             scopes: Set<String> = Set(GoogleDrivePurpose.providerScopes),
                             firstObtained: Date = .now, limit: Int = 5000,
                             pins: [String:String]? = nil, picker: Bool = true,
                             standard: Bool = true, deletion: Bool = true) throws -> TrustedOAuth.Registration {
        let descriptors = try pins ?? DriveMCPWireTests().configuration { _ in nil }.pins
        let approvedChecks = picker ? checks : checks.subtracting([.picker])
        return .init(review:.init(environment:.testing,service:service,reference:service.rawValue + ".testing.1",
                                  checks:approvedChecks,scopes:scopes),
                     clientID:"456-agent.apps.googleusercontent.com",
                     agent:.init(firstObtained:firstObtained,pins:descriptors,dailyLimit:limit,
                                 standardTier:standard,verifiedDeletion:deletion),
                     pickerEnabled:picker)
    }

    @Test func independentProjectChecks() throws {
        #expect(GoogleDriveAgentReview.approved(nil) == nil)
        for omitted in Self.checks {
            let registration = try Self.registration(checks:Self.checks.subtracting([omitted]))
            #expect(GoogleDriveAgentReview.approved(registration) == nil)
        }
        for invalid in try [Self.registration(service:.googledrive), Self.registration(service:.gmailagent),
                            Self.registration(limit:0), Self.registration(limit:5001),
                            Self.registration(standard:false), Self.registration(deletion:false),
                            Self.registration(scopes:["openid"]),
                            Self.registration(scopes:["openid","https://www.googleapis.com/auth/drive"])] {
            #expect(GoogleDriveAgentReview.approved(invalid) == nil)
        }
        let valid = try Self.registration(checks:Self.checks.subtracting([.picker]),picker:false)
        let catalog = TrustedOAuth.Catalog(testing:[.init(service:.googledriveagent,registration:valid)],production:[])
        #expect(catalog.registration(.googledriveagent,in:.production) == nil)
        #expect(catalog.registration(.googledrive,in:.testing) == nil)
        let review = try #require(GoogleDriveAgentReview.approved(catalog.registration(.googledriveagent,in:.testing)))
        try GoogleDriveAgentReview.$installed.withValue(review) {
            #expect(GoogleDriveAgentReview.available())
            #expect(!GoogleDriveAgentReview.available(now:review.firstObtained.addingTimeInterval(30 * 86400)))
            let provider = try #require(OAuthProvider.installed.first { $0.id == GoogleDrivePurpose.agent.rawValue })
            #expect(provider.driveReviewValid(.agent))
            #expect(!provider.driveReviewValid(.view))
            #expect(throws:ComponentAdapterError.self) { try GoogleDrivePicker.reviewedAgentClient() }
            let routes = GoogleDriveAgentService.routes
            #expect(Set(routes.map(\.operation)) == ["find","details","extract"])
            #expect(routes.allSatisfy { $0.action == "read" && $0.callers == ["agent"] })
        }
    }

    @Test func rejectStaleOrAlteredPins() throws {
        let review = try #require(GoogleDriveAgentReview.approved(Self.registration()))
        let obtained = review.firstObtained
        try review.validate(now:obtained.addingTimeInterval(30 * 86400 - 1))
        #expect(throws:ComponentAdapterError.unavailable) { try review.validate(now:obtained.addingTimeInterval(30 * 86400)) }
        for variant in ["extra","missing","invalid","duplicate","expired","future"] {
            var pins = review.pins
            var start = obtained
            switch variant {
            case "extra": pins["update_file"] = ComponentAdapterHost.digest(Data("other".utf8))
            case "missing": pins["search_files"] = nil
            case "invalid": pins["search_files"] = String(repeating:"Z",count:64)
            case "duplicate": pins["search_files"] = pins["get_file_metadata"]
            case "expired": start.addTimeInterval(-30 * 86400)
            default: start.addTimeInterval(3600)
            }
            let invalid = try Self.registration(firstObtained:start,pins:pins)
            let candidate = GoogleDriveAgentReview.approved(invalid)
            #expect(candidate == nil)
            GoogleDriveAgentReview.$installed.withValue(candidate) {
                #expect(GoogleDriveAgentService.routes.isEmpty)
                #expect(throws:ComponentAdapterError.self) { try GoogleDrivePicker.reviewedAgentClient() }
                #expect(throws:ComponentAdapterError.unavailable) { try GoogleDriveAgentOAuth.profile(candidate) }
            }
        }
    }

    @Test func sharedMinuteLimitAndBackoff() async throws {
        let review = try #require(GoogleDriveAgentReview.approved(Self.registration()))
        let now = ContinuousClock.now
        try await GoogleDriveAgentReview.$installed.withValue(review) {
            let shared = try #require(GoogleDriveAgentReview.installed?.quota)
            #expect(shared === review.quota)
            for _ in 0..<1000 { try await shared.reserve(now:now) }
            await #expect(throws:GmailMCPError.rateLimited(nil)) { try await review.quota.reserve(now:now) }
            try await shared.reserve(now:now + .seconds(60))
            await shared.throttle(17,now:now + .seconds(60))
            await #expect(throws:GmailMCPError.rateLimited(nil)) { try await review.quota.reserve(now:now + .seconds(76)) }
            try await shared.reserve(now:now + .seconds(77))
        }
    }

    @Test func agentLoginRejectsChangedScopesAndAllowsWithdrawalAfterRetirement() async throws {
        let review = try #require(GoogleDriveAgentReview.approved(Self.registration()))
        try await GmailTests().loopback { peer in
            let client = try await GoogleDriveLoginTests.Client(peer.root)
            let connection = try await GoogleDriveAgentReview.$installed.withValue(review) {
                let coordinator = OAuthCoordinator(transport:peer.transport)
                return try await OAuthCoordinator.$current.withValue(coordinator) {
                    for mode in ["drive-extra","drive-missing","drive-duplicate","drive-denied"] {
                        try peer.scenario(mode)
                        await #expect(throws:ComponentAdapterError.unavailable) { try await client.connect(.agent) }
                        #expect(await client.f.service.store.snapshot().components.connections.isEmpty)
                    }
                    try peer.scenario("drive")
                    return try await client.connect(.agent).identifier("connection")
                }
            }
            let retired = OAuthCoordinator(providers:[],transport:peer.transport)
            try await OAuthCoordinator.$current.withValue(retired) {
                #expect(try await client.discover(.agent)["availability"] == .string("missingReview"))
                let outcome = try await client.f.manage("disconnect",["connection":.id(connection),
                                                                      "workspaceID":.id(client.workspace)])
                #expect(outcome["provider"] == .string("accepted"))
                #expect(FileManager.default.fileExists(atPath:peer.root.appending(path:"googledriveagent.revoked").path))
            }
        }
    }
}
#endif
