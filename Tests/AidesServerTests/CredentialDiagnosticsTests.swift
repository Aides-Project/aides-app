import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct CredentialDiagnosticsTests {
    @Test func cloudAndPrivateContentRejectDeviceGrants() throws {
        let marker = String(repeating:"A",count:40)
        for text in ["ghu_" + marker, "ghr_" + marker, "ghs_" + marker, "gho_" + marker,
                     "不要将ghu_" + marker + "交给模型",
                     "http://127.0.0.1:51234/oauth/fastmail?state=fixture&code=approved",
                     "Authorization: Bearer " + marker, "refresh_token=" + marker,
                     "code_verifier=" + marker, "client_secret=" + marker, "device_code=" + marker,
                     #"{"userCode":"ABCD-EFGH"}"#, #"{\"user_code\":\"ABCD-EFGH\"}"#] {
            #expect(throws:StorageError.self) { try CloudBoundary.validate(text) }
            #expect(throws:ComponentAdapterError.denied) { try ContentUse.screen(text) }
            #expect(!ServerState.safeNote(text))
        }
        try CloudBoundary.validate("Show the Device Flow user_code prompt and the status of release ABCD-EFGH.")
        try CloudBoundary.validate("The client_id is public. The access_token must remain private.")
    }

    @Test func vaultAndCallbackDiagnosticsHidePayloadsWithoutAlteringPersistence() throws {
        let marker = "private-synthetic-value"
        let account = try HostAccountSecret(access:marker,refresh:marker)
        let callback = try OAuthCallback(provider:FastmailOAuth.profile(),port:51234,expiry:.now + .seconds(60))
        defer { callback.close() }
        let values: [Any] = [
            account, OAuthProvider.Grant.refresh(marker), OAuthProvider.Grant.code(marker,callback),
            OAuthCallback.Response.code(marker), callback, GoogleDrivePicker.Response.selected(code:marker,id:marker),
            ServiceResponse(status:200,headers:["set-cookie":marker],body:Data(marker.utf8))
        ]
        for value in values {
            var text = String(describing:value) + String(reflecting:value)
            dump(value,to:&text)
            #expect(text.contains("redacted"))
            #expect(!text.contains(marker) && !text.contains(callback.verifier) && !text.contains(callback.state))
            #expect(Mirror(reflecting:value).children.isEmpty)
        }
        let roundTrip = try JSONDecoder().decode(HostAccountSecret.self,from:JSONEncoder().encode(account))
        #expect(roundTrip.access == marker && roundTrip.refresh == marker && roundTrip.version == account.version)
    }
}
