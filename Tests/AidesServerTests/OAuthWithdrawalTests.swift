#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct OAuthWithdrawalTests {
    private func reply(_ text: String, type: String = "application/json", status: Int = 200) -> ServiceResponse {
        ServiceResponse(status:status,headers:["content-type":type],body:Data(text.utf8))
    }

    @Test(arguments:["fastmail","gmail","gmailagent","googledrive","googledriveagent","cloudflare","vercel"])
    func dedicatedRevocationRejectsErrorPages(_ id: String) throws {
        let origin = "https://synthetic.test"
        let provider = try OAuthProvider(id:id,origin:origin,declaration:id,authorize:origin + "/authorize",
            token:origin + "/token",revoke:origin + "/revoke",client:.registered("test"),scopes:["read"]) { _ in "test" }
        #expect(provider.acceptsWithdrawal(reply(""),usedAccess:true))
        #expect(provider.acceptsWithdrawal(reply("{}"),usedAccess:false) == (id != "vercel"))
        #expect(provider.acceptsWithdrawal(reply(#"{"success":true}"#),usedAccess:true))
        for result in [reply("",status:401), reply("<html>intercept</html>",type:"text/html"),
                       reply("{}",type:"text/html"), reply("not JSON"), reply(#"{"error":"invalid_request"}"#),
                       reply(#"{"success":false}"#), reply(#"{"success":true,"error":"blocked"}"#),
                       reply(#"{"success":false,"success":true}"#)] {
            #expect(!provider.acceptsWithdrawal(result,usedAccess:true))
        }
    }

    @Test func signedStandardServiceRetainsStatusOnlyContract() throws {
        let service = try OAuthGrantTests.Example().provider()
        #expect(service.acceptsWithdrawal(reply("OK",type:"text/plain"),usedAccess:false))
        #expect(!service.acceptsWithdrawal(reply("",status:503),usedAccess:false))
    }
}
#endif
