#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GoogleDrivePickerTests {
    static var review: GoogleDriveReview {
        var value = GoogleDriveOAuthTests.human
        value.pickerEnabled = true
        return value
    }

    @Test func requiresSeparateReviewAndSingleScope() throws {
        #expect(throws:ComponentAdapterError.unavailable) { try GoogleDrivePicker(port:49152) }
        GoogleDriveOAuth.$reviewed.withValue(GoogleDriveOAuthTests.human) {
            #expect(throws:ComponentAdapterError.unavailable) { try GoogleDrivePicker(port:49152) }
        }
        try GoogleDriveOAuth.$reviewed.withValue(Self.review) {
            for port in [0,1023,65536] {
                #expect(throws:ComponentAdapterError.invalid) { try GoogleDrivePicker(port:port) }
            }
            let picker = try GoogleDrivePicker(port:49152)
            let url = try picker.authorization()
            #expect(url.absoluteString.hasPrefix("https://accounts.google.com/o/oauth2/v2/auth?"))
            let items = try #require(URLComponents(url:url,resolvingAgainstBaseURL:false)?.queryItems)
            #expect(Set(items.map(\.name)).count == items.count)
            var fields = Dictionary(uniqueKeysWithValues:items.map { ($0.name,$0.value ?? "") })
            let state = try #require(fields["state"])
            let challenge = try #require(fields["code_challenge"])
            fields["state"] = nil
            fields["code_challenge"] = nil
            #expect(state.wholeMatch(of:/[A-Za-z0-9_-]{32,256}/) != nil)
            #expect(challenge.wholeMatch(of:/[A-Za-z0-9_-]{43}/) != nil)
            #expect(fields == [
                "client_id":Self.review.clientID, "response_type":"code", "scope":"https://www.googleapis.com/auth/drive.file",
                "redirect_uri":"http://127.0.0.1:49152/oauth/googledrive-picker", "code_challenge_method":"S256",
                "access_type":"online", "include_granted_scopes":"false", "prompt":"consent",
                "trigger_onepick":"true", "allow_folder_selection":"true", "allow_multiple":"false"
            ])
            let next = try GoogleDrivePicker(port:49152).authorization().absoluteString
            #expect(!next.contains(state) && !next.contains(challenge))
        }
    }

    @Test func ordinaryLoginCannotConsumePickerResults() throws {
        let human = try GoogleDriveOAuth.profile(Self.review)
        let agent = try GoogleDriveAgentOAuth.profile(GoogleDriveOAuthTests.agent())
        for provider in [human,agent] {
            let login = try OAuthCallback(provider:provider,port:49152,expiry:.now + .seconds(5))
            defer { login.close() }
            let forged = provider.callbackPath + "?state=" + login.state +
                "&iss=https://accounts.google.com&code=test&picked_file_ids=abc"
            #expect(throws:ComponentAdapterError.denied) { try login.consume(forged) }
        }
    }

    @Test func rejectsMixedCallbacksAndAmbiguousIDs() throws {
        try GoogleDriveOAuth.$reviewed.withValue(Self.review) {
            let picker = try GoogleDrivePicker(port:49152)
            let parts = try #require(URLComponents(url:picker.authorization(),resolvingAgainstBaseURL:false))
            let state = try #require(parts.queryItems?.first { $0.name == "state" }?.value)
            let base = "/oauth/googledrive-picker?state=" + state
            let success = base + "&code=abc%2B%3D&scope=https%3A%2F%2Fwww.googleapis.com%2Fauth%2Fdrive.file&picked_file_ids="
            let callback = success + "FoO_01-3"
            #expect(try picker.parse(callback) == .selected(code:"abc+=",id:"FoO_01-3"))
            #expect(try picker.parse(callback + "&iss=https://accounts.google.com&authuser=0&prompt=consent")
                    == .selected(code:"abc+=",id:"FoO_01-3"))
            #expect(try picker.parse(base + "&error=access_denied") == .denied)
            let invalid = [
                callback.replacingOccurrences(of:state,with:"wrong"), callback + "&iss=https://example.org",
                callback + "&%73tate=" + state, callback + "&code=other", callback + "&error=access_denied",
                callback + "&access_token=x", callback + "&foo=unknown", callback + "#fragment",
                callback + "&picked_file_ids=one", callback + "&scope=openid", callback + "%2Cother",
                callback.replacingOccurrences(of:"drive.file",with:"drive.file+openid"),
                callback.replacingOccurrences(of:"abc%2B%3D",with:"%0D"),
                callback.replacingOccurrences(of:"-picker?",with:"?"), "http://127.0.0.1:49152" + callback,
                base + "&error=access_denied&code=abc", base + "&error=server_error", base + "&code=abc",
                success, success + "ROOT", success + "folder%2Ffile", success + String(repeating:"a",count:201)
            ]
            for value in invalid {
                #expect(throws:ComponentAdapterError.denied) { try picker.parse(value) }
            }
        }
    }
}
#endif
