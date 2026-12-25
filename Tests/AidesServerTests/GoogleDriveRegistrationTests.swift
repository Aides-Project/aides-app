#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GoogleDriveRegistrationTests {
    private static let checks: Set<TrustedOAuth.Check> = [
        .publicClient,.loopbackPKCE,.identity,.refresh,.revocation,.humanOnly,.limitedUse,.standardTier,
        .verifiedDeletion,.distribution,.driveAPI,.regionalAccess,.adminAccess,.picker
    ]
    private func registration(service: TrustedOAuth.Service = .googledrive,
                              checks: Set<TrustedOAuth.Check> = Self.checks,
                              scopes: Set<String> = Set(GoogleDrivePurpose.providerScopes),
                              picker: Bool = true) -> TrustedOAuth.Registration {
        .init(review:.init(environment:.testing,service:service,reference:service.rawValue + ".testing.1",checks:checks,scopes:scopes),
              clientID:GoogleDriveOAuthTests.human.clientID,pickerEnabled:picker)
    }

    @Test func registrationCannotCrossPurposeOrExpandScope() throws {
        #expect(GoogleDriveReview.approved(nil) == nil)
        for required in Self.checks {
            #expect(GoogleDriveReview.approved(registration(checks:Self.checks.subtracting([required]))) == nil)
        }
        for service in [TrustedOAuth.Service.gmail,.googledriveagent] {
            #expect(GoogleDriveReview.approved(registration(service:service)) == nil)
        }
        for extra in [TrustedOAuth.Check.agentClient,.mcpAPI] {
            #expect(GoogleDriveReview.approved(registration(checks:Self.checks.union([extra]))) == nil)
        }
        for scopes: Set<String> in [["openid"],[GoogleDrivePicker.scope],
                ["openid",GoogleDrivePicker.scope,"https://www.googleapis.com/auth/drive"]] {
            #expect(GoogleDriveReview.approved(registration(scopes:scopes)) == nil)
        }

        let noPicker = registration(checks:Self.checks.subtracting([.picker]),picker:false)
        try GoogleDriveOAuth.$reviewed.withValue(GoogleDriveReview.approved(noPicker)) {
            let provider = try GoogleDriveOAuth.profile(GoogleDriveOAuth.reviewed)
            #expect(provider.driveReviewValid(.view))
            #expect(throws:ComponentAdapterError.unavailable) { try GoogleDrivePicker(port:50123) }
        }
        try GoogleDriveOAuth.$reviewed.withValue(GoogleDriveReview.approved(registration())) {
            let picker = try GoogleDrivePicker(port:50123)
            #expect(picker.client == GoogleDriveOAuthTests.human.clientID)
            #expect(OAuthProvider.installed.contains { $0.id == "googledrive" })
        }
    }
}
#endif
