#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GoogleDriveAgentPickerTests {
    static var review: GoogleDriveAgentReview {
        var value = GoogleDriveOAuthTests.agent()
        value.pickerEnabled = true
        return value
    }

    static let path = "/oauth/googledriveagent-picker"
    static let callback = "&code=synthetic-code&scope=https://www.googleapis.com/auth/drive.file&picked_file_ids=shared-id"

    @Test func distinctRegistrationAndCallback() throws {
        try GoogleDriveOAuth.$reviewed.withValue(GoogleDrivePickerTests.review) {
            let invalid = [GoogleDriveOAuthTests.agent(project:123), GoogleDriveOAuthTests.agent(ai:false),
                           GoogleDriveOAuthTests.agent(mcp:false)].map { registration in
                var value = registration
                value.pickerEnabled = true
                return value
            }
            let reviews: [GoogleDriveAgentReview?] = [nil, GoogleDriveOAuthTests.agent()] + invalid
            for disabled in reviews {
                GoogleDriveAgentReview.$installed.withValue(disabled) {
                    #expect(throws:ComponentAdapterError.unavailable) { try GoogleDrivePicker(port:50123,purpose:.agent) }
                }
            }
            try GoogleDriveAgentReview.$installed.withValue(Self.review) {
                let agent = try GoogleDrivePicker(port:50123,purpose:.agent)
                let human = try GoogleDrivePicker(port:50123)
                let url = try agent.authorization()
                let items = try #require(URLComponents(url:url,resolvingAgainstBaseURL:false)?.queryItems)
                let fields = Dictionary(uniqueKeysWithValues:items.map { ($0.name,$0.value ?? "") })
                let state = try #require(fields["state"])
                #expect(fields["client_id"] == Self.review.clientID)
                #expect(fields["redirect_uri"] == "http://127.0.0.1:50123" + Self.path)
                #expect(fields["scope"] == GoogleDrivePicker.scope && fields["include_granted_scopes"] == "false")
                #expect(fields["prompt"] == "consent" && fields["trigger_onepick"] == "true")
                #expect(fields["allow_multiple"] == "false" && fields["allow_folder_selection"] == "false")
                #expect(fields["access_type"] == "online" && fields["code_challenge_method"] == "S256")
                let base = Self.path + "?state=" + state
                #expect(try agent.parse(base + "&error=access_denied") == .denied)
                #expect(throws:ComponentAdapterError.denied) { try human.parse(base + Self.callback) }
                for invalid in [base.replacingOccurrences(of:"agent-picker",with:"-picker") + Self.callback,
                               base + Self.callback + "&state=" + state,base + Self.callback + "&connection=ignored",
                               base + Self.callback + ",another",base + Self.callback + "&error=access_denied"] {
                    #expect(throws:ComponentAdapterError.denied) { try agent.parse(invalid) }
                }
            }
        }
    }

    @Test func temporaryTokenOnlyAndNoDriveREST() async throws {
        try await GmailTests().loopback { peer in
            try await GoogleDriveOAuth.$reviewed.withValue(GoogleDrivePickerTests.review) {
                try await GoogleDriveAgentReview.$installed.withValue(Self.review) {
                    let agent = try GoogleDrivePicker(port:50123,purpose:.agent)
                    let human = try GoogleDrivePicker(port:50123)
                    let pick = GoogleDrivePicker.Response.selected(code:"synthetic-code",id:"shared-id")
                    try peer.scenario("agent-picker")
                    await #expect(throws:ComponentAdapterError.denied) {
                        try await human.submitAgentGrant(pick,transport:peer.transport,check:{})
                    }
                    await #expect(throws:ComponentAdapterError.denied) {
                        try await agent.verify(pick,existing:"other",transport:peer.transport,check:{})
                    }
                    try await agent.submitAgentGrant(pick,transport:peer.transport,check:{})
                    for mode in ["agent-picker-extra","agent-picker-refresh","agent-picker-rejected"] {
                        try peer.scenario(mode)
                        await #expect(throws:(any Error).self) {
                            try await agent.submitAgentGrant(pick,transport:peer.transport,check:{})
                        }
                    }
                }
            }
        }
    }
}
#endif
