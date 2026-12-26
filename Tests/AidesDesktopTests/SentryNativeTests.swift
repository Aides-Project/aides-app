import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct SentryNativeTests {
    let resource = "12/34/production"
    let sha = String(repeating:"a",count:40)

    @Test func onlyExplicitSelectors() {
        let repo = resource + "/team/app"
        let deploy = repo + "/team/my-app/dpl_123/" + sha
        for text in [resource,repo,deploy] {
            #expect(SentryNativeAccess.validResource(text))
        }
        for text in ["0/1/stage","1/02/dev","1/2/None","1/2/","1/2/dev?query","1/2/dev@host",
                     resource + "/one",resource + "/team/..",repo + "/team/my-app/dpl_123",deploy + "/"] {
            #expect(!SentryNativeAccess.validResource(text))
        }
    }
}
